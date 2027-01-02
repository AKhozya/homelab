#!/bin/bash
# Removes the worker VM's units, rule, scripts and metrics from a node. Ansible feeds it to `bash -s` as root, so it
# needs no file on the node and also works if an earlier install stopped half way. Disk, user and packages stay.
#   remove: prints a line for each thing it removes, and nothing if nothing was there.   check: only prints them.
# Each step treats an absent thing as done, so a run that was interrupted anywhere can be repeated.
# It deletes only the names listed here. A new file of the role or of its scripts must be added:
# tests/test-offline.sh fails if the role installs a file that this leaves behind.
set -u

units=/etc/systemd/system prom=/var/lib/node_exporter/textfile etc=/etc/t3vm lib=/usr/local/lib/t3vm
all_units=(t3vm{,-net,-ssh,-state,-fence,-probe,-wall}.service t3vm-ssh.socket t3vm-{start,state}.timer t3vm.slice)
files=(
  "$units"/sockets.target.wants/t3vm-ssh.socket "$units"/timers.target.wants/t3vm-{start,state}.timer
  "${all_units[@]/#/$units/}"
  /run/systemd/system/t3vm.slice.d/validate-case.conf /etc/tmpfiles.d/t3vm.conf
  /usr/local/sbin/t3vm-{install,off,validate}
  "$lib"/{common,fence,first-load,phase2-stop,probe,qmp,run-qemu,state,stop,t3vm.nft,wait-ready}
  /run/t3vm/{passt,qmp}.sock /var/lib/t3vm-last-fence-failure{,.tmp}
)
# These go after the units: until then the marks keep the VM off.
last_files=(
  "$etc"/{env,lan-addresses,test.env,extra,installed,off,removing} "$etc"/skip-phase2-stop{,.tmp,.used}
  "$prom"/t3vm{,_stop}.prom{,.tmp}
)
# The very last one, and only if all others are gone: while it exists, the alerts are on.
alerts=$prom/t3vm_expected.prom
folders=(/run/systemd/system/t3vm.slice.d "$lib" /run/t3vm "$etc")

leftovers() {
  local p
  for p in "${files[@]}" "${last_files[@]}" "$alerts"; do
    if [ -e "$p" ] || [ -L "$p" ]; then echo "$p"; fi
  done
  # A folder that holds only other files is not ours to remove.
  for p in "${folders[@]}"; do
    if [ -d "$p" ] && [ -z "$(ls -A "$p")" ]; then echo "$p"; fi
  done
  if nft list table inet t3vm >/dev/null 2>&1; then echo "the firewall table inet t3vm"; fi
  if pgrep -u t3vm >/dev/null 2>&1; then echo "processes of the user t3vm"; fi
}

timer_ran=0
give_up() {
  [ "$timer_ran" = 0 ] || systemctl start t3vm-state.timer
  echo "REMOVAL STOPPED: $*. The firewall rule, the checks and the alerts stay. The next run tries again" >&2
  exit 1
}
# After the rule is gone. The alerts stay, because their file goes last.
incomplete() {
  echo "REMOVAL INCOMPLETE: $*. The VM is stopped and its firewall rule is gone. The alerts stay. The next run tries again" >&2
  exit 1
}
# A unit that does not exist is inactive too. Without an answer from systemd nothing counts as stopped.
stopped() {
  local state
  state=$(systemctl show -p ActiveState --value "$1") && { [ "$state" = inactive ] || [ "$state" = failed ]; }
}

main() {
  local list p left
  list=$(leftovers)
  [ -n "$list" ] || exit 0
  if [ "${1:-}" != remove ]; then
    sed 's/^/would remove /' <<<"$list"
    exit 0
  fi

  # Both VM services refuse to start while this mark exists, so the state check cannot bring the network back.
  { mkdir -p "$etc" && touch "$etc/removing"; } || give_up "could not write $etc/removing"
  if [ "$(systemctl is-active t3vm-state.timer)" = active ]; then timer_ran=1; fi
  systemctl disable --now t3vm-start.timer t3vm-ssh.socket 2>/dev/null
  systemctl stop t3vm-ssh.service 2>/dev/null
  timeout 200 systemctl stop t3vm.service 2>/dev/null
  systemctl stop t3vm-net.service 2>/dev/null

  systemctl stop t3vm-state.timer 2>/dev/null
  for _ in $(seq 60); do
    ! stopped t3vm-state.service || break
    sleep 1
  done
  for p in "${all_units[@]}"; do
    case $p in t3vm-wall.service | t3vm.slice) continue ;; esac
    stopped "$p" || give_up "$p still runs, or systemd does not answer"
  done
  # A process can outlive its unit, and the entry of its user.
  if [ -e /sys/fs/cgroup/t3vm.slice ] && ! grep -qx 'populated 0' /sys/fs/cgroup/t3vm.slice/cgroup.events; then
    give_up "a process is left in t3vm.slice"
  fi
  getent passwd t3vm >/dev/null
  case $? in
  0)
    left=$(pgrep -lu t3vm)
    [ $? -le 1 ] || give_up "pgrep does not answer"
    [ -z "$left" ] || give_up "a process of the user t3vm is left: ${left//$'\n'/, }"
    ;;
  2) ;; # no such user
  *) give_up "the list of users cannot be read" ;;
  esac

  if command -v nft >/dev/null; then
    systemctl stop t3vm-wall.service 2>/dev/null
    nft delete table inet t3vm 2>/dev/null
    left=$(nft list tables) || give_up "nft does not answer"
    if grep -qw 'inet t3vm' <<<"$left"; then give_up "the firewall rule is still loaded"; fi
  fi

  systemctl disable t3vm-state.timer 2>/dev/null
  systemctl stop t3vm.slice 2>/dev/null # empty by now, but it would stay active without its file
  rm -f "${files[@]}" || incomplete "could not delete all files, see above"
  systemctl daemon-reload
  # Names only this role's units: another failed unit on the node must stay visible.
  systemctl reset-failed "${all_units[@]}" 2>/dev/null
  rm -f "${last_files[@]}" || incomplete "could not delete the files in $etc or the metrics, see above"
  rm -f "$alerts" || incomplete "could not delete $alerts"
  sed 's/^/removed /' <<<"$list"
  for p in "${folders[@]}"; do
    if [ -d "$p" ] && ! rmdir "$p" 2>/dev/null; then
      echo "kept $p with files that this role did not write: $(ls -A "$p" | tr '\n' ' ')"
    fi
  done
  exit 0
}

# The script arrives on stdin, so nothing in main may read from it.
main "$@" </dev/null
