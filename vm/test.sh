#!/bin/bash
# Runs in the VM as root. $1 variant (pr/base), $2 its deb. Config sync between root's service and
# alice's --server and GUI in her GNOME session. Prints only the test's own option values, file
# owners and counts of sync log lines; the logs themselves leave encrypted.
set -u
V=$1; DEB=$2
U=alice; UI=$(id -u $U); UH=/home/$U
RC=/root/.config/rustdesk; UC=$UH/.config/rustdesk
RL=/root/.local/share/logs/RustDesk; UL=$UH/.local/share/logs/RustDesk
CLIHOME=/tmp/clihome-$V
step() { echo; echo "== [$V] $* ($(date -u +%T))"; }
api() { sed -n "s/^api-server = '\(.*\)'$/\1/p" "$1/RustDesk2.toml" 2>/dev/null | head -1; }
set_api() { # $1 dir, $2 value: the [options] table only holds what the test seeds
  printf "[options]\ncustom-rendezvous-server = '127.0.0.1'\napi-server = '%s'\n" "$2" > "$1/RustDesk2.toml"
}
show() {
  echo "root file: $(stat -c '%U:%a' $RC/RustDesk2.toml) api-server=$(api $RC)"
  echo "user file: $(stat -c '%U:%a' $UC/RustDesk2.toml) api-server=$(api $UC)"
}
userpid() { pgrep -u $U -f 'rustdesk --server' | head -1; }
srvlog() { cat $(ls -tr $UL/server/*.log 2>/dev/null) /dev/null 2>/dev/null; }
guilog() { cat $(find $UL -name '*.log' ! -path '*/server/*' -printf '%T@ %p\n' 2>/dev/null | sort -n | cut -d' ' -f2) /dev/null 2>/dev/null; }
rootlog() { cat $(find $RL -name '*.log' -printf '%T@ %p\n' 2>/dev/null | sort -n | cut -d' ' -f2) /dev/null 2>/dev/null; }
mark() { S0=$(srvlog | wc -l); G0=$(guilog | wc -l); R0=$(rootlog | wc -l); }
counts() { # new lines since mark
  local s g r
  s=$(srvlog | tail -n +$((S0 + 1))); g=$(guilog | tail -n +$((G0 + 1))); r=$(rootlog | tail -n +$((R0 + 1)))
  for p in "sync config from root" "config updated, sync to root" "failed to connect to ipc_service" \
    "initial config sync from root failed" "Configuration sync rejected" "skipped config sync"; do
    echo "  server log \"$p\": $(grep -c "$p" <<<"$s")"
  done
  echo "  gui log \"sync config from root\": $(grep -c "sync config from root" <<<"$g")"
  echo "  root log \"Rejected\": $(grep -c "Rejected" <<<"$r")"
}
wait_for() { # $1 seconds, rest: condition
  local t=$1; shift
  for _ in $(seq 1 "$t"); do eval "$@" && return 0; sleep 1; done; return 1
}
synced_since() { [ "$(srvlog | tail -n +$((S0 + 1)) | grep -c 'sync config from root')" -gt 0 ]; }
stop_all() {
  systemctl stop rustdesk 2>/dev/null
  pkill -u $U -f '/usr/share/rustdesk/rustdesk'; pkill -x rustdesk; sleep 2
  echo "rustdesk processes left: $(pgrep -fc '/usr/share/rustdesk/rustdesk')"
}

step "install, fresh config"
stop_all
rm -rf $RC $UC $RL $UL $CLIHOME
mkdir -p $RC $UC
set_api $RC http://127.0.0.1:1; set_api $UC http://127.0.0.1:1
chown -R $U: $UH/.config
mark
if dpkg -s rustdesk >/dev/null 2>&1; then dpkg -i "$DEB" > /tmp/dpkg-$V.log 2>&1; else
  DEBIAN_FRONTEND=noninteractive apt-get install -yq "$DEB" > /tmp/dpkg-$V.log 2>&1; fi
echo "install exit=$? lib $(sha256sum /usr/share/rustdesk/lib/librustdesk.so | cut -c1-16)"
systemctl restart rustdesk
wait_for 90 '[ -n "$(userpid)" ] && synced_since' && echo "first sync seen" || echo "first sync NOT seen in 90 s"
echo "alice's --server: $(ps -o user= -p "$(userpid)" 2>/dev/null)"
loginctl show-session $(loginctl list-sessions --no-legend | awk '$3=="alice" && $4=="seat0" {print $1}') -p Type -p State -p Class

step "1. pull at start: root holds :7, alice's file :6, then the service starts"
stop_all
set_api $RC http://127.0.0.1:7; set_api $UC http://127.0.0.1:6; chown $U: $UC/RustDesk2.toml
mark
systemctl start rustdesk
wait_for 90 '[ -n "$(userpid)" ] && synced_since' && echo "sync seen" || echo "sync NOT seen in 90 s"
sleep 3; show; counts

step "2. push: a change in alice's --server (root CLI --option :8, routed to it, scratch HOME)"
mark
echo "cli: $(env HOME=$CLIHOME /usr/bin/rustdesk --option api-server http://127.0.0.1:8 2>&1 | tail -1)"
wait_for 30 '[ "$(api $RC)" = "http://127.0.0.1:8" ]' && echo "root has :8" || echo "root does NOT have :8 after 30 s"
show; counts

step "3. alice's --server restarts (as after a crash or an update)"
old=$(userpid); mark
pkill -u $U -f 'rustdesk --server'
wait_for 90 '[ -n "$(userpid)" ] && [ "$(userpid)" != "$old" ] && synced_since' && echo "new server synced" || echo "new server sync NOT seen in 90 s"
sleep 3; show; counts
echo "server holds: $(env HOME=$CLIHOME /usr/bin/rustdesk --option api-server 2>&1 | tail -1)"

step "4. alice's GUI (the non-server call site) starts in her session"
mark
sudo -u $U env XDG_RUNTIME_DIR=/run/user/$UI WAYLAND_DISPLAY=wayland-0 DBUS_SESSION_BUS_ADDRESS=unix:path=/run/user/$UI/bus \
  HOME=$UH LIBGL_ALWAYS_SOFTWARE=1 setsid /usr/bin/rustdesk > /dev/null 2>&1 < /dev/null &
wait_for 60 '[ "$(guilog | tail -n +$((G0 + 1)) | grep -c "sync config from root")" -gt 0 ]' && echo "GUI synced" || echo "GUI sync NOT seen in 60 s"
echo "GUI running as: $(ps -o user= -C rustdesk | sort | uniq -c | tr -s ' ' | paste -sd,)"
show; counts

step "pack the logs (encrypted)"
stop_all
journalctl -u rustdesk --no-pager -o short-precise > /tmp/journal-$V.log 2>&1
tar -cf /tmp/logs-$V.tar $RL $UL /tmp/journal-$V.log /tmp/dpkg-$V.log 2>/dev/null
openssl rand -hex 32 > /tmp/k
openssl enc -aes-256-cbc -pbkdf2 -salt -pass file:/tmp/k -in /tmp/logs-$V.tar -out /root/logs-$V.tar.enc
openssl pkeyutl -encrypt -pubin -inkey /root/logs.pub.pem -in /tmp/k -out /root/logs-$V.key.enc
rm -f /tmp/k /tmp/logs-$V.tar
ls -l /root/logs-$V.*
