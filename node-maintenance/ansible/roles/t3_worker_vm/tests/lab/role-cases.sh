#!/bin/bash
# The role itself on the test machine: on, off, twice, half way, with a running guest. Runs on the workstation.
#   LAB_HOST=name LAB_ADDRESS=ip LAB_SSH="-F ssh.config" role-cases.sh [CASE...]
# LAB_HOST is a throwaway machine that lab-host.sh prepared, with /tmp/guest.tar (README.md). Each case begins with `off`.
set -u
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
: "${LAB_HOST:?}" "${LAB_ADDRESS:?}"
read -ra ssh_args <<<"${LAB_SSH:-}"
export ANSIBLE_ROLES_PATH=$here/../../.. ANSIBLE_SSH_COMMON_ARGS=${LAB_SSH:-} ANSIBLE_HOST_KEY_CHECKING=False
export ANSIBLE_PYTHON_INTERPRETER=/usr/bin/python3
log=$(mktemp)
bad=0
ok() { # NAME GOT WANT
  if [ "$2" = "$3" ]; then echo "PASS $1"; else
    echo "FAIL $1: got '$2', want '$3'"
    bad=1
  fi
}
play() { ansible-playbook -i "$LAB_HOST," -e "lab_address=$LAB_ADDRESS" "$here/play.yml" "$@" >"$log" 2>&1 </dev/null; }
on() { play "$@"; }
off() { play -e t3_worker_vm_enabled=false "$@"; }
changed() { grep -o 'changed=[0-9]*' "$log" | tail -1; }
# One line of output, words separated by one space.
node() { ssh "${ssh_args[@]}" "$LAB_HOST" sudo bash -s <<<"$1" | tr '\n' ' ' | sed 's/ *$//'; }
# Counts what the role owns on the node, apart from the disk, the user and the packages.
left() {
  node 'shopt -s nullglob
    set -- /etc/systemd/system/t3vm* /etc/systemd/system/*.wants/t3vm* /run/systemd/system/t3vm* /etc/t3vm \
      /usr/local/lib/t3vm /usr/local/sbin/t3vm-* /etc/tmpfiles.d/t3vm.conf /run/t3vm \
      /var/lib/node_exporter/textfile/t3vm* /var/lib/t3vm-last-fence-failure
    n=0; for f; do [ ! -e "$f" ] || n=$((n + 1)); done
    echo $n $(nft list tables | grep -c t3vm) $(ps -o pid= -u t3vm 2>/dev/null | wc -l) $(systemctl list-units --all --no-legend "t3vm*" | wc -l)'
}
none="0 0 0 0"
state() {
  node 'for u in t3vm t3vm-net t3vm-ssh.socket t3vm-state.timer t3vm-start.timer; do systemctl is-active $u; done
    for u in t3vm-ssh.socket t3vm-state.timer t3vm-start.timer; do systemctl is-enabled $u; done
    nft list tables | grep -c t3vm; cat /var/lib/node_exporter/textfile/t3vm_expected.prom 2>/dev/null'
}
idle="inactive inactive inactive inactive inactive disabled disabled disabled 0"
listening() { node 'ss -Hltn "sport = :65322" | wc -l'; }
ssh_up() {
  node 'for _ in $(seq 60); do
      systemctl start t3vm-state
      grep -q "ssh_up 1" /var/lib/node_exporter/textfile/t3vm.prom && break
      sleep 2
    done; grep -c "ssh_up 1" /var/lib/node_exporter/textfile/t3vm.prom'
}
# The small guest of the validation stands in for an installed VM.
installed() {
  on
  ok "validation" "$(node '/usr/local/sbin/t3vm-validate run /tmp/guest.tar 10.42.0.7:8080 >/var/tmp/validate.log 2>&1; echo $?')" 0
  node 'touch /etc/t3vm/installed'
  on
}

case_clean() {
  ok "off on a node without leftovers: nothing changes" "$(changed) $(left)" "changed=0 $none"
  off --check
  ok "the same in check mode" "$(changed)" "changed=0"
}

case_first() {
  node 'pacman -Rdd --noconfirm passt; rm -rf /mnt/k8s-storage/t3vm; userdel t3vm' >/dev/null 2>&1
  ok "no package, no user" "$(node 'command -v passt; id t3vm 2>&1 | grep -c "no such user"')" 1
  on
  ok "on: package, user and folder created" \
    "$(node 'id -un t3vm; command -v passt; stat -c "%U %a" /mnt/k8s-storage/t3vm')" \
    "t3vm /usr/bin/passt t3vm 700"
  ok "on: starts nothing, enables nothing, loads no rule" "$(state)" "$idle"
  on
  ok "on again: nothing changes" "$(changed)" "changed=0"
  off --check
  ok "off in check mode removes nothing" "$(changed) $(node 'ls /usr/local/sbin/t3vm-off')" "changed=1 /usr/local/sbin/t3vm-off"
  off
  ok "off after a full install" "$(changed) $(left)" "changed=1 $none"
}

case_half() {
  local broken='{"t3_worker_vm_memory": "{{ no_such_variable }}"}'
  on -e "$broken"
  ok "an install that fails half way" "$? $(node 'ls /usr/local/sbin/t3vm-off; ls /etc/systemd/system | grep -c t3vm')" \
    "2 /usr/local/sbin/t3vm-off 0"
  off
  ok "off after it" "$(changed) $(left)" "changed=1 $none"
  on -e "$broken"
  on
  ok "on after it" "$? $(state)" "0 $idle"
}

case_installed() {
  local vm
  installed
  ok "installed: runs, enabled, watched" "$(state) $(listening)" \
    "active active active active active enabled enabled enabled 1 t3vm_expected 1 1"
  on
  ok "installed, on again: nothing changes" "$(changed)" "changed=0"

  vm=$(node 'systemctl show -p MainPID --value t3vm')
  node 'echo "# older version" >>/etc/systemd/system/t3vm-ssh.socket'
  on
  ok "changed socket unit: listens, the VM was not restarted" "$(listening) $(node 'systemctl show -p MainPID --value t3vm')" "1 $vm"
  # Active, its file is right, and nothing listens: what a run leaves that stopped right after the reload.
  node 'cp /etc/systemd/system/t3vm-ssh.socket /root/socket; echo "# older" >>/etc/systemd/system/t3vm-ssh.socket
    sed -i s/65322/65323/ /etc/systemd/system/t3vm-ssh.socket; systemctl daemon-reload; systemctl restart t3vm-ssh.socket
    cp /root/socket /etc/systemd/system/t3vm-ssh.socket; systemctl daemon-reload'
  ok "  before" "$(node 'systemctl is-active t3vm-ssh.socket') $(listening)" "active 0"
  on
  ok "an active socket that does not listen: repaired" "$(listening)" 1

  node '/usr/local/sbin/t3vm-off' >/dev/null
  on
  ok "on with the emergency mark: it stays, no rule, no network" \
    "$(node 'ls /etc/t3vm/off; nft list tables | grep -c t3vm; systemctl is-active t3vm-net')" "/etc/t3vm/off 0 inactive"
  node 'rm /etc/t3vm/off; systemctl start t3vm-wall t3vm-net'

  # Another unit's failure must stay visible. And a killed validation left both blocks weak.
  node 'systemd-run -q --unit=unrelated false; mkdir -p /run/systemd/system/t3vm.slice.d
    printf "[Slice]\nIPAddressDeny=\n" >/run/systemd/system/t3vm.slice.d/validate-case.conf; systemctl daemon-reload
    nft delete element inet t3vm private4 "{ 192.168.0.0/16 }"'
  ok "  before" "$(node 'pgrep -cu t3vm qemu; systemctl is-failed unrelated')" "1 failed"
  off
  ok "off with a running VM: all gone" "$(changed) $(left)" "changed=1 $none"
  ok "the disk stays, and another unit's failure too" \
    "$(node 'ls /mnt/k8s-storage/t3vm/test/disk.raw; systemctl is-failed unrelated; systemctl reset-failed unrelated')" \
    "/mnt/k8s-storage/t3vm/test/disk.raw failed"
  off
  ok "off again: nothing changes" "$(changed)" "changed=0"
}

case_stuck() {
  local rc
  installed
  # A process that the units do not know.
  node 'systemd-run -q --unit=stray --uid=t3vm sleep 9999'
  off
  rc=$?
  ok "a process is left: the removal fails and says why" "$rc $(grep -c 'a process of the user t3vm is left' "$log" | sed 's/[1-9][0-9]*/yes/')" "2 yes"
  ok "rule, checks and alerts stay" \
    "$(node 'nft list tables | grep -c t3vm; systemctl is-active t3vm-state.timer; cat /var/lib/node_exporter/textfile/t3vm_expected.prom; ls /etc/t3vm/removing')" \
    "1 active t3vm_expected 1 /etc/t3vm/removing"
  node 'systemctl stop stray'
  on
  node 'systemctl start t3vm'
  ok "on after half a removal: the mark is gone and the VM starts" "$(node 'ls /etc/t3vm | grep -c removing') $(ssh_up)" "0 1"
  # A state check that is slow while the removal runs must not bring the network back.
  node 'mkdir -p /run/systemd/system/t3vm-state.service.d
    printf "[Service]\nExecStartPre=/usr/bin/sleep 40\n" >/run/systemd/system/t3vm-state.service.d/case.conf
    systemctl daemon-reload; systemctl stop t3vm-state.timer; systemctl start --no-block t3vm-state.service'
  off
  # The removal keeps files that are not the role's. This one would delay every later check by 40 s.
  node 'rm -r /run/systemd/system/t3vm-state.service.d; systemctl daemon-reload'
  ok "off while a state check runs" "$(changed) $(left)" "changed=1 $none"
}

case_early() {
  on
  node 'rm -rf /mnt/k8s-storage/t3vm/test /mnt/k8s-storage/early.iso'
  ssh "${ssh_args[@]}" "$LAB_HOST" 'cat >/tmp/reset-image.py' <"$here/reset-image.py"
  ok "a guest that restarts too early: 3 starts, then it gives up" \
    "$(node 'cd /; python3 /tmp/reset-image.py /mnt/k8s-storage/early.iso
      /usr/local/sbin/t3vm-install /mnt/k8s-storage/early.iso >/var/tmp/early.log 2>&1
      echo $? $(grep -c "^installing, start" /var/tmp/early.log) $(grep -c "three starts" /var/tmp/early.log)')" "1 3 1"
  ok "disk and ISO stay, no mark, nothing runs" \
    "$(node 'cd /mnt/k8s-storage/t3vm; ls disk.raw install.iso; ls /etc/t3vm; pgrep -cu t3vm qemu')" \
    "disk.raw install.iso env lan-addresses 0"
  ok "a second try refuses to overwrite the disk" \
    "$(node 'cp /mnt/k8s-storage/t3vm/install.iso /tmp/i.iso; /usr/local/sbin/t3vm-install /tmp/i.iso 2>&1 | grep -c "a VM disk exists"')" 1
  node 'cd /mnt/k8s-storage/t3vm && rm -f disk.raw install.iso vars.fd /tmp/i.iso'
}

[ $# -gt 0 ] || set -- clean first half installed stuck early
for c in "$@"; do
  declare -F "case_$c" >/dev/null || {
    echo "no case $c"
    exit 2
  }
  echo "== $c"
  # Twice: the first may have something to remove, and the cases look at what the second one says.
  { off && off; } || {
    echo "FAIL off did not run"
    tail -20 "$log"
    exit 1
  }
  "case_$c"
done
exit "$bad"
