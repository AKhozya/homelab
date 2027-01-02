#!/bin/bash
# Tests the worker VM's units on this node with a small throwaway guest, before a real VM exists. Root.
#   t3vm-validate run GUEST.tar POD-IP:PORT   loads the firewall rule for the first time, tests both blocks and the logs,
#                                             and leaves the guest running for check V9. It then ignores the power button
#   t3vm-validate v11 [no-run-pending]        starts that guest again and lets the next reboot run skip its stop once
#   t3vm-validate remove                      removes the guest, the rule and the skip file
# How to build GUEST.tar: files/guest/Dockerfile in the role. The pod is any running pod with an open port.
set -u
# shellcheck source=node-maintenance/ansible/roles/t3_worker_vm/files/lib/common.sh
. /usr/local/lib/t3vm/common

skip=$etc/skip-phase2-stop
guest_marker=MARKERguestTEXT
pass=0 fail=0
ok() { # NAME GOT WANT
  if [ "$2" = "$3" ]; then
    echo "PASS $1"
    pass=$((pass + 1))
  else
    echo "FAIL $1: got '$2', want '$3'"
    fail=$((fail + 1))
  fi
}
console() { "$lib/qmp" ringbuf-read '{"device":"con","size":1048576}' 2>/dev/null | tr -d '\r'; }
checked() { check_now || die "the state check itself failed. See: systemctl status t3vm-state.service"; }
# Counts the guest's marker in FILE. CONTROL is text that must be there, so that an empty answer does not pass.
no_marker() { # NAME CONTROL FILE
  ok "$1 has no text from the guest" "$(grep -acF "$guest_marker" "$3") $(grep -qaF "$2" "$3" && echo readable)" "0 readable"
}
net_state() { systemctl is-active t3vm-net.service; }

# Turns t3vm.service into the test guest. MODE ignore: it ignores the power button.
guest_files() { # MODE TARGETS
  printf '%s\n' DISK=/var/lib/t3vm/test/disk.raw MEM=1G CPUS=2 >"$etc/test.env"
  printf '%s\n' -kernel /var/lib/t3vm/test/vmlinuz-virt -initrd /var/lib/t3vm/test/i.gz \
    -append "console=ttyS0 quiet gmode=$1 targets=$2" >"$etc/extra"
}
start_guest() {
  start_vm && wait_ssh 180 || die "the test guest does not answer. See: systemctl status t3vm t3vm-net t3vm-fence"
}

undo_case() {
  rm -f "$case_dropin"
  systemctl daemon-reload
  load_rule
}
leave() {
  trap '' INT TERM HUP
  undo_case
  systemctl start t3vm-state.timer
}
# The block is weaker now. The next check must see it and cut the network, and after the undo both must come back.
broken_case() { # NAME
  checked
  ok "$1: the check sees it and cuts the network" "$(metric t3vm_fenced) $(net_state)" "0 inactive"
  undo_case
  checked
  for _ in $(seq 30); do
    [ "$(net_state)" != active ] || break
    sleep 1
  done
  ok "$1: undone, the network is back" "$(metric t3vm_fenced) $(net_state)" "1 active"
}

run() {
  [ $# = 2 ] || die "usage: t3vm-validate run GUEST.tar POD-IP:PORT"
  local tar=$1 targets name rest since seen got list range bad=0
  [[ "$2" =~ ^[0-9.]+:[0-9]+$ ]] || die "not an address and port: $2"
  refuse_if_marked
  [ ! -e "$etc/installed" ] && [ ! -e "$DIR/disk.raw" ] || die "a real VM disk exists here"
  [ -r "$tar" ] || die "cannot read $tar"
  need_reserve
  rm -f "$skip" "$skip.used"
  targets=$TARGETS,pod:$2

  echo "== this node reaches every target, so a refusal below means something"
  while IFS=: read -r name rest; do
    timeout 5 bash -c "exec 3<>/dev/tcp/${rest/:/\/}" 2>/dev/null || {
      echo "  not reachable from this node: $name $rest"
      bad=1
    }
  done < <(tr , '\n' <<<"$targets")
  [ "$bad" = 0 ] || die "the guest's results would prove nothing. Fix the target, then run this again"

  echo "== the firewall rule, loaded for the first time"
  repair_blocks

  stop_vm
  rm -rf "$DIR/test"
  install -d -m 700 "$DIR/test"
  tar -xf "$tar" -C "$DIR/test" --no-same-owner vmlinuz-virt i.gz || die "not a guest archive: $tar"
  truncate -s 1G "$DIR/test/disk.raw"
  cp /usr/share/edk2/x64/OVMF_VARS.4m.fd "$DIR/test/vars.fd"
  chown -R t3vm: "$DIR/test"
  # The gateway's port is k3s's local way to the API server on this node's loopback. Only the guest can test that path.
  targets+=,gateway:10.77.0.1:6444
  guest_files normal "$targets"
  since=$(date '+%F %T')
  systemctl start t3vm-state.timer
  start_guest

  echo "== the guest"
  seen=$(mktemp)
  for _ in $(seq 60); do
    console >>"$seen" # reading it empties it
    [ "$(grep -c '^END' "$seen")" -lt 2 ] || break
    sleep 3
  done
  while IFS=: read -r name _; do
    got="$(grep -c "^T $name open" "$seen") open, $(grep -c "^T $name blocked" "$seen") blocked"
    case $name in
    inet | dns) ok "guest reaches $name ($got)" "$([ "${got%% *}" -ge 1 ] && echo yes)" yes ;;
    *) ok "guest never reaches $name ($got)" "$([ "${got%% *}" = 0 ] && [[ "$got" != *" 0 blocked" ]] && echo yes)" yes ;;
    esac
  done < <(tr , '\n' <<<"$targets,dns")

  echo "== no text from the guest in this node's logs"
  ok "control: the guest writes its marker to its console" "$(grep -q "$guest_marker" "$seen" && echo yes)" yes
  journalctl --since "$since" --no-pager -a -o export >"$seen" || : >"$seen" # half a journal proves nothing
  no_marker journal "UNIT=t3vm.service" "$seen"
  systemctl status 't3vm*' --no-pager -l -n 1000 >"$seen" 2>&1
  no_marker "systemctl status" "t3vm.service - T3 worker VM" "$seen"
  rm "$seen"

  echo "== each block broken on purpose, while the other one stands"
  systemctl stop t3vm-state.timer
  trap leave EXIT
  trap 'exit 1' INT TERM HUP
  checked
  ok "both blocks proven before" "$(metric t3vm_fenced)" 1
  list=$(sed -n 's/^IPAddressDeny=//p' /etc/systemd/system/t3vm.slice)
  mkdir -p "${case_dropin%/*}"
  for range in all 10.0.0.0/8 192.168.0.0/16 172.16.0.0/12 100.64.0.0/10 169.254.0.0/16 224.0.0.0/4; do
    if [ "$range" = all ]; then got=; else got=$(tr ' ' '\n' <<<"$list" | grep -vxF "$range" | tr '\n' ' '); fi
    printf '[Slice]\nIPAddressDeny=\nIPAddressDeny=%s\n' "$got" >"$case_dropin"
    systemctl daemon-reload
    broken_case "slice without $range"
    # Both commands fail if no rule is loaded.
    if [ "$range" = all ]; then
      nft delete table inet t3vm
    else
      nft delete element inet t3vm private4 "{ $range }"
    fi || die "could not change the loaded rule"
    broken_case "firewall rule without $range"
  done
  leave
  trap - EXIT INT TERM HUP

  echo "== the guest for check V9: it ignores the power button"
  systemctl stop t3vm.service
  guest_files ignore "$targets"
  start_guest
  ok "it runs behind both blocks" "$(metric t3vm_running) $(metric t3vm_ssh_up) $(metric t3vm_fenced)" "1 1 1"

  if [ -e "$etc/off" ]; then echo "NOTE: the emergency mark $etc/off exists"; else echo "No emergency mark."; fi
  echo "passed $pass, failed $fail"
  [ "$fail" = 0 ]
}

v11() {
  refuse_if_marked
  # The unattended run starts on Saturday 04:30 UTC. It must never find a skip file.
  local now
  now=$(date -u +%u%H%M)
  if [ "$now" -ge 52000 ] && [ "$now" -lt 61200 ]; then
    die "not between Friday 20:00 and Saturday 12:00 UTC: the unattended reboot run could use the skip file"
  fi
  [ "${1:-}" = no-run-pending ] || die "first make sure that no reboot run is still unfinished. On the control plane:
  ls /var/lib/node-maintenance/phase2-pending
  systemctl is-active node-maintenance-phase1 node-maintenance-phase2
If that file does not exist and both say inactive, run: sudo t3vm-validate v11 no-run-pending"
  [ -e "$DIR/test" ] || die "no test guest here. Start with: sudo t3vm-validate run"
  need_reserve
  repair_blocks
  sed -i 's/gmode=[a-z]*/gmode=ignore/' "$etc/extra"
  systemctl start t3vm-state.timer
  start_guest
  rm -f "$skip.used"
  touch "$skip"
  echo "Ready. Start the upgrade and reboot run now: the skip file counts for 4 hours and for one reboot of this node."
  echo "If you call it off: sudo t3vm-validate remove"
}

remove() {
  [ "$(id -u)" = 0 ] || die "run this with sudo"
  rm -f "$skip" "$skip.used" "$skip.tmp"
  [ ! -e "$etc/installed" ] || die "a real VM is installed here. Only the skip file was removed"
  [ ! -e "$DIR/disk.raw" ] || die "a real VM disk exists here. Only the skip file was removed"
  echo "stopping the test guest, which takes up to 150 s"
  # The timer first, so that no new check brings the network back. The next stop waits for a running one.
  systemctl stop t3vm.service
  systemctl stop t3vm-state.timer
  systemctl stop t3vm-state.service t3vm-net.service t3vm-ssh.socket t3vm-ssh.service
  local left
  left=$(pgrep -lu t3vm)
  [ $? = 1 ] || die "a process of the user t3vm is left, or pgrep does not answer: $left"
  systemctl stop t3vm-wall.service
  nft delete table inet t3vm 2>/dev/null
  local tables
  tables=$(nft list tables) || die "nft does not answer, so the firewall rule may still be loaded"
  if grep -qw 'inet t3vm' <<<"$tables"; then die "the firewall rule is still loaded"; fi
  rm -f "$case_dropin"
  systemctl daemon-reload
  rm -rf "$DIR/test"
  rm -f "$etc/test.env" "$etc/extra" "$prom/t3vm.prom" "$prom/t3vm_stop.prom" /var/lib/t3vm-last-fence-failure
  systemctl reset-failed 't3vm*' 2>/dev/null
  echo "Removed: the test guest, its disk, the firewall rule and the skip file."
}

case ${1:-} in
run | v11 | remove) "$@" ;;
*) die "usage: t3vm-validate run GUEST.tar POD-IP:PORT | v11 [no-run-pending] | remove" ;;
esac
