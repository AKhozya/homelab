#!/bin/bash
# Emergency stop: stops the VM's network and removes its firewall rule. The VM itself runs on, unless the mark
# below cannot be written. Root.
# Undo: sudo rm /etc/t3vm/off && sudo systemctl start t3vm-net.service
# The mark comes first: a unit that loads the rule or starts the network does not start while it exists, and passt's own start
# command looks for it again. So a passt from before the mark is killed below, and none starts after it.
# Without the mark anything could start passt again, so the rule stays.
set -u
trap '' INT TERM HUP PIPE # nothing may end this half way
bad=0
fail() {
  echo "FAILED: $*"
  bad=1
}
# Every process of the network unit, whatever its name. The kernel keeps this list, so it needs no answer from systemd.
net=/sys/fs/cgroup/t3vm.slice/t3vm-net.service
cut() { [ ! -e "$net" ] || grep -qsx 'populated 0' "$net/cgroup.events" || [ ! -e "$net" ]; }

mark=1
touch /etc/t3vm/off || mark=0
# The network dies before the rule goes, because the block on the slice may be missing too. Not through systemd: its stop
# can take a while, and a rule that hurts the node must go now.
{ echo 1 >"$net/cgroup.kill"; } 2>/dev/null
for _ in $(seq 20); do
  ! cut || break
  sleep 0.1
done
if [ "$mark" = 1 ] && cut; then nft delete table inet t3vm 2>/dev/null; fi

# Twice: the check that runs each minute can start one of these in the same moment, which cancels the first stop.
stop() { systemctl stop "$@" || systemctl stop "$@"; }
if [ "$mark" = 0 ]; then
  stop t3vm-start.timer t3vm-state.timer t3vm-state.service ||
    fail "systemd did not stop the VM's timers, so they can bring the network back within a minute"
  systemctl stop --no-block t3vm.service || fail "systemd did not take the order to stop the VM"
fi
stop t3vm-net.service || fail "systemd did not stop t3vm-net.service"

by_hand="If the rule hurts this node, delete it yourself: sudo nft delete table inet t3vm"
if [ "$mark" = 0 ]; then
  fail "the mark /etc/t3vm/off could not be written, so the network can come back, and the rule stays. $by_hand"
elif cut; then
  stop t3vm-wall.service || fail "systemd did not stop t3vm-wall.service"
  nft delete table inet t3vm 2>/dev/null # the network's start may have loaded it again meanwhile
  if ! tables=$(nft list tables); then
    fail "nft does not answer, so the rule may still be loaded"
  elif grep -qw 'inet t3vm' <<<"$tables"; then
    fail "the rule is still loaded"
  fi
else
  # Stopping t3vm-wall.service would delete the rule too.
  fail "nothing proves that the VM's network has stopped, so the rule stays. $by_hand"
fi
[ "$bad" = 0 ] || exit 1
echo "VM network off, rule removed"
