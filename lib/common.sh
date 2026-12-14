# Sourced by every cmd/*.sh. Throwaway credentials only: this branch and its output are public.
W=$HOME/w
OSPW=e2epass1
SSHO="-o StrictHostKeyChecking=no -o UserKnownHostsFile=/dev/null -o LogLevel=ERROR -o ConnectTimeout=5 -i $W/vmkey"
vm() { ssh $SSHO -p 2222 root@127.0.0.1 "$@"; }
vmcp() { scp $SSHO -P 2222 "$@"; }
wait_ssh() { for i in $(seq 1 90); do vm true 2>/dev/null && return 0; sleep 5; done; echo "ssh timeout"; return 1; }
vm_state() {
  vm 'loginctl list-sessions --no-legend; for s in $(loginctl list-sessions --no-legend | awk "{print \$1}"); do echo "-- $s"; loginctl show-session $s -p Name -p Class -p Type -p State -p Seat; done'
}
# $1 variant: copy its deb into the VM, run vm/test.sh there, then fetch the encrypted logs.
run_variant() {
  vmcp "$W/deb-$1/rustdesk.deb" root@127.0.0.1:/root/rd-$1.deb
  vmcp "$W/src/vm/test.sh" "$W/src/vm/logs.pub.pem" root@127.0.0.1:/root/
  vm "bash /root/test.sh $1 /root/rd-$1.deb"
  mkdir -p "$W/out/logs-$1"
  vmcp "root@127.0.0.1:/root/logs-$1.tar.enc" "root@127.0.0.1:/root/logs-$1.key.enc" "$W/out/logs-$1/" || true
}
