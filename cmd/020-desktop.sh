set -x
source $HOME/w/src/lib/common.sh
vm 'export DEBIAN_FRONTEND=noninteractive; apt-get update -q >/dev/null; apt-get install -yq ubuntu-desktop-minimal > /tmp/apt.log 2>&1; echo apt=$?; tail -2 /tmp/apt.log; systemctl set-default graphical.target; dpkg -l gnome-shell gdm3 | tail -2'
# Log alice in at boot, so a real seat0 desktop session exists.
vm 'printf "[daemon]\nAutomaticLoginEnable=true\nAutomaticLogin=alice\n" > /etc/gdm3/custom.conf; cat /etc/gdm3/custom.conf'
vm 'systemctl reboot' || true
sleep 20; wait_ssh
sleep 50
vm_state
