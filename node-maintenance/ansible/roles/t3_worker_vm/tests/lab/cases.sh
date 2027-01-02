#!/bin/bash
# What can go wrong on a worker with the VM, tried on the test machine after `t3vm-validate run` has passed there.
# Root. cases.sh [CASE...]: all cases by default. Exit 1 if one check fails.
set -u
lib=/usr/local/lib/t3vm etc=/etc/t3vm prom=/var/lib/node_exporter/textfile dir=/mnt/k8s-storage/t3vm
bad=0
ok() { # NAME GOT WANT
  if [ "$2" = "$3" ]; then echo "PASS $1"; else
    echo "FAIL $1: got '$2', want '$3'"
    bad=1
  fi
}
metric() { awk -v m="$1" '$1 == m {print $2}' "$prom/t3vm.prom"; }
check() { systemctl start t3vm-state.service; }
act() { systemctl is-active "$1"; }
rule() { nft list tables | grep -c 'inet t3vm'; }
elements() { nft list set inet t3vm private4 | grep -o '/[0-9]*' | wc -l; }
count() { pgrep -cu t3vm "$1"; }
pid() { systemctl show -p MainPID --value "$1"; }
until_ok() { # SECONDS COMMAND...
  local end=$((SECONDS + $1))
  until "${@:2}"; do
    [ "$SECONDS" -lt "$end" ] || return 1
    sleep 0.3
  done
}
is() { [ "$(act "$1")" = "$2" ]; }
ssh_up() { check && [ "$(metric t3vm_ssh_up)" = 1 ]; }
new_pid() { # UNIT OLD-PID
  local now
  now=$(pid "$1")
  [ "$now" != 0 ] && [ "$now" != "$2" ] && is "$1" active
}
# Without a process, systemd says 0, and `kill -9 0` would end this script.
slay() { # UNIT SIGNAL: prints the old process ID
  local p
  p=$(pid "$1")
  [[ "$p" =~ ^[1-9][0-9]*$ ]] && kill "-$2" "$p" && echo "$p"
}
return_bad() { # WHY: for a case that cannot go on
  ok "$1" no yes
  return 1
}
mode() { sed -i "s/gmode=[a-z]*/gmode=$1/" "$etc/extra"; }
up() {
  rm -f "$etc/off"
  systemctl reset-failed 't3vm*' 2>/dev/null
  systemctl start t3vm-wall t3vm-net t3vm
  until_ok 120 ssh_up || ok "guest up" no yes
}
# v11 refuses around the weekend's unattended run, so these cases tell it that today is Wednesday.
mkdir -p /run/wednesday
printf '%s\n' '#!/bin/bash' '[ "$*" = "-u +%u%H%M" ] && echo 31200 || exec /usr/bin/date "$@"' >/run/wednesday/date
chmod 755 /run/wednesday/date
v11() { PATH=/run/wednesday:$PATH t3vm-validate v11 no-run-pending; }
as_vm_user() { setpriv --reuid=t3vm --regid=t3vm --clear-groups "$@"; }
dropin() { # UNIT LINE...
  mkdir -p "/run/systemd/system/$1.d"
  printf '%s\n' '[Service]' "${@:2}" >"/run/systemd/system/$1.d/case.conf"
  systemctl daemon-reload
}
undrop() {
  rm -rf "/run/systemd/system/$1.d"
  systemctl daemon-reload
}

# The check must not pass if it proves nothing.
case_probe() {
  up
  iptables -I OUTPUT -d 10.43.0.1 -j DROP
  check
  ok "something else refuses the packets: no proof" "$(metric t3vm_fenced)" 0
  iptables -D OUTPUT -d 10.43.0.1 -j DROP
  mv $lib/probe /root/probe
  check
  ok "probe missing: no proof" "$(metric t3vm_fenced)" 0
  mv /root/probe $lib/probe
  mkdir -p /run/systemd/system/t3vm.slice.d
  printf '[Slice]\nIPAddressAllow=\nIPAddressDeny=127.0.0.0/8\n' >/run/systemd/system/t3vm.slice.d/case.conf
  systemctl daemon-reload
  check
  ok "loopback refused too: no proof" "$(metric t3vm_fenced)" 0
  undrop t3vm.slice
  check
  ok "back" "$(metric t3vm_fenced)" 1
}

case_passt() {
  up
  local p
  p=$(slay t3vm-net KILL) || return_bad "passt did not run" || return
  until_ok 40 new_pid t3vm-net "$p"
  ok "passt killed: a new one runs" "$(act t3vm-net)" active
  mkdir -p /run/systemd/system/t3vm.slice.d
  printf '[Slice]\nIPAddressDeny=\n' >/run/systemd/system/t3vm.slice.d/case.conf
  systemctl daemon-reload
  slay t3vm-net KILL >/dev/null || ok "passt ran before the second kill" no yes
  sleep 20
  ok "killed while the slice block is gone: stays down" "$(count passt)" 0
  undrop t3vm.slice
  until_ok 40 is t3vm-net active
  ok "block back: returns without the state check" "$(act t3vm-net)" active
}

case_stop() {
  local s p x
  systemctl stop t3vm
  mode ignore
  up
  s=$SECONDS
  systemctl stop t3vm
  ok "a guest that ignores the button: killed at 20 s" "$((SECONDS - s >= 20 && SECONDS - s <= 25))" 1
  x=$(awk '{print $2}' $prom/t3vm_stop.prom)
  ok "the forced stop is recorded" "$(($(date +%s) - x < 15))" 1
  sleep 32
  ok "no restart after it" "$(count qemu)" 0

  mode off
  systemctl reset-failed t3vm
  systemctl start t3vm
  until_ok 60 is t3vm inactive
  sleep 32
  ok "a guest that turns itself off stays off" "$(act t3vm)" inactive
  ok "and is no forced stop" "$(awk '{print $2}' $prom/t3vm_stop.prom)" "$x"

  mode normal
  up
  p=$(slay t3vm SEGV) || return_bad "QEMU did not run" || return
  until_ok 60 new_pid t3vm "$p"
  check
  ok "QEMU crashed: started again and counted" "$(act t3vm) $(metric t3vm_restarts)" "active 1"
  until_ok 120 ssh_up
  # Hold QEMU's only control connection for 8 s.
  python3 -c 'import socket,time; s=socket.socket(socket.AF_UNIX); s.connect("/run/t3vm/qmp.sock"); time.sleep(8)' &
  sleep 1
  systemctl stop t3vm
  ok "control socket busy: still a clean stop" "$(systemctl show -p Result --value t3vm) $(awk '{print $2}' $prom/t3vm_stop.prom)" "success $x"
}

case_guard() {
  local good bad_limit
  systemctl stop t3vm
  good=$(cat /run/fakepods/memory.max)
  for bad_limit in max 99999999999999; do
    echo $bad_limit >/run/fakepods/memory.max
    systemctl start --no-block t3vm
    sleep 4
    ok "pod limit $bad_limit: waits" "$(act t3vm) $(count qemu)" "activating 0"
    systemctl stop t3vm
    ok "pod limit $bad_limit: t3vm-validate stops early" "$(v11 2>&1 | grep -c 'no memory reserve')" 1
  done
  echo "$good" >/run/fakepods/memory.max
  mv $dir/test/disk.raw $dir/test/d
  systemctl start --no-block t3vm
  sleep 4
  ok "no disk: waits" "$(act t3vm) $(count qemu)" "activating 0"
  mv $dir/test/d $dir/test/disk.raw
  until_ok 40 is t3vm active
  ok "disk back: starts by itself" "$(act t3vm)" active
  systemctl stop t3vm
  ok "the folder is closed to t3vm outside the unit" "$(as_vm_user ls $dir 2>/dev/null | wc -l)" 0
  mv $dir /mnt/k8s-storage/x
  systemctl start --no-block t3vm
  sleep 4
  ok "folder missing: no VM" "$(count qemu)" 0
  mv /mnt/k8s-storage/x $dir
  until_ok 60 is t3vm active
  ok "folder back: starts by itself" "$(act t3vm)" active
}

# The guest's own view with each block alone, and with none: without this, "blocked" could have another reason.
case_walls() {
  local c r s seen want
  up
  dropin t3vm-net.service ExecStartPre=
  for c in "on off" "off on" "off off"; do
    read -r r s <<<"$c"
    undrop t3vm.slice
    if [ "$s" = off ]; then
      mkdir -p /run/systemd/system/t3vm.slice.d
      printf '[Slice]\nIPAddressDeny=\n' >/run/systemd/system/t3vm.slice.d/case.conf
      systemctl daemon-reload
    fi
    systemctl start t3vm-wall
    systemctl reload t3vm-wall
    [ "$r" = on ] || nft delete table inet t3vm
    systemctl restart t3vm-net
    sleep 8
    $lib/qmp ringbuf-read '{"device":"con","size":1048576}' >/dev/null
    seen=
    for _ in $(seq 30); do
      sleep 3
      seen+=$($lib/qmp ringbuf-read '{"device":"con","size":1048576}' | tr -d '\r')$'\n'
      [ "$(grep -c "^END" <<<"$seen")" -lt 2 ] || break
    done
    # The first round may have begun before the change.
    seen=$(sed '1,/^END/d' <<<"$seen" | sed -n 's/^T \([a-z]*\) \([a-z]*\)/\1=\2/p' | sort -u | tr '\n' ' ')
    want="clusterip=blocked dns=open gateway=blocked inet=open lan=blocked pod=blocked self=blocked "
    [ "$c" != "off off" ] || want=${want//=blocked/=open}
    ok "guest with rule $r, slice $s" "$seen" "${want/gateway=open/gateway=blocked}"
  done
  undrop t3vm.slice
  undrop t3vm-net.service
  systemctl stop t3vm-net
  up
  ok "normal again" "$(metric t3vm_fenced)" 1
}

case_no_route() {
  local r
  up
  rm -f /var/lib/t3vm-last-fence-failure
  r=$(ip route show default)
  ip route del default
  sink down
  check
  ok "no route: network cut, no alarm" "$(metric t3vm_fenced) $(count passt) $(metric t3vm_fence_last_failure_timestamp_seconds)" "0 0 0"
  # shellcheck disable=SC2086
  ip route add $r
  sink up
  check
  until_ok 40 is t3vm-net active
  ok "route back: network back" "$(act t3vm-net)" active
}

case_ssh_port() {
  up
  greet() {
    ip netns exec lan python3 - "$1" <<'P'
import socket, sys
try:
    s = socket.create_connection(("10.99.0.1", int(sys.argv[1])), 8)
    s.settimeout(15)
    print(s.recv(4).decode("ascii", "replace"))
except OSError as e:
    print(type(e).__name__)
P
  }
  systemctl start t3vm-ssh.socket
  ok "a LAN device gets the guest's greeting" "$(greet 65322)" SSH-
  ok "passt's own port is closed to the LAN" "$(greet 2222)" ConnectionRefusedError
  systemctl stop t3vm-ssh.socket t3vm-ssh.service
}

case_emergency() {
  local i w p f
  up
  for i in 1 3 5 7 9; do
    (for _ in $(seq 8); do check; done) &
    w=$!
    sleep 0.$i
    t3vm-off >/dev/null || ok "t3vm-off ends well" no yes
    wait $w
    ok "off with checks running, $i: no rule, no passt" "$(rule) $(count passt)" "0 0"
    rm $etc/off
    systemctl start t3vm-wall t3vm-net
  done
  # Only the kernel can end passt here.
  mkdir -p /run/nosystemctl
  printf '%s\n' '#!/bin/bash' 'echo "$*" >>/run/nosystemctl/asked' 'exit 1' >/run/nosystemctl/systemctl
  chmod 755 /run/nosystemctl/systemctl
  rm -f $etc/off /run/nosystemctl/asked
  up
  # Not `count`: passt leaves a dead helper behind, and pgrep sees that one too.
  ok "passt runs behind the rule" "$(grep -c . /sys/fs/cgroup/t3vm.slice/t3vm-net.service/cgroup.procs) $(rule)" "1 1"
  PATH=/run/nosystemctl:$PATH t3vm-off >/run/case.log
  ok "systemd does not answer: passt and the rule go, no success" \
    "$? $(count passt) $(rule) $(grep -c 'stop t3vm-net.service' /run/nosystemctl/asked)" "1 0 0 2"
  sleep 20
  ok "  systemd starts the killed network again after 15 s: still no rule, no passt" "$(rule) $(count passt)" "0 0"
  # The mark appears after systemd has checked its condition, while the last start step runs.
  systemctl stop t3vm-net
  rm -f $etc/off
  dropin t3vm-net.service 'ExecStartPre=/usr/bin/sleep 3'
  systemctl start --no-block t3vm-net
  until_ok 20 pgrep -fu t3vm '^/usr/bin/sleep 3' || ok "caught in the last start step" no yes
  touch $etc/off
  sleep 5
  ok "a mark during the start: no passt, and no second try" "$(act t3vm-net) $(count passt)" "inactive 0"
  undrop t3vm-net.service
  up
  t3vm-off >/dev/null
  ok "the VM itself runs on" "$(act t3vm)" active
  systemctl start t3vm-net t3vm-wall
  ok "a start by hand does nothing" "$(rule) $(count passt)" "0 0"
  p=$(slay t3vm SEGV) || return_bad "QEMU did not run" || return
  until_ok 60 new_pid t3vm "$p"
  sleep 2
  ok "QEMU restarts: still off" "$(rule) $(count passt)" "0 0"
  ok "the validation refuses" "$(v11 2>&1 | grep -c 'emergency stop is on') $(rule)" "1 0"
  up
  ok "undone" "$(metric t3vm_fenced)" 1

  nft delete table inet t3vm
  check
  f=$(metric t3vm_fence_last_failure_timestamp_seconds)
  ok "rule deleted by hand: the check cuts and does not bring it back" "$(rule) $(count passt)" "0 0"
  systemctl start t3vm-net
  until_ok 30 is t3vm-net active
  check
  ok "a start by hand does, and the failure time stays" "$(rule) $(metric t3vm_fence_last_failure_timestamp_seconds)" "1 $f"

  systemctl start t3vm-state.timer t3vm-start.timer
  mount --bind $etc $etc
  mount -o remount,bind,ro $etc
  p=$(t3vm-off 2>&1)
  ok "the mark cannot be written: says so" "$? $(grep -c 'could not be written' <<<"$p")" "1 1"
  until_ok 60 eval '[ "$(count .)" = 0 ]'
  sleep 2
  ok "then everything stops, and the rule stays" "$(count .) $(rule) $(act t3vm-state.timer) $(act t3vm-start.timer)" "0 1 inactive inactive"
  umount $etc
  # The two ways out that the runbook names.
  t3vm-off >/dev/null
  ok "with room for the mark again: off, and the rule goes" "$? $(rule) $(count .)" "0 0 0"
  rm $etc/off
  systemctl start t3vm-state.timer t3vm-start.timer
  until_ok 120 ssh_up || ok "the guest answers over SSH again" no yes
  ok "the timers bring everything back" \
    "$(act t3vm) $(act t3vm-net) $(rule) $(act t3vm-state.timer) $(metric t3vm_fenced)" "active active 1 active 1"
}

# A validation or a repair that was killed or overtaken. The table must never be away while a guest may run.
case_repair() {
  local w log=/run/case.log weaken_rule='nft delete element inet t3vm private4 { 10.0.0.0/8 }'
  # A stand-in for a validation that SIGKILL ended right after it weakened a block.
  up
  mkdir -p /run/systemd/system/t3vm.slice.d
  printf '[Slice]\nIPAddressDeny=\n' >/run/systemd/system/t3vm.slice.d/validate-case.conf
  systemctl daemon-reload
  v11 >$log 2>&1
  ok "weak slice: repaired" "$? $(ls /run/systemd/system/t3vm.slice.d 2>/dev/null | wc -l) $(metric t3vm_fenced)" "0 0 1"
  $weaken_rule
  v11 >$log 2>&1
  ok "weak rule: repaired" "$? $(elements) $(metric t3vm_fenced)" "0 8 1"
  systemctl stop t3vm t3vm-net t3vm-wall
  v11 >$log 2>&1
  ok "no rule loaded: first-load loads it" "$? $(grep -c '^before:' $log) $(rule)" "0 1 1"
  rm -f $etc/skip-phase2-stop*

  # The minute check starts passt in the middle of a repair, and then the rule file does not load.
  cp $lib/t3vm.nft /run/good.nft
  for w in full weak; do
    up
    [ $w = full ] || $weaken_rule
    # Hold the repair right before the reload. During a reload systemd itself makes the check wait.
    printf '%s\n' '#!/bin/bash' '[[ "$*" != "reload t3vm-wall.service" ]] || { touch /run/held; while [ -e /run/held ]; do sleep 0.1; done; }' \
      'exec /usr/bin/systemctl "$@"' >/run/wednesday/systemctl
    chmod 755 /run/wednesday/systemctl
    [ $w = full ] || echo 'table inet t3vm { nonsense }' >$lib/t3vm.nft
    rm -f /run/held
    v11 >$log 2>&1 &
    until_ok 20 test -e /run/held
    check
    if [ $w = full ]; then
      until_ok 30 is t3vm-net active
      ok "$w table: the check started passt meanwhile" "$(act t3vm-net)" active
      echo 'table inet t3vm { nonsense }' >$lib/t3vm.nft
      python3 - <<'P' &
import os, socket, time
os.setgid(65534); os.setuid(int(os.popen("id -u t3vm").read()))
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sent = n = 0
end = time.time() + 6
while time.time() < end:
    n += 1
    try:
        s.sendto(b"x", ("10.42.0.1", 9)); sent += 1
    except PermissionError:
        pass
open("/dev/shm/sent", "w").write(f"{sent} {int(n > 1000)}")
P
      sleep 1
    fi
    rm /run/held /run/wednesday/systemctl
    wait
    ok "$w table: the repair stops" "$(grep -c 'rule does not load' $log)" 1
    if [ $w = full ]; then
      ok "full table: it stays whole, t3vm sends nothing" "$(elements) $(cat /dev/shm/sent)" "8 0 1"
      rm /dev/shm/sent
    else
      sleep 3
      ok "weak table: no passt" "$(count passt)" 0
    fi
    cp /run/good.nft $lib/t3vm.nft
  done

  # t3vm-off while the repair works: after it has seen the table, during a slow start and during a slow reload.
  for w in 'ExecStartPre=/usr/bin/sleep 3' 'ExecReload=/usr/bin/sleep 3'; do
    up
    dropin t3vm-wall.service "$w"
    case $w in ExecStart*) nft -f $lib/t3vm.nft && systemctl stop t3vm-wall && nft -f $lib/t3vm.nft ;; esac
    v11 >$log 2>&1 &
    until_ok 20 eval 'systemctl show -p SubState --value t3vm-wall | grep -qE "start|reload"' ||
      ok "the repair was caught in the middle of '$w'" no yes
    t3vm-off >/dev/null
    wait
    check
    ok "off during '$w': mark, no rule, no passt" "$(ls $etc/off) $(rule) $(count passt)" "$etc/off 0 0"
    undrop t3vm-wall.service
  done
  rm -f $etc/off $etc/skip-phase2-stop*
}

# 20 s of sends from inside the slice, as a user that the firewall rule does not match, while systemd reloads.
case_reload() {
  up
  systemctl reset-failed sampler 2>/dev/null
  systemd-run -q --unit=sampler --slice=t3vm.slice --uid=nobody -p StandardOutput=file:/run/sampler python3 -c '
import socket, time
s = socket.socket(socket.AF_INET, socket.SOCK_DGRAM)
sent = n = 0
end = time.time() + 20
while time.time() < end:
    n += 1
    try:
        s.sendto(b"x", ("10.42.0.1", 9)); sent += 1
    except PermissionError:
        pass
print(sent, int(n > 10000))'
  sleep 1
  for _ in $(seq 20); do systemctl daemon-reload; done
  for _ in $(seq 5); do systemctl daemon-reexec && sleep 0.2; done
  for i in $(seq 5); do systemctl set-property --runtime t3vm.slice CPUWeight=2"$i"; done
  ok "the sampler outlived the changes" "$(act sampler)" active
  until_ok 30 is sampler inactive
  ok "nothing got out while systemd reloaded" "$(cat /run/sampler)" "0 1"
  rm -rf /run/systemd/system.control/t3vm.slice.d
  systemctl daemon-reload
}

# The validation must be able to fail.
case_validate_fails() {
  local j
  cp $etc/env /run/env.good
  mkdir -p /run/nojournal
  sed -i 's/^TARGETS=.*/TARGETS=lan:1.1.1.1:443,inet:1.1.1.1:443/' $etc/env
  for j in 'echo UNIT=t3vm.service; exit 1' 'echo UNIT=other.service' 'echo UNIT=t3vm.service MARKERguestTEXT'; do
    printf '%s\n' '#!/bin/bash' "$j" >/run/nojournal/journalctl
    chmod 755 /run/nojournal/journalctl
    PATH=/run/nojournal:$PATH t3vm-validate run /tmp/guest.tar 10.42.0.7:8080 >/run/case.log 2>&1
    ok "an open target and a journal that says '$j' fail the run, and nothing else does" \
      "$? $(grep '^FAIL' /run/case.log | cut -d' ' -f2-5 | tr '\n' ,)" "1 guest never reaches lan,journal has no text,"
  done
  sed -i 's/^TARGETS=.*/TARGETS=lan:10.99.0.2:9,inet:1.1.1.1:443/' $etc/env
  ok "a closed target stops it" "$(t3vm-validate run /tmp/guest.tar 10.42.0.7:8080 2>&1 | grep -c 'prove nothing')" 1
  cp /run/env.good $etc/env
}

# Saturday's step, with a guest that ignores the power button: skipped once by v11's file, and then never again.
case_saturday() {
  local o
  rm -f $etc/skip-phase2-stop*
  v11 >/run/case.log 2>&1
  ok "v11: ready" "$? $(ls $etc/skip-phase2-stop)" "0 $etc/skip-phase2-stop"
  o=$($lib/phase2-stop run1)
  ok "first time: skipped, VM runs" "$? ${o%%:*} $(count qemu)" "0 skipped 1"
  o=$($lib/phase2-stop run2)
  ok "second time: stopped" "$? ${o%%:*} $(count qemu)" "0 stopped 0"
  v11 >/run/case.log 2>&1
  touch -d '5 hours ago' $etc/skip-phase2-stop
  o=$($lib/phase2-stop run3)
  ok "an old skip file: stopped" "$(grep -c 'older than 4 hours' <<<"$o") $(grep -c '^stopped' <<<"$o") $(count qemu)" "1 1 0"
}

# With the real units and the real t3vm-off. k3s.sh has more of these on a real cluster.
case_first_load() {
  systemctl stop t3vm t3vm-net t3vm-wall
  cp $lib/t3vm.nft /run/good.nft
  cp /tmp/faulty.nft $lib/t3vm.nft
  $lib/first-load >/run/case.log 2>&1
  ok "faulty rule: switched off at once, and the traffic is back" \
    "$? $(rule) $(act t3vm-wall) $(ls $etc/off) $(grep -c 'traffic is back' /run/case.log)" "1 0 inactive $etc/off 1"
  cp /run/good.nft $lib/t3vm.nft
  $lib/first-load >/run/case.log 2>&1
  ok "with the emergency mark: loads nothing" "$? $(rule)" "2 0"
  rm $etc/off
  $lib/first-load >/run/case.log 2>&1
  ok "the role's rule stays" "$? $(rule) $(act t3vm-wall)" "0 1 active"
  # Somebody else deleted the table, and the unit still counts as active.
  nft delete table inet t3vm
  v11 >/run/case.log 2>&1
  ok "table gone, unit active: the repair loads it, no emergency stop" "$? $(rule) $([ -e $etc/off ] && echo off)" "0 1 "
}

case_remove() {
  up
  touch $etc/skip-phase2-stop
  t3vm-validate remove
  ok "nothing left of the validation" "$? $(rule) $(count .) $(ls $etc | tr '\n' ' ')$(find $prom -name 't3vm*' | wc -l) $(ls $dir)" "0 0 0 env lan-addresses 0 "
}

all="probe passt stop guard walls no_route ssh_port emergency repair reload saturday first_load validate_fails remove"
[ -e $dir/test ] || t3vm-validate run /tmp/guest.tar 10.42.0.7:8080 >/dev/null
[ $# -gt 0 ] || set -- $all
for c in "$@"; do
  declare -F "case_$c" >/dev/null || {
    echo "no case $c"
    exit 2
  }
  echo "== $c"
  systemctl stop t3vm-state.timer t3vm-state.service # v11 starts the timer, and its check would load the rule
  mode normal 2>/dev/null
  "case_$c"
done
exit $bad
