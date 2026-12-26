#!/usr/bin/env bash
# Offline checks for ansible/roles/base_config/files/node-script-lib.sh. Needs bash 4+ (macOS:
# /opt/homebrew/bin/bash). No root. Each failure case puts a stub mktemp/cat/chmod/mv first on
# PATH; the whole-script behaviour of the callers is checked by heal-harness/run-all.sh.
# Run: bash node-maintenance/lib/tests/test-node-script-lib.sh
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
LIB="$HERE/../../ansible/roles/base_config/files/node-script-lib.sh"
ROLES="$HERE/../../ansible/roles"
INPUTS="$HERE/heal-harness/inputs"
# shellcheck source=../../ansible/roles/base_config/files/node-script-lib.sh
. "$LIB"

pass=0 fail=0
chk() {
	if [ "$2" = "$3" ]; then
		echo "PASS: $1"
		pass=$((pass + 1))
	else
		echo "FAIL: $1 (want=$2 got=$3)"
		fail=$((fail + 1))
	fi
}
mode() { stat -c %a "$1" 2>/dev/null || stat -f %Lp "$1"; }
temps() { find "$1" -name '*.XXXXXX' -o -name '*.prom.*' -o -name 'state.*' | wc -l | tr -d ' '; }

T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
STUBS="$T/stubs"
mkdir -p "$STUBS"
# stub NAME BODY: a command that runs BODY in place of the real NAME, inside with_stub only.
stub() { printf '#!/usr/bin/env bash\n%s\n' "$2" >"$STUBS/$1" && chmod +x "$STUBS/$1"; }
with_stub() { PATH="$STUBS:$PATH" "$@"; }
reset() {
	rm -f "${STUBS:?}"/* "$T"/cat-calls
	rm -rf "$T/d" && mkdir -p "$T/d" && printf 'old\n' >"$T/d/f.prom"
}

# A producer far larger than any pipe buffer, so a helper that stops reading makes it fail
# with SIGPIPE. The test measures the local pipe capacity first and checks the producer beats it.
BIG=$((4 * 1024 * 1024))
producer() { head -c "$BIG" /dev/zero | tr '\0' 'x'; }
pipe_cap=$(python3 -c 'import os,fcntl; r,w=os.pipe(); os.set_blocking(w,False)
n=0
try:
    while True: n+=os.write(w,b"x"*4096)
except BlockingIOError: print(n)' 2>/dev/null || echo 65536)
chk "payload exceeds the pipe capacity ($pipe_cap bytes)" 1 "$([ "$BIG" -gt "$pipe_cap" ] && echo 1 || echo 0)"

# 1. a normal write
reset
printf 'a 1\nb 2\n' | textfile_write "$T/d/f.prom"
rc=$?
chk "1 write: returns 0" 0 "$rc"
chk "1 write: bytes" "$(printf 'a 1\nb 2\n' | od -c)" "$(od -c <"$T/d/f.prom")"
chk "1 write: mode 0644" 644 "$(mode "$T/d/f.prom")"
chk "1 write: no temp file left" 0 "$(temps "$T/d")"

# 2. mktemp fails: stdin is still read to the end, and the old file stays.
reset
stub mktemp 'exit 1'
producer | with_stub textfile_write "$T/d/f.prom"
st=("${PIPESTATUS[@]}")
chk "2 mktemp fails: producer not killed" 0 "${st[0]}"
chk "2 mktemp fails: returns 1" 1 "${st[1]}"
chk "2 mktemp fails: old file unchanged" old "$(cat "$T/d/f.prom")"
chk "2 mktemp fails: no temp file left" 0 "$(temps "$T/d")"

# 3. chmod fails
reset
stub chmod 'exit 1'
printf 'new\n' | with_stub textfile_write "$T/d/f.prom"
chk "3 chmod fails: returns 1" 1 "$?"
chk "3 chmod fails: old file unchanged" old "$(cat "$T/d/f.prom")"
chk "3 chmod fails: temp file removed" 0 "$(temps "$T/d")"

# 4. mv fails
reset
stub mv 'exit 1'
printf 'new\n' | with_stub textfile_write "$T/d/f.prom"
chk "4 mv fails: returns 1" 1 "$?"
chk "4 mv fails: old file unchanged" old "$(cat "$T/d/f.prom")"
chk "4 mv fails: temp file removed" 0 "$(temps "$T/d")"

# 4b. the payload write fails after the temp file exists: the first cat writes 10 bytes and
# exits 1 without reading the rest; later cats are the real one (the drain).
reset
stub cat "n=\$(( \$(/bin/cat \"$T/cat-calls\" 2>/dev/null || echo 0) + 1 )); echo \"\$n\" >\"$T/cat-calls\"
if [ \"\$n\" -eq 1 ]; then head -c 10; exit 1; fi
exec /bin/cat \"\$@\""
producer | with_stub textfile_write "$T/d/f.prom"
st=("${PIPESTATUS[@]}")
chk "4b payload write fails: producer not killed" 0 "${st[0]}"
chk "4b payload write fails: returns 1" 1 "${st[1]}"
chk "4b payload write fails: old file unchanged" old "$(cat "$T/d/f.prom")"
chk "4b payload write fails: temp file removed" 0 "$(temps "$T/d")"

# 5. state_write bytes: identical to the callers' old printf '%s %s %s %s\n' (and 5 fields).
reset
state_write "$T/d/state" 1791057600 1 1 1791057600
chk "5 state 4 fields: bytes" "$(printf '%s %s %s %s\n' 1791057600 1 1 1791057600 | od -c)" "$(od -c <"$T/d/state")"
chk "5 state: mode 0600" 600 "$(mode "$T/d/state")"
state_write "$T/d/state" 10 2 5 99 111
chk "5 state 5 fields: bytes" "$(printf '%s %s %s %s %s\n' 10 2 5 99 111 | od -c)" "$(od -c <"$T/d/state")"
read -r a b c d e <"$T/d/state"
chk "5 state 5 fields: read back" "10 2 5 99 111" "$a $b $c $d $e"

# 5b. state_write failures: returns 1, the old state stays, no temp file.
for case in "mktemp:exit 1" "chmod:exit 1" "mv:exit 1"; do
	reset
	printf '1 2 3 4\n' >"$T/d/state"
	stub "${case%%:*}" "${case#*:}"
	with_stub state_write "$T/d/state" 9 9 9 9
	chk "5b state_write, ${case%%:*} fails: returns 1" 1 "$?"
	chk "5b state_write, ${case%%:*} fails: old state unchanged" "1 2 3 4" "$(cat "$T/d/state")"
	chk "5b state_write, ${case%%:*} fails: no temp file" 0 "$(temps "$T/d")"
done
reset
printf '1 2 3 4\n' >"$T/d/state"
stub cat "n=\$(( \$(/bin/cat \"$T/cat-calls\" 2>/dev/null || echo 0) + 1 )); echo \"\$n\" >\"$T/cat-calls\"
if [ \"\$n\" -eq 1 ]; then head -c 3; exit 1; fi
exec /bin/cat \"\$@\""
with_stub state_write "$T/d/state" 9 9 9 9
chk "5b state_write, payload fails: returns 1" 1 "$?"
chk "5b state_write, payload fails: old state unchanged" "1 2 3 4" "$(/bin/cat "$T/d/state")"
chk "5b state_write, payload fails: no temp file" 0 "$(temps "$T/d")"

# 6. ufw_chains_hash: equal to the body the three firewall scripts carried, and blind to non-ufw lines.
old_ufw_chains_hash() {
	{
		"$IPTABLES_SAVE" 2>/dev/null | grep -E '^:ufw-|^-A ufw-' || true
		"$IP6TABLES_SAVE" 2>/dev/null | grep -E '^:ufw6-|^-A ufw6-' || true
	} | sha256sum | awk '{print $1}'
}
command -v sha256sum >/dev/null || sha256sum() { shasum -a 256; }
reset
cp "$INPUTS/iptables-save.v4" "$T/v4" && cp "$INPUTS/iptables-save.v6" "$T/v6"
stub save4 "/bin/cat \"$T/v4\"" && stub save6 "/bin/cat \"$T/v6\""
IPTABLES_SAVE="$STUBS/save4" IP6TABLES_SAVE="$STUBS/save6"
h0="$(ufw_chains_hash)"
chk "6 hash: equals the old body" "$(old_ufw_chains_hash)" "$h0"
chk "6 hash: not the empty-input hash" 1 "$([ "$h0" != "$(printf '' | sha256sum | awk '{print $1}')" ] && echo 1 || echo 0)"
echo '-A KUBE-FIREWALL -j RETURN' >>"$T/v4"
chk "6 hash: a non-ufw rule leaves it unchanged" "$h0" "$(ufw_chains_hash)"
echo '-A ufw-user-input -p tcp --dport 22 -j ACCEPT' >>"$T/v4"
chk "6 hash: a ufw rule changes it" 1 "$([ "$(ufw_chains_hash)" != "$h0" ] && echo 1 || echo 0)"
h_v4="$(ufw_chains_hash)"
echo '-A ufw6-user-input -p tcp --dport 22 -j ACCEPT' >>"$T/v6"
chk "6 hash: a ufw6 rule changes it" 1 "$([ "$(ufw_chains_hash)" != "$h_v4" ] && echo 1 || echo 0)"

# 7. the load guard in a real caller: an empty library, and one without state_write.
# The stub systemctl reports k3s-agent inactive and logs each call. If a guard fails open, the
# script exits before any recovery step, and the call log shows that it got that far.
reset
stub systemctl "echo \"\$*\" >>\"$T/systemctl-calls\"; exit 3"
stub logger 'exit 0'
: >"$T/empty-lib.sh"
awk '/^state_write\(\)/{skip=1} skip&&/^}/{skip=0; next} !skip' "$LIB" >"$T/partial-lib.sh"
chk "7 partial lib really lacks state_write" 0 "$(grep -c '^state_write()' "$T/partial-lib.sh")"
for lib in empty-lib partial-lib; do
	rm -f "$T/systemctl-calls"
	out="$(NODE_SCRIPT_LIB="$T/$lib.sh" with_stub bash "$ROLES/clusterip_heal/files/clusterip-heal.sh" 2>&1)"
	chk "7 guard, $lib: exits 1" 1 "$?"
	chk "7 guard, $lib: names that library" 1 "$(echo "$out" | grep -c "cannot load $T/$lib.sh")"
	chk "7 guard, $lib: stops before any systemctl call" 0 "$(if [ -f "$T/systemctl-calls" ]; then wc -l <"$T/systemctl-calls" | tr -d ' '; else echo 0; fi)"
done
# The guards of the two scripts that create chains, with a library that lacks ufw_drop_created_chains.
awk '/^ufw_drop_created_chains\(\)/{skip=1} skip&&/^}/{skip=0; next} !skip' "$LIB" >"$T/no-drop-lib.sh"
chk "7 no-drop lib really lacks ufw_drop_created_chains" 0 "$(grep -c '^ufw_drop_created_chains()' "$T/no-drop-lib.sh")"
for s in ufw-preheal.sh ufw-heal-post-k3s.sh; do
	out="$(NODE_SCRIPT_LIB="$T/no-drop-lib.sh" with_stub bash "$ROLES/firewall/files/$s" 2>&1)"
	chk "7 guard, $s, no-drop lib: exits 1" 1 "$?"
	chk "7 guard, $s, no-drop lib: names the library" 1 "$(echo "$out" | grep -c "cannot load $T/no-drop-lib.sh")"
done
# Every caller's guard, with an empty library.
for s in clusterip_heal/files/clusterip-heal.sh clusterip_heal_cp/files/clusterip-heal-cp.sh \
	node_isolation_heal/files/node-isolation-heal.sh immich_gpu_node/files/immich-gpu-heal.sh \
	firewall_preflight/files/firewall-preflight.sh k3s_config/files/k3s-wait-ready.sh \
	firewall/files/ufw-heal-post-k3s.sh firewall/files/ufw-preheal.sh; do
	rm -f "$T/systemctl-calls"
	out="$(NODE_SCRIPT_LIB="$T/empty-lib.sh" with_stub bash "$ROLES/$s" 2>&1)"
	chk "7 guard, ${s##*/}: exits 1 on an empty library" 1 "$?"
	chk "7 guard, ${s##*/}: names the library" 1 "$(echo "$out" | grep -c "cannot load $T/empty-lib.sh")"
	chk "7 guard, ${s##*/}: stops before any systemctl call" 0 "$(if [ -f "$T/systemctl-calls" ]; then wc -l <"$T/systemctl-calls" | tr -d ' '; else echo 0; fi)"
done

# 8. the library holds function definitions and two path settings: sourcing it runs no command.
chk "8 lib: bash -n" 0 "$(bash -n "$LIB" >/dev/null 2>&1; echo $?)"
# The trace shows the `.` itself; any other traced line is a command the library runs.
# shellcheck source=../../ansible/roles/base_config/files/node-script-lib.sh
chk "8 lib: no top-level command" 0 "$( (PS4='+'; set -x; . "$LIB") 2>&1 | grep -v '^+*\. ' | grep -vE '^\++ ?UFW_[A-Z_]+=/run/' | grep -c '^+')"

# 9. ufw_create_missing_chains and ufw_drop_created_chains, against stub iptables binaries. `have`
# lists the chains that exist, `busy` the ones whose -L exits 4.
reset
cat >"$STUBS/ipt4" <<'EOF'
#!/usr/bin/env bash
echo "${0##*/} $*" >>"$T/ipt-calls"
case $1 in
-L)
	grep -qx -- "$2" "$T/busy" && exit 4
	grep -qx -- "$2" "$T/have" || exit 1
	;;
-N) echo "$2" >>"$T/have" ;;
-X) exit 4 ;;
esac
EOF
chmod +x "$STUBS/ipt4" && cp "$STUBS/ipt4" "$STUBS/ipt6"
export T
IPTABLES="$STUBS/ipt4" IP6TABLES="$STUBS/ipt6"
mkdir -p "$T/rules"
export UFW_RULES_DIR="$T/rules"
UFW_RELOAD_DUE="$T/reload-due" UFW_REPAIR_LOCK="$T/repair.lock"
printf '%s\n' '*filter' ':ufw-before-input - [0:0]' ':ufw-not-local - [0:0]' ':INPUT ACCEPT [0:0]' '-A ufw-before-input -j RETURN' >"$T/rules/before.rules"
printf '%s\n' '*filter' ':ufw-user-input - [0:0]' ':ufw-busy - [0:0]' >"$T/rules/user.rules"
printf '%s\n' '*filter' ':ufw6-user-input - [0:0]' >"$T/rules/user6.rules"
echo ufw-before-input >"$T/have"
echo ufw-busy >"$T/busy"
: >"$T/ipt-calls"
created="$(ufw_create_missing_chains)"
chk "9 create: prints each missing chain, and no present, busy or built-in one" \
	"$(printf '%s\n' "$IPTABLES ufw-not-local" "$IPTABLES ufw-user-input" "$IP6TABLES ufw6-user-input")" "$created"
chk "9 create: creates exactly those" "$(printf '%s\n' 'ipt4 -N ufw-not-local' 'ipt4 -N ufw-user-input' 'ipt6 -N ufw6-user-input')" \
	"$(grep -- ' -N ' "$T/ipt-calls")"
chk "9 create: a second run finds nothing" "" "$(ufw_create_missing_chains)"
: >"$T/ipt-calls"
ufw_drop_created_chains <<<"$created"
chk "9 drop: returns 0 although -X refuses" 0 "$?"
chk "9 drop: -X with the binary of each family" "$(printf '%s\n' 'ipt4 -X ufw-not-local' 'ipt4 -X ufw-user-input' 'ipt6 -X ufw6-user-input')" \
	"$(cat "$T/ipt-calls")"
: >"$T/ipt-calls"
printf '\n' | ufw_drop_created_chains
chk "9 drop: an empty list deletes nothing" "" "$(cat "$T/ipt-calls")"

# 10. ufw_reload, ufw_pin_enabled and ufw_repair_lock.
cat >"$STUBS/ufw" <<'EOF'
#!/usr/bin/env bash
cat "$T/ufw-out"
exit "$(cat "$T/ufw-rc")"
EOF
chmod +x "$STUBS/ufw"
# shellcheck disable=SC2034 # the library reads it
UFW_BIN="$STUBS/ufw"
UFW_CONF="$T/ufw.conf"
reload_case() { # NAME RC OUTPUT WANT_RC WANT_CONF WANT_DUE
	echo 'ENABLED=no' >"$UFW_CONF"
	echo "$2" >"$T/ufw-rc"
	echo "$3" >"$T/ufw-out"
	ufw_reload
	chk "10 reload, $1: exit" "$4" "$?"
	chk "10 reload, $1: config" "$5" "$(cat "$UFW_CONF")"
	chk "10 reload, $1: due file" "$6" "$(if [ -e "$UFW_RELOAD_DUE" ]; then echo due; else echo none; fi)"
}
if [ -r /proc/uptime ]; then
	reload_case "fails" 1 'ERROR: problem running iptables' 1 ENABLED=yes due
	reload_case "skips" 0 'Firewall not enabled (skipping reload)' 1 ENABLED=yes due
	reload_case "works" 0 'Firewall reloaded' 0 ENABLED=no none
fi
chk "10 create leaves a reload due" due "$(: >"$T/have"; ufw_create_missing_chains >/dev/null; if [ -e "$UFW_RELOAD_DUE" ]; then echo due; fi)"
# If /run is full, the marker cannot be written, and the chain must stay visibly missing.
: >"$T/have"
: >"$T/ipt-calls"
chk "10 create without the marker: prints no chain" "" "$(UFW_RELOAD_DUE="$T/no-dir/due" ufw_create_missing_chains 2>/dev/null)"
chk "10 create without the marker: fails" 1 "$(UFW_RELOAD_DUE="$T/no-dir/due" ufw_create_missing_chains >/dev/null 2>&1; echo $?)"
chk "10 create without the marker: creates none" 0 "$(grep -c -- ' -N ' "$T/ipt-calls")"
if command -v flock >/dev/null; then
	chk "10 lock: a second holder waits in vain" busy "$( (ufw_repair_lock 1; (exec 8>&-; ufw_repair_lock 0) && echo got || echo busy) )"
	chk "10 lock: free again after the holder exits" got "$( (ufw_repair_lock 0) && echo got)"
	chk "10 lock: busy is 1" 1 "$( (ufw_repair_lock 1; (exec 8>&-; ufw_repair_lock 0; echo $?)) )"
	chk "10 lock: a file that cannot be opened is 2" 2 "$(UFW_REPAIR_LOCK="$T" ufw_repair_lock 0 2>/dev/null; echo $?)"
	chk "10 lock: a flock error is 2" 2 "$(flock() { return 71; }; ufw_repair_lock 0; echo $?)"
	chk "10 lock: only its owner can open it" 600 "$(stat -c %a "$UFW_REPAIR_LOCK" 2>/dev/null || stat -f %Lp "$UFW_REPAIR_LOCK")"
fi

# 11. the firewall role installs the healer before the rules block, whose rescue runs it.
FW="$ROLES/firewall/tasks/main.yml"
line() { grep -n -- "$1" "$FW" | head -1 | cut -d: -f1; }
chk "11 role: the healer arrives before its first use" yes \
	"$([ "$(line '^- name: Deploy ufw-heal-post-k3s.sh')" -lt "$(line '^  rescue:')" ] && echo yes)"

# 12. What Ansible does with the output of ufw-preheal.sh, with the two real tasks. The cached
# fingerprint differs from the current one, except in the case "no drift". A failed pre-heal deletes it.
yq '[.[] | select(.name == "Set ufw_drift_detected fact")]' "$FW" >"$T/drift.yml"
yq '[.[].tasks[]? | select(.name == "Fail if ufw-preheal.sh could not repair UFW on this node")]' \
	"$ROLES/../node-config.yml" >"$T/report.yml"
cat >"$T/play.yml" <<'EOF'
- hosts: localhost
  gather_facts: false
  vars:
    ufw_preheal: {stdout: "{{ out }}"}
    ufw_current_fp: {stdout: new}
    ufw_cached_fp_raw: "{{ {} if cached == 'none' else {'content': cached | b64encode} }}"
  tasks:
    - ansible.builtin.include_tasks: drift.yml
    - block:
        - ansible.builtin.include_tasks: report.yml
        - ansible.builtin.set_fact: {report: ok}
      rescue:
        - ansible.builtin.set_fact: {report: failed}
    - ansible.builtin.copy:
        content: "rules={{ ufw_drift_detected | bool }} report={{ report }}"
        dest: "{{ playbook_dir }}/result"
        mode: "0600"
EOF
preheal_case() { # NAME STDOUT CACHED WANT
	rm -f "$T/result"
	jq -n --arg out "$2" --arg cached "$3" '{out: $out, cached: $cached}' >"$T/vars.json"
	ansible-playbook -i localhost, -c local -e "@$T/vars.json" "$T/play.yml" >"$T/play.log" 2>&1
	chk "12 pre-heal, $1" "$4" "$(cat "$T/result" 2>/dev/null || tail -5 "$T/play.log")"
}
preheal_case "nothing to heal" 'NOHEAL_NEEDED (no missing chains)' old 'rules=True report=ok'
preheal_case "no drift" 'NOHEAL_NEEDED (no missing chains)' new 'rules=False report=ok'
preheal_case "the lock is busy" 'REPAIR_FAILED: LOCK_BUSY, x' none 'rules=False report=failed'
preheal_case "the lock is busy, the fingerprint is still there" 'REPAIR_FAILED: LOCK_BUSY, x' old 'rules=False report=failed'
preheal_case "the reload failed" 'REPAIR_FAILED: ufw reload, x' none 'rules=True report=failed'

echo "---- $pass passed, $fail failed ----"
[ "$fail" -eq 0 ]
