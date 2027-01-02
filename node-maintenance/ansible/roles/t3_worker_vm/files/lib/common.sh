# shellcheck shell=bash
# Shared by t3vm-validate and t3vm-install. Sourced, never run.
lib=/usr/local/lib/t3vm
etc=/etc/t3vm
prom=/var/lib/node_exporter/textfile
case_dropin=/run/systemd/system/t3vm.slice.d/validate-case.conf
set -a
# shellcheck source=/dev/null
. "$etc/env"
set +a

die() {
  echo "STOP: $*" >&2
  exit 1
}
metric() { awk -v m="$1" '$1 == m {print $2}' "$prom/t3vm.prom" 2>/dev/null; }
check_now() { systemctl start t3vm-state.service; }

refuse_if_marked() {
  [ "$(id -u)" = 0 ] || die "run this with sudo"
  [ ! -e "$etc/off" ] || die "the emergency stop is on. Undo it first: sudo rm $etc/off"
  [ ! -e "$etc/removing" ] || die "a removal is under way, or it stopped half way"
}

# The VM's own start guard would wait for this without an end. Any file stands in for the disk here.
need_reserve() {
  DISK=$etc/env POLL=1 timeout 3 "$lib/wait-ready" ||
    die "the pods may still use the memory that the VM needs. The kubelet on this node has no memory reserve yet"
}

# Loads the full list in one step. Never restart the unit instead: a restart deletes the rule first.
# With the emergency mark it must not bring back a rule that t3vm-off or a person removed. systemd does not
# look at the mark at a reload.
load_rule() { systemctl start t3vm-wall.service && [ ! -e "$etc/off" ] && systemctl reload t3vm-wall.service; }

# Undoes what a killed validation can leave: a weaker list on the slice or in the loaded rule. If no rule is loaded,
# it loads none, because the first load belongs to first-load.
repair_blocks() {
  local tables
  systemctl stop t3vm-net.service || die "the VM's network does not stop"
  rm -f "$case_dropin" && systemctl daemon-reload || die "the address block on the slice could not be restored"
  tables=$(nft list tables) || die "nft does not answer"
  if grep -qw 'inet t3vm' <<<"$tables"; then
    load_rule || die "the firewall rule does not load"
  else
    # If somebody else deleted the table, the unit still counts as active, and first-load's start would do nothing.
    systemctl stop t3vm-wall.service
  fi
  "$lib/first-load" || die "the first load of the firewall rule did not pass, see above"
}

# Returns only if no process of the VM is left: QEMU can write to $DIR, and root is about to work there.
stop_vm() {
  local group=/sys/fs/cgroup/t3vm.slice/t3vm.service
  systemctl stop t3vm.service || die "systemd does not stop the VM"
  [ ! -e "$group" ] || grep -qsx 'populated 0' "$group/cgroup.events" || [ ! -e "$group" ] || die "a process of the VM does not stop"
}

start_vm() {
  systemctl reset-failed t3vm.service t3vm-net.service 2>/dev/null
  timeout 300 systemctl start t3vm.service
}

wait_ssh() { # SECONDS
  local end=$((SECONDS + $1))
  while [ "$SECONDS" -lt "$end" ]; do
    # A check that failed leaves the numbers of an earlier one.
    if check_now && [ "$(metric t3vm_ssh_up)" = 1 ]; then return 0; fi
    sleep 2
  done
  return 1
}
