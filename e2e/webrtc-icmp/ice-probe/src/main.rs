//! ICE-level A/B for rustdesk-org/webrtc#2 (rustdesk/rustdesk#17606).
//!
//! Two webrtc-ice agents in one process, UDP4 host candidates only. In the `bogus_first` arm the
//! controlled agent ("device", the RustDesk answerer's role) first gets a remote candidate at a
//! closed port on this machine's own address, so each check it sends there is answered with ICMP
//! port unreachable. It learns the controlling agent's real candidates only 1.5 s later.
//! Then the controller dials and, once both sides report connected, sends one datagram over the
//! ICE conn that the device must receive.

use std::{
    net::{IpAddr, UdpSocket},
    sync::Arc,
    time::{Duration, Instant},
};

use tokio::{sync::mpsc, time::timeout};
use webrtc_util::Conn;
use webrtc_ice::{
    agent::{agent_config::AgentConfig, Agent},
    candidate::{candidate_base::unmarshal_candidate, Candidate, CandidateType},
    network_type::NetworkType,
};

type Cand = Arc<dyn Candidate + Send + Sync>;
type BoxErr = Box<dyn std::error::Error + Send + Sync>;

async fn gathered_agent(name: &'static str) -> Result<(Arc<Agent>, Vec<Cand>), BoxErr> {
    let agent = Arc::new(
        Agent::new(AgentConfig {
            network_types: vec![NetworkType::Udp4],
            candidate_types: vec![CandidateType::Host],
            ..Default::default()
        })
        .await?,
    );
    let (tx, mut rx) = mpsc::unbounded_channel::<Option<Cand>>();
    agent.on_candidate(Box::new(move |c| {
        let _ = tx.send(c);
        Box::pin(async {})
    }));
    agent.on_connection_state_change(Box::new(move |s| {
        log::info!("[{name}] ICE state {s}");
        Box::pin(async {})
    }));
    agent.gather_candidates()?;
    let mut cands = vec![];
    while let Some(Some(c)) = timeout(Duration::from_secs(10), rx.recv()).await? {
        cands.push(c);
    }
    Ok((agent, cands))
}

fn remote(c: &Cand) -> Result<Cand, BoxErr> {
    Ok(Arc::new(unmarshal_candidate(&c.marshal())?))
}

fn closed_port(ip: IpAddr) -> std::io::Result<u16> {
    Ok(UdpSocket::bind((ip, 0))?.local_addr()?.port())
}

/// What the OS itself does: send to a closed port on our own address, then receive.
fn os_probe(ip: IpAddr) -> Result<(), BoxErr> {
    let s = UdpSocket::bind((ip, 0))?;
    let port = closed_port(ip)?;
    s.send_to(b"probe", (ip, port))?;
    s.set_read_timeout(Some(Duration::from_millis(500)))?;
    let mut buf = [0u8; 64];
    match s.recv_from(&mut buf) {
        Ok((n, from)) => println!("OS: recv returned {n} bytes from {from}"),
        Err(e) => println!(
            "OS: recv after a send to closed port {ip}:{port} -> kind={:?} os_error={:?}",
            e.kind(),
            e.raw_os_error()
        ),
    }
    Ok(())
}

async fn print_pairs(agent: &Agent) {
    let mut names = std::collections::HashMap::new();
    for c in agent
        .get_local_candidates_stats()
        .await
        .into_iter()
        .chain(agent.get_remote_candidates_stats().await)
    {
        names.insert(c.id.clone(), format!("{}:{}", c.ip, c.port));
    }
    for p in agent.get_candidate_pairs_stats().await {
        log::info!(
            "[device] pair {} -> {} state={} nominated={}",
            names.get(&p.local_candidate_id).map_or("?", |s| s.as_str()),
            names.get(&p.remote_candidate_id).map_or("?", |s| s.as_str()),
            p.state,
            p.nominated
        );
    }
}

/// The same check through tokio, which the agent reads with, and what a datagram arriving after
/// the ICMP error gets.
async fn tokio_probe(ip: IpAddr) -> Result<(), BoxErr> {
    let s = tokio::net::UdpSocket::bind((ip, 0)).await?;
    let port = closed_port(ip)?;
    let mut buf = [0u8; 64];
    s.send_to(b"probe", (ip, port)).await?;
    match timeout(Duration::from_millis(500), s.recv_from(&mut buf)).await {
        Ok(Ok((n, from))) => println!("TOKIO: recv returned {n} bytes from {from}"),
        Ok(Err(e)) => println!(
            "TOKIO: recv after a send to a closed port -> kind={:?} os_error={:?}",
            e.kind(),
            e.raw_os_error()
        ),
        Err(_) => println!("TOKIO: recv after a send to a closed port -> nothing within 500 ms"),
    }
    let other = tokio::net::UdpSocket::bind((ip, 0)).await?;
    s.send_to(b"probe", (ip, port)).await?;
    tokio::time::sleep(Duration::from_millis(100)).await;
    other.send_to(b"hello", s.local_addr()?).await?;
    for i in 0..2 {
        match timeout(Duration::from_millis(500), s.recv_from(&mut buf)).await {
            Ok(Ok((n, from))) => println!("TOKIO: closed-port send, then a datagram: recv #{i} -> {n} bytes from {from}"),
            Ok(Err(e)) => println!(
                "TOKIO: closed-port send, then a datagram: recv #{i} -> kind={:?} os_error={:?}",
                e.kind(),
                e.raw_os_error()
            ),
            Err(_) => println!("TOKIO: closed-port send, then a datagram: recv #{i} -> nothing within 500 ms"),
        }
    }
    Ok(())
}

struct Outcome {
    connected: bool,
    data: bool,
    ms: u128,
    note: String,
}

async fn attempt(bogus_first: bool) -> Result<Outcome, BoxErr> {
    let (device, device_cands) = gathered_agent("device").await?;
    let (controller, controller_cands) = gathered_agent("controller").await?;
    if device_cands.is_empty() || controller_cands.is_empty() {
        return Err("no UDP4 host candidates".into());
    }
    let (d_ufrag, d_pwd) = device.get_local_user_credentials().await;
    let (c_ufrag, c_pwd) = controller.get_local_user_credentials().await;

    device.on_selected_candidate_pair_change(Box::new(|l, r| {
        log::info!(
            "[device] selected pair {}:{} -> {}:{}",
            l.address(),
            l.port(),
            r.address(),
            r.port()
        );
        Box::pin(async {})
    }));

    if bogus_first {
        let mut ips: Vec<String> = controller_cands.iter().map(|c| c.address()).collect();
        ips.sort();
        ips.dedup();
        for (i, ip) in ips.iter().enumerate() {
            let port = closed_port(ip.parse()?)?;
            let c: Cand = Arc::new(unmarshal_candidate(&format!(
                "bogus{i} 1 udp 2130706431 {ip} {port} typ host"
            ))?);
            log::info!("[device] bogus remote candidate {ip}:{port}");
            device.add_remote_candidate(&c)?;
        }
    }

    let (d_cancel_tx, d_cancel_rx) = mpsc::channel(1);
    let d = Arc::clone(&device);
    let device_task = tokio::spawn(async move { d.accept(d_cancel_rx, c_ufrag, c_pwd).await });
    if bogus_first {
        tokio::time::sleep(Duration::from_millis(1500)).await;
    }

    for c in &controller_cands {
        device.add_remote_candidate(&remote(c)?)?;
    }
    for c in &device_cands {
        controller.add_remote_candidate(&remote(c)?)?;
    }
    let (c_cancel_tx, c_cancel_rx) = mpsc::channel(1);
    let c = Arc::clone(&controller);
    let start = Instant::now();
    let controller_task = tokio::spawn(async move { c.dial(c_cancel_rx, d_ufrag, d_pwd).await });

    let both = async { (device_task.await, controller_task.await) };
    let outcome = match timeout(Duration::from_secs(15), both).await {
        Ok((Ok(Ok(d_conn)), Ok(Ok(c_conn)))) => {
            let ms = start.elapsed().as_millis();
            c_conn.send(b"ping").await?;
            let mut buf = [0u8; 64];
            let data = match timeout(Duration::from_secs(5), d_conn.recv(&mut buf)).await {
                Ok(Ok(n)) => &buf[..n] == b"ping",
                _ => false,
            };
            Outcome {
                connected: true,
                data,
                ms,
                note: String::new(),
            }
        }
        Ok((d, c)) => Outcome {
            connected: false,
            data: false,
            ms: start.elapsed().as_millis(),
            note: format!(
                "device={:?} controller={:?}",
                d.map(|r| r.err()),
                c.map(|r| r.err())
            ),
        },
        Err(_) => Outcome {
            connected: false,
            data: false,
            ms: start.elapsed().as_millis(),
            note: "timed out after 15 s".to_owned(),
        },
    };
    print_pairs(&device).await;
    let _ = d_cancel_tx.try_send(());
    let _ = c_cancel_tx.try_send(());
    let _ = device.close().await;
    let _ = controller.close().await;
    Ok(outcome)
}

#[tokio::main]
async fn main() -> Result<(), BoxErr> {
    env_logger::Builder::from_env(env_logger::Env::default().default_filter_or(
        "warn,webrtc_ice::agent=trace,ice_icmp_probe=info",
    ))
    .init();
    let runs: usize = std::env::args()
        .nth(1)
        .and_then(|s| s.parse().ok())
        .unwrap_or(5);
    let variant = std::env::var("VARIANT").unwrap_or_default();

    let (agent, cands) = gathered_agent("os").await?;
    for c in &cands {
        println!("host candidate: {}", c.address());
    }
    let _ = agent.close().await;
    if let Some(c) = cands.first() {
        os_probe(c.address().parse()?)?;
        tokio_probe(c.address().parse()?).await?;
    }

    for bogus_first in [false, true] {
        for run in 0..runs {
            match attempt(bogus_first).await {
                Ok(o) => println!(
                    "RESULT variant={variant} bogus_first={bogus_first} run={run} connected={} data={} ms={} {}",
                    o.connected, o.data, o.ms, o.note
                ),
                Err(e) => println!(
                    "RESULT variant={variant} bogus_first={bogus_first} run={run} error={e}"
                ),
            }
        }
    }
    Ok(())
}
