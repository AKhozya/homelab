#!/usr/bin/env bash
# Offline tests for the t3_worker_vm role: the address lists, the scripts' refusals and order, and what the role starts.
# Each script runs as it is, except that its absolute paths point into a temporary folder and systemctl, nft and a few
# other commands are stand-ins. What the real commands do is tested in tests/lab.
# Needs ansible-playbook, python3, yq and bash 4.4 or later. Run: bash tests/test-offline.sh
set -uo pipefail

role="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
bash_bin=$(command -v bash)
pass=0 fail=0
chk() { # NAME WANT GOT
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); else
    echo "FAIL: $1 (want '$2', got '$3')"
    fail=$((fail + 1))
  fi
}
has() { # NAME TEXT FILE
  if grep -qF -- "$2" "$3"; then pass=$((pass + 1)); else
    echo "FAIL: $1: no '$2' in: $(cat "$3")"
    fail=$((fail + 1))
  fi
}

# ---- address lists: the slice, the firewall rule, the probe and the validation agree with the design ----
ranges="0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 224.0.0.0/4 240.0.0.0/4"
nft_file=$role/files/lib/t3vm.nft
chk "slice list" "$ranges ::/0" "$(sed -n 's/^IPAddressDeny=//p' "$role/templates/t3vm.slice.j2")"
chk "only loopback is allowed" localhost "$(sed -n 's/^IPAddressAllow=//p' "$role/templates/t3vm.slice.j2")"
chk "firewall list" "$ranges" "$(sed -n 's/.*elements = { \(.*\) } }/\1/p' "$nft_file" | tr -d ,)"
chk "the firewall rules, in this order" 'meta skuid "t3vm" oifname "lo" ip daddr 127.0.0.0/8 accept
meta skuid "t3vm" ip daddr @private4 drop
meta skuid "t3vm" meta nfproto ipv6 drop' "$(sed -n '/type filter/,/^  }/p' "$nft_file" | sed '1d;$d;s/^ *//')"
chk "each probed range, and only those, is broken by the validation" "ok" "$(python3 - "$role" "$ranges" <<'P'
import ipaddress, re, sys
role, ranges = sys.argv[1], [ipaddress.ip_network(r) for r in sys.argv[2].split()]
probe = open(role + "/files/lib/probe.py").read()
targets = [ipaddress.ip_address(a) for a in re.findall(r'"([0-9.]+)"', re.search(r"TARGETS = \[(.*)\]", probe).group(1))]
targets.append(ipaddress.ip_address("192.168.1.1"))  # /etc/t3vm/lan-addresses
probed = {r for r in ranges for a in targets if a in r}
broken = {ipaddress.ip_network(r) for r in re.search(r"for range in all ([0-9./ ]+);", open(role + "/files/sbin/t3vm-validate.sh").read()).group(1).split()}
unprobed = {str(r) for r in set(ranges) - probed}
print("ok" if probed == broken and unprobed == {"0.0.0.0/8", "240.0.0.0/4"} and all(any(a in r for r in ranges) for a in targets) else f"{probed} {broken} {unprobed}")
P
)"

chk "a unit that keeps failing waits between two tries: network 15 s, VM 30 s" "15 30" \
  "$(cat "$role/files/units/t3vm-net.service" "$role/templates/t3vm.service.j2" | sed -n 's/^RestartSec=//p' | tr '\n' ' ' | sed 's/ $//')"

# ---- stand-ins ----
bin=$T/bin
mkdir -p "$bin"
stub() { # NAME, body on stdin
  { echo "#!$bash_bin" && cat; } >"$bin/$1"
  chmod 755 "$bin/$1"
}
# DIE_AT=N kills the calling script with SIGKILL at the Nth command that changes something.
step='n=$(($(cat "$R/step" 2>/dev/null || echo 0) + 1)); echo $n >"$R/step"; if [ "$n" = "${DIE_AT:-0}" ]; then kill -9 $PPID; exit 1; fi'
stub systemctl <<X
echo "systemctl \$*" >>"\$R/log"
set -- \$(printf '%s\n' "\$@" | grep -v '^--')
verb=\$1
case \$verb in
is-active) cat "\$R/active/\$2" 2>/dev/null || { echo inactive; exit 3; }; exit 0 ;;
show) case \$3 in
  ActiveState) [ ! -e "\$R/systemd-broken" ] || exit 1; cat "\$R/active/\$4" 2>/dev/null || echo inactive ;;
  ExecMainStatus) cat "\$R/fence-rc" 2>/dev/null || echo 0 ;;
  NRestarts) echo 2 ;;
  *) echo "\${MAINPID_NOW:-0}" ;;
  esac; exit 0 ;;
esac
[ ! -e "\$R/systemd-broken" ] || exit 1
[ "\$verb" != stop ] || [ ! -e "\$R/cancels-one-stop" ] || { /bin/rm "\$R/cancels-one-stop"; exit 1; }
$step
shift
wall=\$(cat "\$R/active/t3vm-wall.service" 2>/dev/null)
for u in "\$@"; do case \$u in *.*) ;; *) u=\$u.service ;; esac
  case \$verb in
  stop | disable) [ -e "\$R/stuck-\$u" ] || /bin/rm -f "\$R/active/\$u"
    [ -e "\$R/stuck-\$u" ] || /bin/rm -rf "\$R/sys/fs/cgroup/t3vm.slice/\$u"
    case \$u in
    t3vm.service) [ -e "\$R/stuck-\$u" ] || : >"\$R/procs" ;;
    t3vm-net.service) [ ! -e "\$R/passt" ] || [ -e "\$R/stuck-\$u" ] || {
      p=\$(cat "\$R/passt")
      kill "\$p"
      for _ in \$(seq 50); do kill -0 "\$p" 2>/dev/null || break; /bin/sleep 0.02; done
    }
      [ ! -e "\$R/loads-rule-late" ] || touch "\$R/table" ;;
    t3vm-wall.service)
      [ -z "\$(pgrep '^passt')" ] || echo "the rule goes while passt runs" >>"\$R/log"
      [ -e "\$R/nft-broken" ] || [ -e "\$R/nft-stuck" ] || [ -z "\$wall" ] || /bin/rm -f "\$R/table" ;;
    esac ;;
  start) [ ! -e "\$R/refused-\$u" ] || exit 1
    case \$u in t3vm-fence.service) [ "\$(cat "\$R/fence-rc" 2>/dev/null || echo 0)" = 0 ] || exit 1 ;; t3vm-state.service) [ -z "\${SSH_UP:-}" ] || echo "t3vm_ssh_up \$SSH_UP" >"\$R/var/lib/node_exporter/textfile/t3vm.prom" ;; *) echo active >"\$R/active/\$u" ;; esac
    [ "\$u" != t3vm.service ] || [ ! -e "\$R/etc/t3vm/extra" ] || [ -e "\$R/installs-slowly" ] || /bin/rm -f "\$R/active/\$u" ;; # an install medium: it ends by itself
  reload) [ -e "\$R/active/\$u" ] || exit 1 ;;
  esac
done
exit 0
X
stub nft <<X
echo "nft \$*" >>"\$R/log"
[ ! -e "\$R/nft-broken" ] || exit 1
case "\$1 \$2" in
"list tables") [ ! -e "\$R/table" ] || echo "table inet t3vm" ;;
"list table") [ -e "\$R/table" ] ;;
"delete table") $step
  [ -z "\$(pgrep '^passt')" ] || echo "the rule goes while passt runs" >>"\$R/log"
  [ -e "\$R/table" ] || exit 1
  [ -e "\$R/nft-stuck" ] || /bin/rm "\$R/table" ;;
*) exit 9 ;;
esac
X
# Lines of "PID NAME". A real process that has ended is gone. PID 99999999 stands for one that only systemctl can end.
stub pgrep <<'X'
[ ! -e "$R/pgrep-broken" ] || exit 3
rc=1
while read -r pid name; do
  [[ "${@: -1}" != ^* ]] || [[ "$name" =~ ${@: -1} ]] || continue
  [ "$pid" = 99999999 ] || kill -0 "$pid" 2>/dev/null || continue
  case $1 in -l*) echo "$pid $name" ;; *) echo "$pid" ;; esac
  rc=0
done < <(cat "$R/procs" "$R/stray" 2>/dev/null)
exit "$rc"
X
stub getent <<'X'
exit "$(cat "$R/getent-rc" 2>/dev/null || echo 0)"
X
stub rmdir <<X
$step
exec /bin/rmdir "\$@"
X
stub rm <<X
$step
/bin/rm "\$@" && [ ! -e "\$R/rm-broken" ]
X
stub id <<'X'
echo 0
X
stub date <<'X'
if [ "$*" = "-u +%u%H%M" ]; then echo "$NOW"; else exec /bin/date "$@"; fi
X
stub sleep <<'X'
echo "sleep $*" >>"$R/log"
[ "$1" != 0.1 ] || exec /bin/sleep 0.1
[ "$1" != 3 ] || /bin/rm -f "$R/active/t3vm.service" # by now the slow install is done
X
# Two nodes of k3s.sh. IMPORT is the exit code of an image import.
stub docker <<'X'
echo "docker $*" >>"$R/log"
case "$*" in
*"images import"*) cat >/dev/null; exit "${IMPORT:-0}" ;;
*"get nodes --no-headers"*) printf '%s\n' "cp Ready" "w1 ${W1:-Ready}" ;;
*"create -f"*) cat >/dev/null ;;
esac
X
stub timeout <<'X'
while [[ "$1" == -* ]]; do shift; done
shift
exec "$@"
X
stub du <<'X'
echo "${USED:-0} $3"
X
stub install <<'X'
to=${@: -1}
[ ! -d "$to" ] || to=$to/OVMF_VARS.4m.fd
echo new >"$to"
X
stub chown <<<'exit 0'
# GNU sed's -i FILE, also on a Mac.
stub sed <<'X'
if [ "$1" != -i ]; then exec /usr/bin/sed "$@"; fi
t=$(/usr/bin/sed "$2" "$3") && printf '%s\n' "$t" >"$3"
X
stub sync <<<'exit 0' # takes minutes on a busy Mac
export PATH=$bin:$PATH

# world: a node with the role's files in place, nothing running, no rule.
export R=$T/w
world() {
  /bin/rm -rf "$R"
  if [ -d "$T/fresh" ]; then
    cp -R "$T/fresh" "$R"
    return
  fi
  mkdir -p "$R"/{active,run/systemd/system,run/t3vm,data/t3vm,etc/t3vm,etc/tmpfiles.d,etc/systemd/system/timers.target.wants} \
    "$R"/usr/local/{sbin,lib/t3vm} "$R"/var/lib/node_exporter/textfile "$R"/proc/sys/kernel/random
  echo a-b-c >"$R/proc/sys/kernel/random/boot_id"
  : >"$R/procs"
  : >"$R/log"
  printf '%s\n' "DIR=$R/data/t3vm" DISK_SIZE=1M TARGETS=x:10.0.0.1:1 DISK=none "KUBEPODS=$R" NEED_BYTES=1 >"$R/etc/t3vm/env"
  local f
  for f in common first-load wait-ready phase2-stop; do put "lib/$f.sh" "usr/local/lib/t3vm/$f"; done
  for f in t3vm-install t3vm-validate t3vm-off; do put "sbin/$f.sh" "usr/local/sbin/$f"; done
  put t3vm-remove.sh remove
  # These two need a real node.
  printf '#!%s\nexit "${RESERVE:-0}"\n' "$bash_bin" >"$R/usr/local/lib/t3vm/wait-ready"
  printf '#!%s\necho first-load >>"$R/log"; echo active >"$R/active/t3vm-wall.service"; touch "$R/table"\n' "$bash_bin" >"$R/usr/local/lib/t3vm/first-load"
  cp -R "$R" "$T/fresh"
}
put() { # SRC DEST: the script with its absolute paths moved into the world
  sed -E "1s|.*|#!$bash_bin|; 2,\$s#(^|[ \"'=(<>])(/(etc|run|var|usr/local|usr/share|proc|sys|mnt)/)#\1$R\2#g" "$role/files/$1" >"$R/$2"
  chmod 755 "$R/$2"
}
installed() { # the units and metrics of a node with a running VM
  local u
  for u in t3vm.service t3vm-net.service t3vm-wall.service t3vm-ssh.socket t3vm-state.timer t3vm-start.timer; do
    echo unit >"$R/etc/systemd/system/$u"
    echo active >"$R/active/$u"
  done
  ln -s ../t3vm-start.timer "$R/etc/systemd/system/timers.target.wants/t3vm-start.timer"
  touch "$R/table" "$R/etc/t3vm/installed" "$R/etc/tmpfiles.d/t3vm.conf" "$R/data/t3vm/disk.raw" "$R/etc/t3vm/skip-phase2-stop"
  echo "99999999 passt.avx2" >"$R/procs"
  for u in t3vm t3vm_expected t3vm_stop other; do echo 1 >"$R/var/lib/node_exporter/textfile/$u.prom"; done
}
run() { # SCRIPT ARGS...: output in $R/out, exit code in $rc
  "$R/$1" "${@:2}" >"$R/out" 2>&1
  rc=$?
}
calls() { grep -cE "$1" "$R/log"; }
changed_something() { calls 'systemctl (start|stop|reload|enable|disable|restart)|nft delete|first-load'; }

# ---- refusals: nothing is touched ----
v=usr/local/sbin/t3vm-validate i=usr/local/sbin/t3vm-install
export SSH_LIMIT=1 INSTALL_LIMIT=1 # so that a script that does not refuse ends soon
for mark in off removing installed; do
  world
  touch "$R/etc/t3vm/$mark" "$R/data/t3vm/disk.raw" "$R/iso"
  for c in "$v run $R/iso 10.1.1.1:80" "$i $R/iso" "$i --keep-disk"; do
    # shellcheck disable=SC2086
    run $c
    chk "$mark: '${c##*/}' refuses and touches nothing" "1 0" "$rc $(changed_something)"
  done
done
world
touch "$R/data/t3vm/disk.raw" "$R/iso"
run $v run "$R/iso" 10.1.1.1:80
chk "validate refuses beside a real disk" "1 0" "$rc $(changed_something)"
run $v remove
chk "validate remove refuses beside a real disk" "1 0 yes" "$rc $(changed_something) $([ -e "$R/data/t3vm/disk.raw" ] && echo yes)"
run $i "$R/iso"
has "install names the choices" "--keep-disk" "$R/out"
chk "install keeps the disk and the ISO" "1 0 yes" "$rc $(changed_something) $([ -e "$R/iso" ] && [ -e "$R/data/t3vm/disk.raw" ] && echo yes)"
mkdir "$R/data/t3vm/test"
run $i --keep-disk
has "install refuses beside the test guest" "test guest is still here" "$R/out"
chk "  and touches nothing" "1 0" "$rc $(changed_something)"
world
run $i --keep-disk
chk "keep-disk without a disk" "1 0" "$rc $(changed_something)"
run $i "$R/none"
chk "no ISO" "1 0" "$rc $(changed_something)"
touch "$R/iso"
RESERVE=1 run $i "$R/iso"
has "install stops if the kubelet keeps no memory free" "no memory reserve" "$R/out"
chk "  and touches nothing" "1 0 yes" "$rc $(changed_something) $([ -e "$R/iso" ] && echo yes)"

# ---- v11: never around the unattended run ----
v11() { # NOW [WORD]: refused-window, refused-word or ready
  world
  mkdir "$R/data/t3vm/test"
  echo "-append gmode=normal" >"$R/etc/t3vm/extra"
  # shellcheck disable=SC2086
  NOW=$1 SSH_UP=1 run $v v11 ${2:-}
  if grep -q 'between Friday' "$R/out"; then echo "window $rc $(changed_something)"; elif grep -q 'phase2-pending' "$R/out"; then
    echo "word $rc $(changed_something)"
  else echo "ready $rc $(ls "$R/etc/t3vm/skip-phase2-stop") $(cat "$R/etc/t3vm/extra")"; fi
}
for now in 52000 52359 60000 60430 61159; do chk "v11 at $now" "window 1 0" "$(v11 $now no-run-pending)"; done
for now in 51959 61200 70000 11200; do
  chk "v11 at $now" "ready 0 $T/w/etc/t3vm/skip-phase2-stop -append gmode=ignore" "$(v11 $now no-run-pending)"
done
chk "v11 without the word" "word 1 0" "$(v11 11200)"
chk "v11 with another word" "word 1 0" "$(v11 11200 yes)"

# ---- install ----
world
echo iso >"$R/iso"
USED=1000 SSH_LIMIT=1 run $i "$R/iso"
chk "restarts too early: 3 starts, then an error" "1 3" "$rc $(calls 'start t3vm.service')"
chk "  disk and ISO stay, no mark, no extra, VM stopped" "disk.raw install.iso vars.fd  no" \
  "$(cd "$R/data/t3vm" && printf '%s ' *) $([ -e "$R/etc/t3vm/installed" ] || [ -e "$R/etc/t3vm/extra" ] || [ -e "$R/active/t3vm.service" ] || echo no)"
world
echo iso >"$R/iso"
USED=3000000000 SSH_UP=1 run $i "$R/iso"
chk "installed: two starts, mark, no ISO, SSH port open" "0 2 yes disk.raw vars.fd  active" \
  "$rc $(calls 'start t3vm.service') $([ -e "$R/etc/t3vm/installed" ] && [ ! -e "$R/iso" ] && echo yes) $(cd "$R/data/t3vm" && printf '%s ' *) $(cat "$R/active/t3vm-ssh.socket")"
chk "  first-load ran before the first start" "yes" \
  "$([ "$(grep -n first-load "$R/log" | cut -d: -f1)" -lt "$(grep -n 'start t3vm.service' "$R/log" | head -1 | cut -d: -f1)" ] && echo yes)"
world
echo iso >"$R/iso"
USED=3000000000 SSH_UP=0 SSH_LIMIT=1 run $i "$R/iso"
chk "no SSH answer: error, ISO stays, no mark, VM stopped" "1 yes" \
  "$rc $([ -e "$R/data/t3vm/install.iso" ] && [ ! -e "$R/etc/t3vm/installed" ] && [ ! -e "$R/active/t3vm.service" ] && echo yes)"
world
echo old >"$R/data/t3vm/disk.raw"
echo old >"$R/data/t3vm/vars.fd"
touch "$R/etc/t3vm/skip-phase2-stop" "$R/etc/t3vm/extra"
SSH_UP=1 run $i --keep-disk
chk "keep-disk: one start, disk and firmware unchanged, mark, no skip file" "0 1 old old installed" \
  "$rc $(calls 'start t3vm.service') $(cat "$R/data/t3vm/disk.raw" "$R/data/t3vm/vars.fd" | tr '\n' ' ')$(cd "$R/etc/t3vm" && printf '%s ' i* s* e* 2>/dev/null | sed 's/ s\*//; s/ env//; s/ $//')"

world
echo old | tee "$R/data/t3vm/disk.raw" >"$R/data/t3vm/vars.fd"
touch "$R/refused-t3vm.service"
SSH_UP=1 run $i --keep-disk
chk "systemd refuses to start the VM: error, no mark" "1 no" "$rc $([ -e "$R/etc/t3vm/installed" ] || echo no)"
world
echo old | tee "$R/data/t3vm/disk.raw" >"$R/data/t3vm/vars.fd"
touch "$R/refused-t3vm-state.service"
echo "t3vm_ssh_up 1" >"$R/var/lib/node_exporter/textfile/t3vm.prom"
SSH_LIMIT=1 run $i --keep-disk
chk "the state check fails and an old file says that SSH is up: error, no mark" "1 no" "$rc $([ -e "$R/etc/t3vm/installed" ] || echo no)"
world
echo iso >"$R/iso"
touch "$R/installs-slowly"
/usr/bin/sed -i.bak 's/SECONDS + 300/SECONDS + 0/' "$R/$i"
INSTALL_LIMIT=60 USED=3000000000 SSH_UP=1 run $i "$R/iso"
chk "a long install: says how full the disk is, and ends well" "0 1" "$rc $(grep -c ' 2861 MiB on the disk' "$R/out")"
world
echo old | tee "$R/data/t3vm/disk.raw" >"$R/data/t3vm/vars.fd"
echo active >"$R/active/t3vm-wall.service"
SSH_UP=1 run $i --keep-disk
chk "the table is gone and its unit still counts as active: stopped before first-load" "0 systemctl stop t3vm-wall.service first-load " \
  "$rc $(grep -E 'first-load|t3vm-wall' "$R/log" | tr '\n' ' ')"
load_rule() { : >"$R/log" && bash -c ". $R/usr/local/lib/t3vm/common; load_rule" && echo "loaded $(calls reload)" || echo "not loaded $(calls reload)"; }
world && installed
chk "the rule is loaded again, but not with the emergency mark" "loaded 1, not loaded 0" "$(load_rule), $(touch "$R/etc/t3vm/off" && load_rule)"

# ---- validate remove ----
validated() { # a node with the validation's test guest
  world && installed
  /bin/rm "$R/etc/t3vm/installed" "$R/data/t3vm/disk.raw"
  mkdir "$R/data/t3vm/test"
}
guest_left() { echo "$([ -e "$R/table" ] && echo rule) $(ls "$R/data/t3vm")"; }
validated
run $v remove
chk "validate remove: the guest's folder and the rule go" "0  " "$rc $(guest_left)"
validated && echo "99999999 stray" >"$R/stray"
run $v remove
chk "validate remove: a process is left: rule and folder stay" "1 rule test" "$rc $(guest_left)"
validated && touch "$R/pgrep-broken"
run $v remove
chk "validate remove: pgrep does not answer: rule and folder stay" "1 rule test" "$rc $(guest_left)"

for why in "systemd does not stop the VM" "a process of the VM does not stop"; do
  world
  echo iso >"$R/iso"
  mkdir -p "$R/sys/fs/cgroup/t3vm.slice/t3vm.service"
  echo "populated 1" >"$R/sys/fs/cgroup/t3vm.slice/t3vm.service/cgroup.events"
  case $why in systemd*) touch "$R/systemd-broken" ;; *) touch "$R/stuck-t3vm.service" ;; esac
  USED=3000000000 SSH_UP=1 run $i "$R/iso"
  chk "$why: the installer writes nothing to the VM's folder" "1  iso" "$rc $(ls "$R/data/t3vm") $(cat "$R/iso")"
  has "  and it says so" "$why" "$R/out"
done
# What a broken-out QEMU could leave in its own folder, for root to follow.
for f in disk.raw install.iso vars.fd; do
  for to in "$T/victim" "$T/victim.d"; do
    world
    mkdir -p "$T/victim.d" && /bin/rm -f "$T/victim"
    echo iso >"$R/iso"
    [ "$f" != vars.fd ] || [ "$to" != "$T/victim" ] || echo mine >"$T/victim"
    ln -s "$to" "$R/data/t3vm/$f"
    USED=3000000000 SSH_UP=1 run $i "$R/iso"
    chk "$f is a link to ${to##*/}: refuses, and does not follow it" "1  yes" \
      "$rc $(ls "$T/victim.d")$(grep -v mine "$T/victim" 2>/dev/null) $([ -e "$R/iso" ] && echo yes)"
  done
done

for f in install.iso vars.fd; do
  world
  echo iso >"$R/iso"
  mkdir "$R/data/t3vm/$f"
  USED=3000000000 SSH_UP=1 run $i "$R/iso"
  chk "$f is a folder: refuses, and puts nothing into it" "1  iso" "$rc $(ls "$R/data/t3vm/$f") $(cat "$R/iso")"
done

# ---- the state check ----
# One port greets like SSH, one like something else, and one is closed.
python3 - "$T/ports" <<'P' &
import select, socket, sys
good, other, closed = (socket.create_server(("127.0.0.1", 0)) for _ in range(3))
port = closed.getsockname()[1]
closed.close()
open(sys.argv[1], "w").write(f"{good.getsockname()[1]} {other.getsockname()[1]} {port}\n")
while True:
    for s in select.select([good, other], [], [])[0]:
        s.accept()[0].sendall(b"SSH-2.0-test\r\n" if s is good else b"220 hello\r\n")
P
server=$!
trap 'kill $server; rm -rf "$T"' EXIT
for _ in $(seq 100); do
  [ ! -s "$T/ports" ] || break
  /bin/sleep 0.1
done
read -r open_port other_port closed_port <"$T/ports"
prom=var/lib/node_exporter/textfile
state() { # PUBLISHED-PORT PASSTS-PORT: the metrics in one line, the time of the last failure as its age
  /usr/bin/sed -E "s#\"/(etc|var)/#\"$R/\1/#g; s/65322/$1/; s/2222/$2/" "$role/files/lib/state.py" >"$R/state.py"
  python3 "$R/state.py" >"$R/out" 2>&1 || echo "FAILED $(cat "$R/out")"
  awk -v now="$(/bin/date +%s)" '/last_failure/ && $2 {$2 = (now - $2 < 60) ? "now" : "old"} {printf "%s=%s ", substr($1, 6), $2}' "$R/$prom/t3vm.prom"
}
world && installed
chk "state: a healthy VM, asked through its published port" \
  "running=1 ssh_up=1 fenced=1 restarts=2 fence_last_failure_timestamp_seconds=0 " "$(state "$open_port" "$closed_port")"
chk "  touches nothing but the block check" "systemctl start t3vm-fence.service" "$(grep -E '^systemctl (start|stop)' "$R/log")"
chk "state: the published port is dead, passt's own answers: SSH is down" "ssh_up=0" "$(state "$closed_port" "$open_port" | cut -d' ' -f2)"
chk "state: something else answers on the published port: SSH is down" "ssh_up=0" "$(state "$other_port" "$open_port" | cut -d' ' -f2)"
/bin/rm "$R/etc/t3vm/installed"
chk "state: before the install passt's own port counts" "ssh_up=1" "$(state "$closed_port" "$open_port" | cut -d' ' -f2)"
/bin/rm "$R/active/t3vm.service" && echo 1 >"$R/fence-rc" && : >"$R/log"
chk "state: a block is missing before QEMU runs: recorded" \
  "running=0 fenced=0 fence_last_failure_timestamp_seconds=now" "$(state "$open_port" "$open_port" | cut -d' ' -f1,3,5)"
chk "  and the network is cut" 1 "$(calls 'stop t3vm-net.service')"
echo 0 >"$R/fence-rc" && echo active >"$R/active/t3vm.service" && : >"$R/log"
chk "state: the block is back: the time of the failure stays" \
  "running=1 fenced=1 fence_last_failure_timestamp_seconds=now" "$(state "$open_port" "$open_port" | cut -d' ' -f1,3,5)"
chk "  and the network starts" 1 "$(calls 'start --no-block t3vm-net.service')"
world && installed && echo 3 >"$R/fence-rc"
chk "state: no route: the network is cut, no failure is recorded" "fenced=0 fence_last_failure_timestamp_seconds=0 1" \
  "$(state "$open_port" "$open_port" | cut -d' ' -f3,5) $(calls 'stop t3vm-net.service')"

world && installed && echo 1 >"$R/fence-rc" && echo 1000 >"$R/var/lib/t3vm-last-fence-failure"
chk "state: a second failure, long after the first: its time counts" "fence_last_failure_timestamp_seconds=now" \
  "$(state "$open_port" "$open_port" | cut -d' ' -f5)"
world && installed && echo 1 >"$R/fence-rc"
chk "state: killed while it cuts the network" "FAILED" "$(DIE_AT=2 state "$open_port" "$open_port" | head -1 | cut -c1-6)"
echo 0 >"$R/fence-rc"
chk "  the next check still knows of the failure" "fenced=1 fence_last_failure_timestamp_seconds=now" \
  "$(state "$open_port" "$open_port" | cut -d' ' -f3,5)"
world && installed && echo 1 >"$R/fence-rc" && mkdir "$R/var/lib/t3vm-last-fence-failure.tmp"
chk "state: the time of the failure cannot be written: the network is cut, and the check fails" "FAILED 1" \
  "$(state "$open_port" "$open_port" | cut -c1-6 | head -1) $(calls 'stop t3vm-net.service')"

world && installed && echo 1 >"$R/fence-rc" && echo activating >"$R/active/t3vm-net.service"
state "$open_port" "$open_port" >/dev/null
chk "state: a block is missing while the network starts: cut" 1 "$(calls 'stop t3vm-net.service')"

# ---- the validation never works in the folder of a guest that runs ----
for why in "a process of the VM does not stop" "systemd does not stop the VM"; do
  world
  mkdir -p "$R/data/t3vm/test" "$R/sys/fs/cgroup/t3vm.slice/t3vm.service"
  echo "populated 1" >"$R/sys/fs/cgroup/t3vm.slice/t3vm.service/cgroup.events"
  touch "$R/guest.tar" "$R/data/t3vm/test/mine" "$R/stuck-t3vm.service"
  /usr/bin/sed -i.bak "s/^TARGETS=.*/TARGETS=x:127.0.0.1:$open_port/" "$R/etc/t3vm/env"
  # Broken only from the VM's stop on.
  case $why in systemd*) printf '#!%s\ntouch "$R/systemd-broken"\n' "$bash_bin" >"$R/usr/local/lib/t3vm/first-load" ;; esac
  run usr/local/sbin/t3vm-validate run "$R/guest.tar" "127.0.0.1:$open_port"
  chk "validate run: $why: the guest's folder stays" "1 mine" "$rc $(ls "$R/data/t3vm/test")"
  has "  and it says so" "$why" "$R/out"
done

# ---- the stop: the power button ----
# A stand-in for QEMU that hears the button only at the second press. The 20 s between two presses are 1 s here.
world
put lib/stop.sh usr/local/lib/t3vm/stop
/usr/bin/sed -i.bak 's/SECONDS + 20))/SECONDS + 1))/' "$R/usr/local/lib/t3vm/stop"
/bin/sleep 300 &
guest=$!
printf '#!%s\necho press >>"$R/presses"; [ "$(wc -l <"$R/presses")" -lt 2 ] || kill %s\n' "$bash_bin" "$guest" >"$R/usr/local/lib/t3vm/qmp"
chmod 755 "$R/usr/local/lib/t3vm/qmp"
MAINPID=$guest STOP_WAIT=8 run usr/local/lib/t3vm/stop
chk "a guest that misses the first press gets a second one, and no forced stop" "0 2 " \
  "$rc $(grep -c press "$R/presses") $(ls "$R/var/lib/node_exporter/textfile")"
kill "$guest" 2>/dev/null
# QEMU's control socket is busy at the first press. The 20 s stay, so a refused press must not count.
world
put lib/stop.sh usr/local/lib/t3vm/stop
/bin/sleep 300 &
guest=$!
printf '#!%s\necho press >>"$R/presses"; [ "$(wc -l <"$R/presses")" -ge 2 ] || exit 1; kill %s\n' "$bash_bin" "$guest" >"$R/usr/local/lib/t3vm/qmp"
chmod 755 "$R/usr/local/lib/t3vm/qmp"
MAINPID=$guest STOP_WAIT=8 run usr/local/lib/t3vm/stop
chk "a refused press is repeated at once, and no forced stop" "0 2 " "$rc $(grep -c press "$R/presses") $(ls "$R/var/lib/node_exporter/textfile")"
kill "$guest" 2>/dev/null

# ---- phase2-stop: a skip file counts once ----
world
touch "$R/etc/t3vm/skip-phase2-stop"
MAINPID_NOW=7 run usr/local/lib/t3vm/phase2-stop r1
has "first run skips and records it" "run=r1 boot=abc qemu=7" "$R/out"
chk "  and stops nothing" "0 0" "$rc $(calls 'systemctl stop')"
MAINPID_NOW=0 run usr/local/lib/t3vm/phase2-stop r2
chk "second run stops the VM" "0 1" "$rc $(calls 'systemctl stop t3vm.service')"
MAINPID_NOW=7 run usr/local/lib/t3vm/phase2-stop r3
chk "a VM that does not stop is an error" 1 "$rc"
aged() { # MINUTES: how often phase2-stop stops the VM with a skip file of that age
  world
  touch "$R/etc/t3vm/skip-phase2-stop"
  python3 -c 'import os, sys, time; t = time.time() - 60 * int(sys.argv[2]); os.utime(sys.argv[1], (t, t))' "$R/etc/t3vm/skip-phase2-stop" "$1"
  MAINPID_NOW=0 run usr/local/lib/t3vm/phase2-stop r1
  calls 'systemctl stop t3vm.service'
}
chk "a skip file of 3 h 50 min counts, one of 4 h 10 min does not" "0 1" "$(aged 230) $(aged 250)"

# ---- t3vm-off ----
net=sys/fs/cgroup/t3vm.slice/t3vm-net.service
with_passt() { # [survives]: a real process stands in for passt, another for QEMU, and a pipe for the kernel's kill switch
  world
  installed
  mkdir -p "$R/$net"
  echo "populated 1" >"$R/$net/cgroup.events"
  (
    /bin/sleep 300 &
    echo "$! passt.avx2" >"$R/procs"
    echo "$!" >"$R/passt"
    /bin/sleep 300 &
    echo "$! qemu-system-x86" >>"$R/procs"
  )
  [ $# = 0 ] || return 0
  mkfifo "$R/$net/cgroup.kill"
  ({ [ "$(cat "$R/$net/cgroup.kill")" != 1 ] || { kill "$(cat "$R/passt")" && /bin/sleep 0.3 && echo "populated 0" >"$R/$net/cgroup.events"; }; } 2>/dev/null &)
}
end_procs() {
  cut -d' ' -f1 "$R/procs" | xargs kill 2>/dev/null
  [ ! -p "$R/$net/cgroup.kill" ] || : <>"$R/$net/cgroup.kill"
}
runs() { pgrep -l | cut -d' ' -f2 | tr '\n' ' '; }
with_passt
run usr/local/sbin/t3vm-off
chk "off: mark, no rule, network stopped" "0 yes" "$rc $([ -e "$R/etc/t3vm/off" ] && [ ! -e "$R/table" ] && [ ! -e "$R/active/t3vm-net.service" ] && [ ! -e "$R/active/t3vm-wall.service" ] && echo yes)"
chk "  passt was gone before the rule" 0 "$(calls 'the rule goes while passt runs')"
chk "  and the rule went before systemd was asked" "nft delete table inet t3vm" "$(grep -E '^(nft|systemctl)' "$R/log" | head -1)"
chk "  QEMU runs on" "qemu-system-x86 " "$(runs)"
end_procs
with_passt
touch "$R/nft-broken"
run usr/local/sbin/t3vm-off
chk "off: nft does not answer, so no success" 1 "$rc"
end_procs
with_passt
touch "$R/systemd-broken"
run usr/local/sbin/t3vm-off
chk "off: systemd does not answer: passt and the rule go, but no success" "1 qemu-system-x86  no 0" \
  "$rc $(runs) $([ -e "$R/table" ] || echo no) $(calls 'the rule goes while passt runs')"
has "  and it says so" "FAILED: systemd did not stop t3vm-net.service" "$R/out"
has "  for both stops" "FAILED: systemd did not stop t3vm-wall.service" "$R/out"
end_procs
with_passt
touch "$R/systemd-broken" "$R/nft-broken"
run usr/local/sbin/t3vm-off
has "off: neither systemd nor nft answers: the rule may still be there" "FAILED: nft does not answer, so the rule may still be loaded" "$R/out"
end_procs
with_passt
touch "$R/systemd-broken"
ln -s "$R/none/off" "$R/etc/t3vm/off"
run usr/local/sbin/t3vm-off
chk "off: no mark and no systemd: the rule stays" "1 yes 0" \
  "$rc $([ -e "$R/table" ] && echo yes) $(calls 'nft delete')"
has "  and it says what runs on: the timers" "FAILED: systemd did not stop the VM's timers" "$R/out"
has "  the VM" "FAILED: systemd did not take the order to stop the VM" "$R/out"
has "  and the rule" "the network can come back, and the rule stays. If the rule hurts this node" "$R/out"
end_procs
with_passt
touch "$R/cancels-one-stop"
run usr/local/sbin/t3vm-off
chk "off: a check cancels the first stop: success all the same" "0 no" "$rc $([ -e "$R/active/t3vm-net.service" ] || echo no)"
end_procs
with_passt
touch "$R/loads-rule-late"
/bin/rm "$R/active/t3vm-wall.service"
run usr/local/sbin/t3vm-off
chk "off: the network's start loads the rule once more meanwhile: gone in the end" "0 no" "$rc $([ -e "$R/table" ] || echo no)"
end_procs
with_passt
ln -s "$R/none/off" "$R/etc/t3vm/off"
echo activating >"$R/active/t3vm-state.service" # a check that runs right now
run usr/local/sbin/t3vm-off
chk "off: the mark cannot be written: network, VM and timers stop, the rule stays, no success" "1 yes 0 t3vm-wall.service" \
  "$rc $([ -e "$R/table" ] && echo yes) $(calls 'nft delete|stop.* t3vm-wall') $(find "$R/active" -type f ! -name "*ssh*" -exec basename {} \;)"
has "  and it says so" "/etc/t3vm/off could not be written" "$R/out"
has "  with the command that deletes the rule" "the rule stays. If the rule hurts this node, delete it yourself: sudo nft delete table inet t3vm" "$R/out"
end_procs
with_passt
touch "$R/nft-stuck"
run usr/local/sbin/t3vm-off
chk "off: the rule does not go: no success" 1 "$rc"
has "  and it says so" "the rule is still loaded" "$R/out"
end_procs
with_passt survives
run usr/local/sbin/t3vm-off
chk "off: the kernel's switch does nothing, systemd stops passt: the rule goes after it" "0 qemu-system-x86  no 0" \
  "$rc $(runs) $([ -e "$R/table" ] || echo no) $(calls 'the rule goes while passt runs')"
end_procs
for events in "populated 1" "" none; do
  with_passt survives
  touch "$R/stuck-t3vm-net.service"
  case $events in none) /bin/rm "$R/$net/cgroup.events" ;; *) echo "$events" >"$R/$net/cgroup.events" ;; esac
  run usr/local/sbin/t3vm-off
  chk "off: passt survives everything, the kernel says '$events': the rule stays, no success" "1 passt.avx2 qemu-system-x86  yes 0" \
    "$rc $(runs) $([ -e "$R/table" ] && echo yes) $(calls 'nft delete|stop.* t3vm-wall')"
  has "  and it says how to delete the rule" "the rule stays. If the rule hurts this node, delete it yourself: sudo nft delete table inet t3vm" "$R/out"
  end_procs
done

# passt's start command, with a stand-in for passt.
world
start=$(/usr/bin/sed -n "s/^ExecStart=.bin.sh -c '\(.*\)'$/\1/p" "$role/files/units/t3vm-net.service" | /usr/bin/sed "s#/etc/t3vm#$R/etc/t3vm#g; s#/usr/bin/passt#echo passt#")
starts() { /bin/sh -c "${start/exec echo/echo}" 2>&1 | cut -d' ' -f1,2; }
chk "passt starts" "passt --foreground" "$(starts)"
touch "$R/etc/t3vm/off"
chk "  not with the emergency mark, and that is no failure" " 0" "$(starts) $(/bin/sh -c "$start" >/dev/null && echo 0)"
/bin/rm -r "$R/etc/t3vm"
chk "  and not if it cannot look for the mark" "" "$(starts)"
world
first=$(/usr/bin/sed -n 's/^ExecCondition=+//p' "$role/files/units/t3vm-net.service" | /usr/bin/sed "s#/etc/t3vm#$R/etc/t3vm#; s#/usr/bin/test#test#")
# shellcheck disable=SC2086
looks() { [ -n "$first" ] && { $first && echo starts || echo "stops $?"; }; }
chk "the network's first start step lets it start" "starts" "$(looks)"
touch "$R/etc/t3vm/off"
# systemd: 1-254 ends the start without a failure.
chk "  not with the emergency mark, also after a crash" "stops 1" "$(looks)"

# ---- removal ----
ours() { # what is left of the role
  (cd "$R" && ls -d etc/systemd/system/t3vm* etc/systemd/system/*.wants/t3vm* run/systemd/system/t3vm* run/t3vm etc/tmpfiles.d/t3vm.conf \
    usr/local/sbin/t3vm* usr/local/lib/t3vm etc/t3vm $prom/t3vm* var/lib/t3vm* table 2>/dev/null) | tr '\n' ' '
}
clean_world() {
  world
  (cd "$R" && /bin/rm -r etc/t3vm run/t3vm usr/local/sbin/t3vm* usr/local/lib/t3vm)
}
clean_world
run remove remove
chk "clean node: silent, and nothing is called but looks" "0  0 0" "$rc $(cat "$R/out") $(changed_something) $(calls 'daemon-reload|reset-failed')"

world
installed
run remove check
chk "check mode changes nothing" "0 0 yes" "$rc $(changed_something) $([ ! -e "$R/etc/t3vm/removing" ] && [ -e "$R/table" ] && echo yes)"
has "  and says what it would do" "would remove $R/etc/systemd/system/t3vm.service" "$R/out"

run remove remove
chk "full removal" "0 " "$rc $(ours)"
has "  prints what it removed" "removed $R/etc/systemd/system/t3vm.service" "$R/out"
chk "  the disk and other metrics stay" "yes" "$([ -e "$R/data/t3vm/disk.raw" ] && [ -e "$R/$prom/other.prom" ] && echo yes)"
chk "  resets only its own failed units" "11 " "$(grep reset-failed "$R/log" | tr ' ' '\n' | grep -c t3vm) $(grep reset-failed "$R/log" |
  tr ' ' '\n' | sed 1,2d | while read -r u; do [ -e "$role/files/units/$u" ] || [ -e "$role/templates/$u.j2" ] || echo "$u"; done)"
: >"$R/log"
run remove remove
chk "  a second run is silent" "0  0" "$rc $(cat "$R/out") $(changed_something)"

world && installed && echo failed >"$R/active/t3vm-fence.service" && echo 2 >"$R/getent-rc"
mkdir -p "$R/sys/fs/cgroup/t3vm.slice" && echo "populated 0" >"$R/sys/fs/cgroup/t3vm.slice/cgroup.events"
run remove remove
chk "a failed unit, an empty slice and no such user: all gone" "0 " "$rc $(ours)"
world && installed && /bin/rm "$R/$prom/t3vm_expected.prom" && mkdir "$R/$prom/t3vm_expected.prom"
run remove remove
chk "the alert file cannot be deleted: fails" 1 "$rc"
has "  and it says so" "could not delete $R/$prom/t3vm_expected.prom" "$R/out"

# Files of somebody else with names like ours.
foreign="etc/systemd/system/t3vm-backup.service etc/systemd/system/t3vm.service.d/mine.conf etc/t3vm/notes usr/local/sbin/t3vm-backup $prom/t3vm_backup.prom"
add_foreign() { (
  cd "$R" && mkdir -p etc/systemd/system/t3vm.service.d etc/t3vm
  for f in $foreign; do echo mine >"$f"; done
); }
# shellcheck disable=SC2086
foreign_left() { (cd "$R" && cat $foreign 2>/dev/null | grep -c mine); }
clean_world
add_foreign
run remove remove
chk "only files of somebody else: silent, touches nothing" "0  0 5" "$rc $(cat "$R/out") $(changed_something) $(foreign_left)"
world && installed && add_foreign
run remove remove
chk "files of somebody else among ours: they stay, ours go" "0 5 $foreign " \
  "$rc $(foreign_left) $(cd "$R" && find etc usr run $prom -type f ! -name other.prom | LC_ALL=C sort | tr '\n' ' ')"
has "  and it says what it keeps" "kept $R/etc/t3vm with files that this role did not write: notes" "$R/out"
run remove remove
chk "  a second run is silent" "0 " "$rc $(cat "$R/out")"

gives_up() { # NAME TEXT: rule, scripts, alerts and the timer must be there
  run remove remove
  chk "$1: gives up, rule and alerts stay, timer runs" "1 yes" \
    "$rc $([ -e "$R/table" ] && [ -e "$R/$prom/t3vm_expected.prom" ] && [ -e "$R/usr/local/lib/t3vm/common" ] && [ -e "$R/etc/t3vm/removing" ] && [ -e "$R/active/t3vm-state.timer" ] && echo yes)"
  has "$1" "$2" "$R/out"
}
world && installed && echo activating >"$R/active/t3vm-state.service"
touch "$R/stuck-t3vm-state.service"
gives_up "a state check that never ends" "t3vm-state.service still runs"
chk "  after 60 looks" 60 "$(calls '^sleep 1$')"
world && installed && touch "$R/stuck-t3vm.service"
gives_up "QEMU does not stop" "t3vm.service still runs"
world && installed && echo active >"$R/active/t3vm-ssh.service" && touch "$R/stuck-t3vm-ssh.service"
gives_up "the SSH proxy does not stop" "t3vm-ssh.service still runs"
world && installed && touch "$R/systemd-broken"
gives_up "systemd does not answer" "systemd does not answer"
world && installed && echo "99999999 stray" >"$R/stray"
gives_up "a process that the units do not know" "a process of the user t3vm is left: 99999999 stray"
world && installed && mkdir -p "$R/sys/fs/cgroup/t3vm.slice" && printf 'populated 1\nfrozen 0\n' >"$R/sys/fs/cgroup/t3vm.slice/cgroup.events"
echo 2 >"$R/getent-rc"
gives_up "a process in the slice, and its user is gone" "a process is left in t3vm.slice"
world && installed && echo 1 >"$R/getent-rc"
gives_up "the list of users cannot be read" "the list of users cannot be read"
world && installed && touch "$R/pgrep-broken"
gives_up "pgrep fails" "pgrep does not answer"
world && installed && touch "$R/nft-broken"
gives_up "nft fails" "nft does not answer"
world && installed && touch "$R/nft-stuck"
gives_up "the rule does not go" "the firewall rule is still loaded"

world && installed && touch "$R/stuck-t3vm-ssh.socket"
gives_up "the SSH port does not close" "t3vm-ssh.socket still runs"
world && installed && /bin/rm "$R/active/t3vm-state.timer" && touch "$R/nft-stuck"
run remove remove
chk "gives up, and the timer was off before: it stays off" "1 off" "$rc $([ -e "$R/active/t3vm-state.timer" ] || echo off)"
clean_world
mkdir "$R/etc/t3vm" && touch "$R/etc/t3vm/.mine"
run remove remove
chk "a folder with only a hidden file of somebody else: silent" "0  0" "$rc $(cat "$R/out") $(changed_something)"

world && installed && touch "$R/rm-broken"
run remove remove
chk "a file cannot be deleted: fails, and the alerts stay" "1 yes" "$rc $([ -e "$R/$prom/t3vm_expected.prom" ] && echo yes)"
has "  and it says so" "could not delete all files" "$R/out"
/bin/rm "$R/rm-broken"
run remove remove
chk "  then repeated" "0 " "$rc $(ours)"
world && installed && mkdir "$R/etc/t3vm/extra"
run remove remove
chk "one of the last files cannot be deleted: fails, and the alerts stay" "1 yes" "$rc $([ -e "$R/$prom/t3vm_expected.prom" ] && echo yes)"
has "  and it says so" "could not delete the files in $R/etc/t3vm" "$R/out"
/bin/rmdir "$R/etc/t3vm/extra"
run remove remove
chk "  then repeated" "0 " "$rc $(ours)"

# Killed at each step in turn, then run again.
n=0
while n=$((n + 1)) && [ "$n" -lt 60 ]; do
  world
  installed
  DIE_AT=$n run remove remove
  [ "$rc" != 0 ] || break
  [ -e "$R/table" ] || [ ! -s "$R/procs" ] || chk "killed at step $n: the rule outlives the VM's processes" yes no
  (cd "$R" && /bin/rmdir run/t3vm usr/local/lib/t3vm etc/t3vm) 2>/dev/null # empty folders may go after the alerts
  left=$(ours)
  if [ -n "$left" ] && [ ! -e "$R/$prom/t3vm_expected.prom" ]; then chk "killed at step $n: the alert file goes last" "" "$left"; fi
  run remove remove
  chk "killed at step $n, then repeated" "0 " "$rc $(ours)"
done
chk "the loop killed it at more than 10 steps, and then a run got through" yes "$([ "$n" -gt 10 ] && [ "$n" -lt 60 ] && echo yes)"

# ---- the lab's k3s script: a step that fails must stop it ----
world
k3s_up() { : >"$R/log" && IMPORT=$1 bash "$role/tests/lab/k3s.sh" up >"$R/out" 2>&1 && echo "up $(calls 'get nodes -o wide')" || echo "failed $(calls 'get nodes -o wide')"; }
chk "k3s.sh up: an image that does not load stops it" "up 1, failed 0" "$(k3s_up 0), $(k3s_up 1)"
chk "k3s.sh up: a node that never gets ready stops it" "failed 0" "$(W1=NotReady k3s_up 0)"

# ---- the role's own decisions, run by Ansible ----
play=$T/play
mkdir -p "$play/roles" "$play/library"
touch "$play/ansible.cfg"
cp -R "$role" "$play/roles/t3_worker_vm"
/bin/rm -rf "$play/roles/t3_worker_vm/tests"
# Modules that need root or systemd become a module that only writes down its arguments.
cat >"$play/library/note.py" <<'P'
#!/usr/bin/python3
# WANT_JSON
import json, os, sys
a = {k: v for k, v in json.load(open(sys.argv[1])).items() if not k.startswith("_")}
open(os.environ["R"] + "/log", "a").write("note " + json.dumps(a, sort_keys=True) + "\n")
print(json.dumps({"changed": False}))
P
sed -i.bak -E "s#(^|[ \"])/(etc|run|var|usr/local)/#\1$R/\2/#g
  s#ansible.builtin.(package|user|systemd_service):#note:#; /^ *(owner|group): /d; s#command: mountpoint .*#command: \"true\"#
  s#ansible.builtin.command: \"ss .*#ansible.builtin.command: \"cat $R/listener\"#; s#cmd: systemd-tmpfiles .*#cmd: \"true\"#" \
  "$play/roles/t3_worker_vm/tasks/"*.yml
world # makes $R/remove
cp "$R/remove" "$play/roles/t3_worker_vm/files/t3vm-remove.sh"
cat >"$play/play.yml" <<X
- hosts: localhost
  gather_facts: false
  vars:
    ansible_host: 192.0.2.1
    t3_worker_vm_mount: $R/data
  roles: [t3_worker_vm]
X
role_run() { # ENABLED: output in $R/out
  ANSIBLE_CONFIG="$play/ansible.cfg" ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False ANSIBLE_NOCOLOR=1 \
    ansible-playbook -c local -e ansible_python_interpreter="$(command -v python3)" -e "t3_worker_vm_enabled=$1" "$play/play.yml" >"$R/out" 2>&1
  rc=$?
}
started() { grep -o '"enabled": true, "name": "[^"]*", "state": "started"' "$R/log" | sed 's/.*name": "\([^"]*\)".*/\1/' | tr '\n' ' '; }
bare() {
  clean_world
  mkdir -p "$R/usr/local/sbin"
  echo "LISTEN 0" >"$R/listener"
}

bare
role_run false
chk "off, clean node: changes nothing, calls nothing" "0 changed=0 0" "$rc $(grep -o 'changed=[0-9]*' "$R/out") $(changed_something)"
chk "off: installs nothing" "" "$(find "$R/usr" "$R/etc" -name '*t3vm*')"
world
installed
role_run false
chk "off, after an install: removes it and reports one change" "0 changed=1 " "$rc $(grep -o 'changed=[0-9]*' "$R/out") $(ours)"
world
installed
touch "$R/nft-broken"
role_run false
chk "off, and the removal gives up: the role fails" "2 failed=1" "$rc $(grep -o 'failed=[0-9]*' "$R/out")"

bare
mkdir -p "$R/etc/t3vm"
touch "$R/etc/t3vm/removing" "$R/etc/t3vm/off"
role_run true
chk "on, no VM yet: starts nothing, tells monitoring nothing" "0  " "$rc $(started) $(cd "$R/$prom" && echo t3vm* | grep -v '\*')"
chk "on: clears the removal mark, keeps the emergency mark" "off" "$(cd "$R/etc/t3vm" && echo off removing | xargs -n1 | while read -r m; do [ ! -e "$m" ] || echo "$m"; done)"
chk "on: no removal" 0 "$(calls 'systemctl')"
chk "on: every unit that a start needs is there" "11" "$(find "$R/etc/systemd/system" -maxdepth 1 -name 't3vm*' | wc -l | tr -d ' ')"
chk "on: every program that a unit or script calls is there" "" "$(grep -rhoE '/usr/local/(lib/t3vm|sbin)/[a-z0-9.-]+' "$role/files" "$role/templates" | grep -v '/t3vm-$' | sort -u | while read -r f; do [ -e "$R$f" ] || echo "$f"; done)"

touch "$R/etc/t3vm/installed"
mkdir -p "$R/run/t3vm"
: >"$R/log"
role_run true
chk "on, VM installed: enables and starts all three" "0 t3vm-ssh.socket t3vm-state.timer t3vm-start.timer " "$rc $(started)"
chk "  tells monitoring" "t3vm_expected 1" "$(cat "$R/$prom/t3vm_expected.prom")"
chk "  leaves the listening SSH port alone" "0" "$(calls '"state": "stopped"')"
chk "  never restarts anything" "0" "$(calls restarted)"
: >"$R/log"
: >"$R/listener"
role_run true
chk "the same again: changes nothing" "changed=0" "$(grep -o 'changed=[0-9]*' "$R/out")"
chk "nothing listens on the SSH port: stops socket and service first" 2 "$(calls '"name": "t3vm-ssh.(socket|service)", "state": "stopped"')"
echo "LISTEN 0" >"$R/listener"
echo "# old" >>"$R/etc/systemd/system/t3vm-ssh.socket"
: >"$R/log"
role_run true
chk "changed SSH unit: stops socket and service first" 2 "$(calls '"name": "t3vm-ssh.(socket|service)", "state": "stopped"')"
echo "# old" >>"$R/etc/systemd/system/t3vm-net.service"
: >"$R/log"
role_run true
chk "another changed unit: stops nothing" 0 "$(calls '"state": "stopped"')"
# Everything that the role just installed, and each path that its scripts write.
touch "$R/etc/t3vm/"{test.env,extra,installed,off,skip-phase2-stop{,.tmp,.used}} "$R/$prom/"{t3vm,t3vm_stop}.prom{,.tmp} "$R/run/t3vm/"{passt,qmp}.sock \
  "$R/var/lib/t3vm-last-fence-failure"{,.tmp}
run remove remove
chk "the removal knows every file that the role installs and its scripts write" "0  0" "$rc $(ours) $(grep -c ^kept "$R/out")"

# ---- node-config.yml: a failure of this role costs no other play, and the run still fails ----
wired=$T/wired
mkdir -p "$wired/roles/t3_worker_vm/tasks"
touch "$wired/ansible.cfg"
echo '- ansible.builtin.command: "true"
- ansible.builtin.fail: {msg: "boom on {{ inventory_hostname }}"}
  when: inventory_hostname in broken.split(",")' >"$wired/roles/t3_worker_vm/tasks/main.yml"
printf '%s\n' '[all:vars]' ansible_connection=local "ansible_python_interpreter=$(command -v python3)" '[control_plane]' cp \
  '[workers]' w1 w2 vm '[virtual]' vm >"$wired/hosts"
# Each play keeps its place and hosts. The worker VM's play stays as it is, without sudo, and the others only print a line.
yq 'map(select(.roles[].role == "t3_worker_vm")) as $vm
  | [.[] | {"name": .name, "hosts": .hosts, "gather_facts": false, "tasks": [{"ansible.builtin.debug": {"msg": "a play ran"}}]}]
  | (.[] | select(.name == $vm[0].name)) = ($vm[0] | del(.become))' "$role/../../node-config.yml" >"$wired/play.yml"
wired_run() { # ANSIBLE-ARGS...
  ANSIBLE_CONFIG="$wired/ansible.cfg" ANSIBLE_NOCOLOR=1 ANSIBLE_SSH_RETRIES=0 ansible-playbook -i "$wired/hosts" "$@" "$wired/play.yml" >"$T/out" 2>&1
  rc=$?
}
others() { grep -c '^ok: \[cp\]' "$T/out"; } # one for each play of the control plane
chk "the worker VM's play is the last one, for the two physical workers" "workers:!virtual t3_worker_vm 1" \
  "$(yq '.[-1].hosts + " " + .[-1].roles[0].role' "$wired/play.yml") $(grep -c 'role: t3_worker_vm' "$wired/play.yml")"
chk "  as root" true "$(yq '.[-1].become' "$role/../../node-config.yml")"
wired_run -e broken=none
all=$(others)
chk "no failure: the run is green, and the role runs on two nodes" "0 w1 w2 yes" \
  "$rc $(sed -n 's/^changed: \[\(.*\)\]/\1/p' "$T/out" | sort | tr '\n' ' ')$([ "$all" -ge 3 ] && echo yes)"
wired_run -e broken=w1,w2
chk "the role fails on both workers: every other play ran, and the run fails" "2 $all" "$rc $(others)"
# Nothing listens on port 1.
yq -i '.[-1].vars = {"ansible_connection": "ssh", "ansible_host": "127.0.0.1", "ansible_port": 1}' "$wired/play.yml"
wired_run -e broken=none
chk "both workers cannot be reached: every other play ran, and the run fails" "4 $all 2" \
  "$rc $(others) $(grep -c 'UNREACHABLE' "$T/out")"

echo "passed $pass, failed $fail"
[ "$fail" = 0 ]
