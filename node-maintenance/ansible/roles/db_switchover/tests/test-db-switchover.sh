#!/usr/bin/env bash
# Offline harness for db-switchover.sh and maintenance-state.sh. Stubs kubectl, flock, timeout, id
# and systemctl on PATH (tests/stubs) and sets KUBECONFIG=/nonexistent, so no call reaches a
# cluster. Each test gets its own temp tree, passed to the script through the DBSW_* variables.
# new_env sets DBSW_POLL_INTERVAL=0.1, so read retries and catch-up polls pause 0.1 s, not the
# production 2 s; t_poll_interval checks the 2 s, and t_catchup_deadline_in_sleep uses it.
# Needs: bash 5.0+, jq, perl, GNU timeout (`timeout` or `gtimeout`). Run as a normal user: the
# permission tests (unwritable and mode-0000 directories) mean nothing as root.
# Run: bash node-maintenance/ansible/roles/db_switchover/tests/test-db-switchover.sh
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../files/db-switchover.sh"
MS="$HERE/../files/maintenance-state.sh"
FIX="$HERE/fixtures"
STUBS="$HERE/stubs"

if [ "${BASH_VERSINFO[0]:-0}" -lt 5 ]; then
  echo "the harness needs bash 5.0 or later, not ${BASH_VERSION:-unknown}" >&2
  exit 1
fi
if [[ $EUID -eq 0 ]]; then
  echo "run as a non-root user: root ignores the file modes the permission tests set" >&2
  exit 1
fi
REAL_PERL="$(command -v perl)" || {
  echo "perl is required" >&2
  exit 1
}
STUB_REAL_TIMEOUT="$(command -v timeout || command -v gtimeout)" || {
  echo "GNU timeout (timeout or gtimeout) is required" >&2
  exit 1
}
if ! "$STUB_REAL_TIMEOUT" --version >/dev/null 2>&1; then
  echo "$STUB_REAL_TIMEOUT is not GNU timeout" >&2
  exit 1
fi
command -v jq >/dev/null || {
  echo "jq is required" >&2
  exit 1
}

# Physical path: the flock stub logs the path the fd resolves to (/private/var on macOS).
if ! tmp_root="$(mktemp -d)"; then
  echo "mktemp -d failed" >&2
  exit 1
fi
if ! ROOT="$(cd -P "$tmp_root" && pwd)" || [[ -z $ROOT || $ROOT == / ]]; then
  echo "cannot resolve the physical path of $tmp_root" >&2
  rm -rf "$tmp_root"
  exit 1
fi
HOLDERS=()
cleanup() {
  local p
  # HOLDERS keeps only unreaped children, so no PID here can belong to another process.
  for p in "${HOLDERS[@]}"; do kill "$p" 2>/dev/null; done
  chmod -R u+rwx "$ROOT" 2>/dev/null
  rm -rf "$ROOT"
}
trap cleanup EXIT

mkdir -p "$ROOT/bin"
# macOS shim: the script targets Linux and reads marker mtimes with GNU `stat -c %Y`.
if ! stat -c %Y / >/dev/null 2>&1; then
  cat >"$ROOT/bin/stat" <<'EOF'
#!/usr/bin/env bash
args=()
while (($#)); do
  case $1 in
    -c)
      if [[ $2 != %Y ]]; then
        echo "stat shim: unsupported format $2" >&2
        exit 1
      fi
      args+=(-f %m)
      shift 2
      ;;
    *)
      args+=("$1")
      shift
      ;;
  esac
done
exec /usr/bin/stat "${args[@]}"
EOF
  chmod +x "$ROOT/bin/stat"
fi

# Copies of the script's read commands. The fakes and changes() compare against these copies, so
# a read that the script changes fails the harness until the copy changes too.
# shellcheck disable=SC2016 # shell text that runs inside the pod
H_IN_POD='MYSQL_PWD=$(<"$1") || exit 1; export MYSQL_PWD; shift; exec mysql "$@"'
# shellcheck disable=SC2016
H_ORC_WRAP='ORCHESTRATOR_AUTH_USER=orchestrator; ORCHESTRATOR_AUTH_PASSWORD=$(<"/etc/orchestrator/orchestrator-users-secret/orchestrator") || exit 1; export ORCHESTRATOR_AUTH_USER ORCHESTRATOR_AUTH_PASSWORD; exec orchestrator-client "$@"'
# shellcheck disable=SC2016
H_CURL_WRAP='p=$(<"/etc/orchestrator/orchestrator-users-secret/orchestrator") || exit 1; exec curl -s --fail -w "\n%{http_code}" -u "orchestrator:$p" "http://127.0.0.1:3000$1"'
# shellcheck disable=SC2089 # the quotes belong to the SQL text
H_STATE_SQL="SELECT @@read_only, @@super_read_only, IFNULL((SELECT IF(HOST = '', '?', HOST) FROM performance_schema.replication_connection_configuration WHERE CHANNEL_NAME = ''), '-'), IFNULL((SELECT SERVICE_STATE FROM performance_schema.replication_connection_status WHERE CHANNEL_NAME = ''), '-'), IFNULL((SELECT SERVICE_STATE FROM performance_schema.replication_applier_status WHERE CHANNEL_NAME = ''), '-'), IFNULL(NULLIF(REPLACE(@@gtid_executed, CHAR(10), ''), ''), '-'), (SELECT COUNT(*) FROM performance_schema.replication_connection_configuration WHERE CHANNEL_NAME <> ''), IFNULL(NULLIF(REPLACE((SELECT LAST_ERROR_MESSAGE FROM performance_schema.replication_connection_status WHERE CHANNEL_NAME = ''), CHAR(9), ' '), ''), '-')"
# Every read a snapshot may make, quoted as the stub kubectl logs it in kubectl.argv, with the
# pod number replaced by N.
READS_ALLOW="$ROOT/reads.allow"
qline() {
  printf '%q ' "$@"
  printf '\n'
}
{
  qline -n databases get pods -o json
  qline get nodes -o json
  for p in /api/raft-health /api/raft-leader /api/raft-state /api/cluster/alias/main-mysql.databases \
    /api/audit-recovery/alias/main-mysql.databases /api/blocked-recoveries; do
    qline -n databases exec main-mysql-orc-N -c orchestrator -- bash -c "$H_CURL_WRAP" orc "$p"
  done
  qline -n databases exec main-mysql-orc-N -c orchestrator -- bash -c "$H_ORC_WRAP" orc -c which-cluster-master \
    -i main-mysql-mysql-0.main-mysql-mysql.databases:3306
  qline -n databases exec main-mysql-haproxy-N -c haproxy -- sed -n '/backend mysql-replicas/,/backend mysql-x/p' \
    /etc/haproxy/mysql/haproxy.cfg
  qline -n databases exec main-mysql-mysql-N -c mysql -- bash -c "$H_IN_POD" in-pod /etc/mysql/mysql-users-secret/root \
    -uroot -N -B -e "$H_STATE_SQL"
} >"$READS_ALLOW"

STUB_REAL_PERL=$REAL_PERL
STUB_REAL_SLEEP="$(command -v sleep)"
STUB_STATE_SQL=$H_STATE_SQL
# shellcheck disable=SC2090 # the fake mysql compares the exported text, quotes included
export PATH="$STUBS:$ROOT/bin:$PATH" KUBECONFIG=/nonexistent STUB_REAL_TIMEOUT STUB_REAL_PERL STUB_REAL_SLEEP \
  STUB_STATE_SQL
for c in kubectl flock timeout id systemctl; do
  if [[ "$(command -v "$c")" != "$STUBS/$c" ]]; then
    echo "stub $c is not first on PATH; refusing to run" >&2
    exit 1
  fi
done

pass=0 fail=0
FAILED=()
ok() {
  pass=$((pass + 1))
  echo "PASS: $1"
}
bad() {
  fail=$((fail + 1))
  FAILED+=("$1")
  echo "FAIL: $1"
}
chk() { if [[ $2 == "$3" ]]; then ok "$1"; else bad "$1 (want=[$2] got=[$3])"; fi; }
# chk_true NAME CMD...: passes if CMD exits 0.
chk_true() {
  local name=$1
  shift
  if "$@"; then ok "$name"; else bad "$name"; fi
}

now() { date +%s; }
set_mtime() { # EPOCH FILE...
  # shellcheck disable=SC2016 # Perl code
  "$REAL_PERL" -e '$t = shift; utime($t, $t, @ARGV) == @ARGV or die "utime: $!\n"' "$@"
}

# new_env: a fresh temp tree and the default stub state for one test.
new_env() {
  T="$(mktemp -d "$ROOT/t.XXXXXX")"
  mkdir -p "$T/log/runs" "$T/log/results" "$T/state/db-switchover-stop" "$T/metric" "$T/k"
  MARK="$T/state/db-switchover-stop"
  METRIC="$T/metric/node_maintenance_db_switchover_stop.prom"
  export DBSW_LOG_DIR="$T/log" DBSW_STATE_DIR="$T/state" DBSW_METRIC_FILE="$METRIC"
  export DBSW_LOCK_FILE="$T/node-maintenance.lock" NM_RUN_ID=run-A
  export STUB_LOG="$T/stub.log" STUB_K="$T/k" STUB_UID=0 STUB_PHASE1=inactive STUB_PHASE2=inactive
  unset DBSW_LOCK_HELD DBSW_DEADLINE_AT DBSW_CATCHUP_WAIT DBSW_MOVE_HEADROOM STUB_FLOCK_MODE \
    STUB_FLOCK_PRE STUB_FLOCK_STATUS
  export DBSW_POLL_INTERVAL=0.1
  FS_BEFORE=''
  : >"$STUB_LOG"
  # The default snapshot: spike S2's "before" capture, every term holds, and the writer
  # main-mysql-mysql-0 runs on worker-node-2 ($W).
  cp "$FIX/pods.json" "$T/k/pods.out"
  cp "$FIX/nodes.json" "$T/k/nodes.out"
  cp "$FIX/orc-raft-health.json" "$T/k/orc-raft-health.out"
  cp "$FIX/orc-raft-leader.json" "$T/k/orc-raft-leader.out"
  cp "$FIX/orc-raft-state.json" "$T/k/orc-raft-state.out"
  cp "$FIX/orc-master.txt" "$T/k/orc-master.out"
  cp "$FIX/orc-cluster.json" "$T/k/orc-cluster.out"
  cp "$FIX/orc-audit.json" "$T/k/orc-audit.out"
  cp "$FIX/orc-blocked.json" "$T/k/orc-blocked.out"
  cp "$FIX/hap0.txt" "$T/k/hap0.out"
  cp "$FIX/hap1.txt" "$T/k/hap1.out"
  cp "$FIX/sql-writer.tsv" "$T/k/sql0.out"
  cp "$FIX/sql-replica-of-0.tsv" "$T/k/sql1.out"
  mkdir -p "$T/k/pod/etc/mysql/mysql-users-secret" "$T/k/pod/etc/orchestrator/orchestrator-users-secret"
  export STUB_MYSQL_PW=$MYSQL_PW STUB_ORC_PW=$ORC_PW
  printf '%s\n' "$MYSQL_PW" >"$T/k/pod/etc/mysql/mysql-users-secret/root"
  printf '%s\n' "$ORC_PW" >"$T/k/pod/etc/orchestrator/orchestrator-users-secret/orchestrator"
}

# The pod's secret files hold these; no test output may.
MYSQL_PW='fixture-mysql-pw-Q7x2v'
ORC_PW='fixture-orc-pw-K9m4t'
W=worker-node-2
FQ1=main-mysql-mysql-1.main-mysql-mysql.databases
# Dispatch check 8 reads the pod list once before the first snapshot; report does not.
POD_OFFSET=1

# fx KEY [POLL]: the stub file prefix for KEY's answer in snapshot POLL, or its default answer.
fx() {
  local n=${2:-}
  if [[ -z $n ]]; then
    printf '%s' "$T/k/$1"
    return 0
  fi
  if [[ $1 == pods ]]; then n=$((n + POD_OFFSET)); fi
  printf '%s' "$T/k/$1.$n"
}
# jq_fx KEY POLL PROGRAM [JQ-ARGS...]: KEY's answer in snapshot POLL ("" = its default answer)
# becomes PROGRAM applied to KEY's default answer.
jq_fx() {
  local key=$1 poll=$2 prog=$3
  shift 3
  jq "$@" "$prog" "$T/k/$key.out" >"$T/k/jq.tmp" && mv "$T/k/jq.tmp" "$(fx "$key" "$poll").out"
}
# fix_fx KEY POLL FIXTURE: KEY's answer in POLL is a fixture file.
fix_fx() { cp "$FIX/$3" "$(fx "$1" "$2").out"; }
# sql_fx N POLL FIELD=VALUE...: pod N's SQL row in POLL, from its default row. Fields: ro, sro,
# src, io, sql (the applier), nch (the named channels).
sql_fx() {
  local n=$1 poll=$2 kv f
  local -a row
  shift 2
  IFS=$'\t' read -r -a row <"$T/k/sql$n.out"
  for kv in "$@"; do
    case ${kv%%=*} in
    ro) f=0 ;;
    sro) f=1 ;;
    src) f=2 ;;
    io) f=3 ;;
    sql) f=4 ;;
    nch) f=6 ;;
    esac
    row[f]=${kv#*=}
  done
  (
    IFS=$'\t'
    printf '%s\n' "${row[*]}"
  ) >"$(fx "sql$n" "$poll").out"
}
# shellcheck disable=SC2016 # jq programs, not shell
cordon() { jq_fx nodes "${2:-}" '(.items[] | select(.metadata.name == $n) | .spec.unschedulable) = true' --arg n "$1"; }
# shellcheck disable=SC2016 # jq programs, not shell
pod_set() { # POLL POD JQ-UPDATE: one pod in the pod list
  jq_fx pods "$1" '(.items[] | select(.metadata.name == $p)) |= ('"$3"')' --arg p "$2"
}
# shellcheck disable=SC2016 # jq programs, not shell
orc_inst() { # POLL FQDN JQ-UPDATE: one instance in the orchestrator cluster
  jq_fx orc-cluster "$1" '(.[] | select(.Key.Hostname == $h)) |= ('"$3"')' --arg h "$2"
}
lag() { orc_inst "$1" "$FQ1" ".SecondsBehindMaster = {\"Int64\": $2, \"Valid\": true}"; }
# use_refreshed POLL: spike S2's state after the takeover and the HAProxy refresh: the writer
# main-mysql-mysql-1 on worker-node, the replica main-mysql-mysql-0 on worker-node-2.
use_refreshed() {
  fix_fx pods "$1" pods-refreshed.json
  fix_fx orc-master "$1" orc-master-refreshed.txt
  fix_fx orc-cluster "$1" orc-cluster-refreshed.json
  fix_fx hap0 "$1" hap0-refreshed.txt
  fix_fx hap1 "$1" hap1-refreshed.txt
  fix_fx sql0 "$1" sql-replica-of-1.tsv
  fix_fx sql1 "$1" sql-writer.tsv
}
snapshots() { count '^kubectl get nodes -o json$' "$STUB_LOG"; }
# fs_state: the names and checksums of the markers and the results files.
fs_state() { find "$MARK" "$T/log/results" -mindepth 1 -print -type f -exec cksum {} + 2>/dev/null | sort; }
# changes: kubectl calls that are not exactly a snapshot read, a takeover tried inside a pod, and
# 1 more if the last run_sw changed a marker or a results file.
changes() {
  local n=0
  if [[ -f $T/k/kubectl.argv ]]; then
    n=$(sed -E 's/^(-n databases exec main-mysql-(orc|mysql|haproxy))-[0-9]+ /\1-N /' "$T/k/kubectl.argv" |
      grep -cvxF -f "$READS_ALLOW")
  fi
  n=$((n + $(count 'takeover' "$T/k/pod-argv")))
  if [[ $(fs_state) != "$FS_BEFORE" ]]; then n=$((n + 1)); fi
  echo "$n"
}
field() { sed -n "s/.* $1=\([^ ]*\) .*/\1/p" "$T/out"; }
# The move passed steps 5.1-5.3 and stopped at the batch-2 placeholder before step 5.4.
expect_move_ready() { # NAME
  if [[ $RC == 2 && ! -s $T/out ]] && grep -qF 'not implemented: step 5.4' "$T/err"; then
    ok "$1"
  else
    bad "$1: want the move to reach step 5.4; $(show)"
  fi
}

# run_sw ARGS...: runs db-switchover.sh; sets RC, ELAPSED and END_US (its end, in microseconds),
# stdout in $T/out, stderr in $T/err.
run_sw() {
  local t0
  FS_BEFORE=$(fs_state)
  t0=$(now)
  "$SCRIPT" "$@" >"$T/out" 2>"$T/err"
  RC=$?
  END_US=$(now_us)
  ELAPSED=$(($(now) - t0))
}
run_ms() {
  "$MS" >"$T/out" 2>"$T/err"
  RC=$?
}

RESULT_RE='^result=(moved|no-op|skip|stop) run=[A-Za-z0-9][A-Za-z0-9._-]* db=(mysql|postgres) worker=[^ ]* from=[^ ]* to=[^ ]* step=[a-z0-9-]+ reason_code=[a-z-]+ reason="[^"]*"$'
STEP_RE='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z run=[^ ]+ worker=[^ ]* db=[a-z]* step=[a-z0-9-]+ (decision=(no-op|move|wait|skip|stop) reason|note)="[^"]*"$'

# result_is RC RESULT CODE: exit status, exactly one valid result line, its result and reason_code.
result_is() {
  local line
  [[ $RC == "$1" ]] || return 1
  [[ $(wc -l <"$T/out" | tr -d ' ') == 1 ]] || return 1
  line=$(<"$T/out")
  [[ $line =~ $RESULT_RE ]] || return 1
  [[ $line == "result=$2 "* && $line == *" reason_code=$3 "* ]]
}
show() { printf 'rc=%s out=[%s] err=[%s]' "$RC" "$(cat "$T/out")" "$(tr '\n' '|' <"$T/err" | cut -c1-400)"; }
expect_result() { # NAME RC RESULT CODE
  if result_is "$2" "$3" "$4"; then ok "$1"; else bad "$1: want $2 $3 $4; $(show)"; fi
}
expect_refusal() { # NAME RC STDERR-SUBSTRING: exit RC, empty stdout, stderr names the reason
  if [[ $RC == "$2" && ! -s $T/out ]] && grep -qF -- "$3" "$T/err"; then
    ok "$1"
  else
    bad "$1: want $2 with stderr '$3'; $(show)"
  fi
}
# The script passed dispatch: it reached a command body that is not built yet, or the body
# printed a result line from a step after dispatch.
expect_proceeds() { # NAME
  local line=''
  if [[ $RC == 2 && ! -s $T/out ]] && grep -qF 'not implemented' "$T/err"; then
    ok "$1"
    return 0
  fi
  if [[ -s $T/out ]]; then line=$(<"$T/out"); fi
  if [[ $(wc -l <"$T/out" | tr -d ' ') == 1 && $line =~ $RESULT_RE && $line != *" step=dispatch"* ]]; then
    ok "$1"
  else
    bad "$1: want dispatch to pass; $(show)"
  fi
}

count() { # PATTERN FILE: lines matching the extended regex
  if [[ -f $2 ]]; then grep -cE -- "$1" "$2"; else echo 0; fi
}
kcalls() { count '^kubectl' "$STUB_LOG"; }
mlock_calls() { count "^flock -E 75 -w [0-9]+ [0-9]+ @${DBSW_LOCK_FILE//./\\.}$" "$STUB_LOG"; }
metric_lock_calls() { count '^flock -w 10 [0-9]+ @' "$STUB_LOG"; }
metric() { # NAME: value from the metric file, or "absent"
  if [[ -f $METRIC ]]; then
    awk -v n="node_maintenance_db_switchover_stop_$1" '$1 == n { print $2; f = 1 } END { if (!f) print "absent" }' "$METRIC"
  else
    echo absent
  fi
}
write_metric() { # ACTIVE SINCE
  printf 'node_maintenance_db_switchover_stop_active %s\nnode_maintenance_db_switchover_stop_since_seconds %s\n' "$1" "$2" >"$METRIC"
}

# hold_lock FILE SECONDS [SH]: a background process takes a real lock on FILE, holds it SECONDS,
# runs SH while it still holds it, then exits. Returns once the lock is held.
hold_lock() {
  local ready="$T/held.$RANDOM"
  # shellcheck disable=SC2016 # Perl code
  "$REAL_PERL" -MFcntl=:flock -e '
    open(my $f, ">>", $ARGV[0]) or die "hold: $!\n";
    flock($f, LOCK_EX) or die "hold: $!\n";
    open(my $r, ">", $ARGV[1]) or die; close $r;
    sleep $ARGV[2];
    system("/bin/sh", "-c", $ARGV[3]) if length $ARGV[3];
  ' "$1" "$ready" "$2" "${3:-}" &
  HOLDER=$!
  HOLDERS+=("$HOLDER")
  for _ in $(seq 1 50); do
    if [[ -e $ready ]]; then return 0; fi
    sleep 0.1
  done
  echo "hold_lock: lock not taken" >&2
  return 1
}
reap_holder() {
  local p kept=()
  wait "$HOLDER" 2>/dev/null
  for p in "${HOLDERS[@]}"; do
    if [[ $p != "$HOLDER" ]]; then kept+=("$p"); fi
  done
  HOLDERS=("${kept[@]}")
}
stop_holder() {
  kill "$HOLDER" 2>/dev/null
  reap_holder
}
# lock_probe FILE: prints free, held (another open file holds the lock) or error.
lock_probe() {
  # shellcheck disable=SC2016 # Perl code
  "$REAL_PERL" -MFcntl=:flock -MErrno=EWOULDBLOCK -e '
    open(my $f, ">>", $ARGV[0]) or do { print "error"; exit };
    if (flock($f, LOCK_EX | LOCK_NB)) { print "free" }
    elsif ($!{EWOULDBLOCK}) { print "held" }
    else { print "error" }' "$1"
}
lock_free() { [[ $(lock_probe "$1") == free ]]; }
lock_held() { [[ $(lock_probe "$1") == held ]]; }

DB_CMDS=("mysql-move worker-node" "mysql-check worker-node" "pg-ready worker-node" "pg-wait worker-node" "pg-check worker-node")

# ---------------------------------------------------------------- usage and IDs (check 1)

t_usage() {
  local args
  for args in "" "frobnicate" "mysql-move" "mysql-move a b" "pg-wait w --after main-postgres-1" "pg-wait w --before" "report extra" "publish-metric x" "clear-stop" "mysql-check ''" "mysql-check 'a b'" "mysql-check Bad_Node" "pg-check 'w\"x'"; do
    new_env
    # shellcheck disable=SC2086 # word splitting builds the argv on purpose
    eval run_sw $args
    expect_refusal "usage: '$args' refused" 2 "usage"
    chk "usage: '$args' no stub call" 0 "$(count . "$STUB_LOG")"
  done
}

t_bad_run_id() {
  local c id
  for id in "../x" "-x" "a b" ""; do
    for c in "mysql-move worker-node" "mysql-check worker-node" "report" "publish-metric" "clear-stop run-B"; do
      new_env
      if [[ -z $id ]]; then id=$(printf 'a%.0s' $(seq 1 65)); fi
      # shellcheck disable=SC2086
      NM_RUN_ID=$id run_sw $c
      expect_refusal "bad_run_id: '$id' $c" 2 "NM_RUN_ID"
    done
  done
}

t_clear_stop_bad_arg() {
  new_env
  touch "$MARK/run-A"
  run_sw clear-stop ../x
  expect_refusal "clear_stop_bad_arg: ../x refused" 2 "usage"
  chk_true "clear_stop_bad_arg: marker kept" test -e "$MARK/run-A"
  chk "clear_stop_bad_arg: no flock" 0 "$(count '^flock' "$STUB_LOG")"
}

t_pg_wait_bad_before() {
  new_env
  run_sw pg-wait worker-node --before nonsense
  expect_refusal "pg_wait_bad_before: syntax refused" 2 "usage"
  chk "pg_wait_bad_before: syntax, no kubectl" 0 "$(kcalls)"
  new_env
  run_sw pg-wait worker-node --before main-postgres-99
  expect_proceeds "pg_wait_bad_before: main-postgres-99 passes the syntax check"
}

t_pg_wait_bad_before_same_run_marker() {
  new_env
  touch "$MARK/run-A"
  run_sw pg-wait worker-node --before main-postgres-99
  expect_result "pg_wait_bad_before_same_run_marker" 20 stop marker-present
  chk "pg_wait_bad_before_same_run_marker: 0 kubectl" 0 "$(kcalls)"
}

t_env_validation() {
  local v
  new_env
  DBSW_CATCHUP_WAIT=08 run_sw mysql-check worker-node
  expect_proceeds "env_validation: DBSW_CATCHUP_WAIT=08 accepted"
  chk_true "env_validation: DBSW_CATCHUP_WAIT=08 normalized to 8" grep -q ' catchup_wait=8 ' "$T/err"
  new_env
  DBSW_DEADLINE_AT=08 run_sw mysql-check worker-node
  expect_result "env_validation: DBSW_DEADLINE_AT=08 is an expired deadline" 10 skip deadline
  chk_true "env_validation: 08 refused by check 5" grep -q ' step=dispatch-deadline ' "$T/out"
  chk_true "env_validation: DBSW_DEADLINE_AT=08 normalized to 8" grep -q ' deadline_at=8 ' "$T/err"
  for v in DBSW_DEADLINE_AT=abc DBSW_DEADLINE_AT=-5 DBSW_CATCHUP_WAIT=1.5 DBSW_MOVE_HEADROOM=x DBSW_LOCK_HELD=yes; do
    new_env
    env "$v" "$SCRIPT" mysql-check worker-node >"$T/out" 2>"$T/err"
    RC=$?
    expect_refusal "env_validation: $v refused" 2 "${v%%=*}"
  done
}

# ---------------------------------------------------------------- root (check 2)

t_not_root_refused() {
  local c held
  for held in "" 1; do
    for c in "${DB_CMDS[@]}" "clear-stop run-B" "report" "publish-metric"; do
      new_env
      export STUB_UID=1000
      if [[ -n $held ]]; then export DBSW_LOCK_HELD=1; fi
      # shellcheck disable=SC2086
      run_sw $c
      expect_refusal "not_root_refused: $c (lock_held=${held:-unset})" 2 "root"
      chk "not_root_refused: $c no kubectl or flock" 0 "$(count '^(kubectl|flock)' "$STUB_LOG")"
    done
  done
}

t_not_root_with_same_run_marker() {
  new_env
  export STUB_UID=1000
  touch "$MARK/run-A"
  run_sw mysql-check worker-node
  expect_refusal "not_root_with_same_run_marker: 2" 2 "root"
  chk "not_root_with_same_run_marker: no metric write" absent "$(metric active)"
}

# ---------------------------------------------------------------- marker (check 3), log (check 4)

t_log_unwritable() {
  local c held
  for c in "mysql-move worker-node" "mysql-check worker-node"; do
    for held in "" 1; do
      new_env
      if [[ -n $held ]]; then export DBSW_LOCK_HELD=1; fi
      chmod 0500 "$T/log/runs"
      # shellcheck disable=SC2086
      run_sw $c
      expect_result "log_unwritable: $c (lock_held=${held:-unset})" 10 skip log-unwritable
      chk "log_unwritable: $c 0 kubectl" 0 "$(kcalls)"
      chk "log_unwritable: $c no maintenance lock" 0 "$(mlock_calls)"
    done
  done
}

t_marker_outranks_log() {
  new_env
  touch "$MARK/run-A"
  chmod 0500 "$T/log/runs"
  run_sw mysql-move worker-node
  expect_result "marker_outranks_log" 20 stop marker-present
}

t_marker_same_run_blocks() {
  local c
  for c in "${DB_CMDS[@]}" "pg-wait worker-node --before main-postgres-11"; do
    new_env
    touch "$MARK/run-A"
    set_mtime 1764400000 "$MARK/run-A"
    write_metric 0 0
    # shellcheck disable=SC2086
    run_sw $c
    expect_result "marker_same_run_blocks: $c" 20 stop marker-present
    chk "marker_same_run_blocks: $c 0 kubectl" 0 "$(kcalls)"
    chk "marker_same_run_blocks: $c metric active" 1 "$(metric active)"
    chk "marker_same_run_blocks: $c metric since" 1764400000 "$(metric since_seconds)"
    case $c in
    pg-*) chk "marker_same_run_blocks: $c db=postgres" postgres "$(sed -n 's/.* db=\([^ ]*\) .*/\1/p' "$T/out")" ;;
    *) chk "marker_same_run_blocks: $c db=mysql" mysql "$(sed -n 's/.* db=\([^ ]*\) .*/\1/p' "$T/out")" ;;
    esac
  done
  new_env
  export DBSW_LOCK_HELD=1
  touch "$MARK/run-A"
  run_sw mysql-move worker-node
  expect_result "marker_same_run_blocks: mysql-move under DBSW_LOCK_HELD" 20 stop marker-present
  new_env
  touch "$MARK/run-A"
  set_mtime 1764400000 "$MARK/run-A"
  run_sw report
  chk "marker_same_run_blocks: report exits 0" 0 "$RC"
  chk_true "marker_same_run_blocks: report lists the marker" grep -qx 'marker run=run-A mtime=1764400000' "$T/out"
}

t_marker_dir_unlistable() {
  local c
  for c in "${DB_CMDS[@]}"; do
    new_env
    chmod 0000 "$MARK"
    # shellcheck disable=SC2086
    run_sw $c
    expect_result "marker_dir_unlistable: $c" 20 stop marker-unreadable
    chk "marker_dir_unlistable: $c 0 kubectl" 0 "$(kcalls)"
    chk "marker_dir_unlistable: $c metric active" 1 "$(metric active)"
    chk "marker_dir_unlistable: $c metric since" 0 "$(metric since_seconds)"
  done
  new_env
  chmod 0000 "$MARK"
  run_sw report
  chk "marker_dir_unlistable: report exits 3" 3 "$RC"
  chk_true "marker_dir_unlistable: report says cannot-read" grep -qx 'markers: cannot-read' "$T/out"
}

t_marker_dir_missing() {
  new_env
  rmdir "$MARK"
  run_sw mysql-check worker-node
  expect_result "marker_dir_missing: cannot list" 20 stop marker-unreadable
  chk "marker_dir_missing: metric active" 1 "$(metric active)"
}

t_marker_tmp_ignored() {
  new_env
  touch "$MARK/.tmp-x" "$MARK/.tmp"$'\n'"x"
  export DBSW_LOCK_HELD=1
  run_sw mysql-move worker-node
  expect_proceeds "marker_tmp_ignored: mysql-move proceeds"
  chk "marker_tmp_ignored: metric 0" 0 "$(metric active)"
  chk "marker_tmp_ignored: since 0" 0 "$(metric since_seconds)"
}

t_marker_other_run_logged() {
  new_env
  touch "$MARK/run-B"
  run_sw mysql-check worker-node
  expect_proceeds "marker_other_run_logged: proceeds"
  chk_true "marker_other_run_logged: log names run-B" grep -q 'unresolved stop from run run-B' "$T/log/runs/run-A.log"
  chk "marker_other_run_logged: metric 1" 1 "$(metric active)"
  chk_true "marker_other_run_logged: marker kept" test -e "$MARK/run-B"
}

# ---------------------------------------------------------------- deadline (check 5) and reads

t_deadline_expired_at_start() {
  new_env
  export DBSW_DEADLINE_AT=$(($(now) - 5))
  run_sw mysql-move worker-node
  expect_result "deadline_expired_at_start: mysql-move" 10 skip deadline
  chk "deadline_expired_at_start: no maintenance lock" 0 "$(mlock_calls)"
  chk "deadline_expired_at_start: 0 kubectl" 0 "$(kcalls)"
  new_env
  export DBSW_DEADLINE_AT=$(($(now) - 5))
  run_sw pg-check worker-node
  expect_result "deadline_expired_at_start: pg-check" 10 skip deadline
  chk_true "deadline_expired_at_start: check 5 refused, not the read helper" grep -q ' step=dispatch-deadline ' "$T/out"
  chk "deadline_expired_at_start: pg-check 0 kubectl" 0 "$(kcalls)"
  new_env
  export DBSW_DEADLINE_AT=$(($(now) - 5))
  run_sw report
  chk "deadline_expired_at_start: report exits 3" 3 "$RC"
}

t_read_uses_remaining_deadline() {
  local n
  new_env
  touch "$T/k/pods.stall"
  export DBSW_DEADLINE_AT=$(($(now) + 2))
  run_sw mysql-check worker-node
  expect_result "read_uses_remaining_deadline: deadline, not cannot-read" 10 skip deadline
  # timeout sends TERM at the deadline and KILL 5 s later; 0.5 s covers the exit.
  chk_true "read_uses_remaining_deadline: ended within 5 s of the deadline, 0.5 s tolerance" \
    test "$END_US" -le $(((DBSW_DEADLINE_AT + 5) * 1000000 + 500000))
  n=$(sed -n 's/^timeout --foreground -k 5 \([0-9.]*\) kubectl .*/\1/p' "$STUB_LOG" | head -n1)
  chk_true "read_uses_remaining_deadline: timeout bound ${n:-none} <= 2" awk -v n="${n:-99}" 'BEGIN { exit !(n > 0 && n <= 2) }'
  chk "read_uses_remaining_deadline: no retry after the deadline" 1 "$(kcalls)"
}

# pg-check: its body is Task 2, so kubectl counts here see only the check-8 reads.
t_worker_read_retry() {
  new_env
  printf '1\n' >"$T/k/pods.1.rc"
  echo "Unable to connect to the server" >"$T/k/pods.1.err"
  run_sw pg-check worker-node
  expect_proceeds "worker_read_retry: proceeds after one failed read"
  chk "worker_read_retry: 2 kubectl calls" 2 "$(kcalls)"
  chk_true "worker_read_retry: failure logged with stderr" grep -q 'Unable to connect' "$T/log/runs/run-A.log"
  new_env
  printf '{"items":[1]}\n' >"$T/k/pods.1.out"
  run_sw pg-check worker-node
  expect_proceeds "worker_read_retry: a malformed first reply is retried"
  chk "worker_read_retry: malformed reply, 2 kubectl calls" 2 "$(kcalls)"
  # A multiline nodeName holding the worker would admit immich-vm; the fixture refuses it.
  new_env
  jq '.items |= map(if .metadata.name == "main-mysql-mysql-1" then .spec.nodeName = "junk\nimmich-vm" else . end)' "$FIX/pods.json" >"$T/k/pods.1.out"
  run_sw pg-check immich-vm
  expect_refusal "worker_read_retry: a multiline nodeName is retried, then the fixture refuses" 2 "unknown worker"
  chk "worker_read_retry: multiline nodeName, 2 kubectl calls" 2 "$(kcalls)"
  # A numeric component label would hide the only database pod on worker-node; the fixture admits it.
  new_env
  jq '.items |= map(select(.metadata.name != "main-postgres-12") | if .metadata.name == "main-mysql-mysql-1" then .metadata.labels["app.kubernetes.io/component"] = 5 else . end)' "$FIX/pods.json" >"$T/k/pods.1.out"
  run_sw pg-check worker-node
  expect_proceeds "worker_read_retry: a non-string label is retried, then the fixture admits"
  chk "worker_read_retry: non-string label, 2 kubectl calls" 2 "$(kcalls)"
  # Bash would drop the NUL and read immich-vm; the fixture refuses that worker.
  new_env
  jq '.items |= map(if .metadata.name == "main-mysql-mysql-1" then .spec.nodeName = "immich-QQvm" else . end)' "$FIX/pods.json" |
    "$REAL_PERL" -pe 's/QQ/\0/' >"$T/k/pods.1.out"
  run_sw pg-check immich-vm
  expect_refusal "worker_read_retry: a reply with a NUL byte is retried, then the fixture refuses" 2 "unknown worker"
  chk "worker_read_retry: NUL byte, 2 kubectl calls" 2 "$(kcalls)"
  # A second document would make the membership query answer twice; its last answer refuses.
  new_env
  {
    cat "$FIX/pods.json"
    printf '{"items":[]}\n'
  } >"$T/k/pods.1.out"
  run_sw pg-check worker-node
  expect_proceeds "worker_read_retry: a two-document reply is retried, then the fixture admits"
  chk "worker_read_retry: two documents, 2 kubectl calls" 2 "$(kcalls)"
}

# A Pending replica (empty nodeName) leaves the pod list valid, so the catch-up loop can see it.
t_pending_replica() {
  new_env
  jq '.items |= map(if .metadata.name == "main-mysql-mysql-1" then .spec.nodeName = "" else . end)' "$FIX/pods.json" >"$T/k/pods.out"
  run_sw mysql-check "$W"
  expect_proceeds "pending_replica: dispatch reaches the body"
  chk "pending_replica: one pod-list read at dispatch, one in the snapshot, no retry" 2 "$(count '^kubectl -n databases get pods' "$STUB_LOG")"
}

t_worker_read_fails() {
  new_env
  printf '1\n' >"$T/k/pods.rc"
  rm "$T/k/pods.out"
  run_sw mysql-check worker-node
  expect_result "worker_read_fails: cannot-read" 10 skip cannot-read
  chk "worker_read_fails: 3 attempts" 3 "$(kcalls)"
  local -a at
  mapfile -t at < <(sed -n 's/.*attempt [0-9] of .* started_at=\([0-9]*\) failed.*/\1/p' "$T/log/runs/run-A.log")
  chk "worker_read_fails: 3 attempt times logged" 3 "${#at[@]}"
}

t_worker_read_invalid() {
  local body
  for body in 'null' '{"kind":"Status","status":"Failure"}' '{"items":{}}' 'not json'; do
    new_env
    printf '%s\n' "$body" >"$T/k/pods.out"
    run_sw pg-check worker-node
    expect_result "worker_read_invalid: '$body'" 10 skip cannot-read
  done
}

# ---------------------------------------------------------------- worker (check 8)

t_unknown_worker() {
  local w
  for w in worker-nod gmk-k3s-control-plane immich-vm; do
    new_env
    run_sw mysql-check "$w"
    expect_refusal "unknown_worker: $w" 2 "unknown worker"
    chk "unknown_worker: $w no result line" "" "$(cat "$T/out")"
  done
  for w in worker-node worker-node-2; do
    new_env
    run_sw pg-ready "$w"
    expect_proceeds "unknown_worker: $w accepted"
  done
  new_env
  jq '.items |= map(select(.metadata.name != "main-postgres-12"))' "$FIX/pods.json" >"$T/k/pods.out"
  run_sw mysql-check worker-node
  expect_proceeds "unknown_worker: a node with only a MySQL database pod is accepted"
  new_env
  jq '.items |= map(select(.metadata.name != "main-mysql-mysql-1"))' "$FIX/pods.json" >"$T/k/pods.out"
  run_sw pg-check worker-node
  expect_proceeds "unknown_worker: a node with only a Postgres instance pod is accepted"
  new_env
  jq '.items |= map(select(.metadata.name != "main-mysql-mysql-1" and .metadata.name != "main-postgres-12"))' "$FIX/pods.json" >"$T/k/pods.out"
  run_sw mysql-check worker-node
  expect_refusal "unknown_worker: a node with only HAProxy, orc and pooler pods" 2 "unknown worker"
}

# ---------------------------------------------------------------- lock (check 6)

t_lock_busy() {
  new_env
  export STUB_FLOCK_MODE=busy
  run_sw mysql-move worker-node
  expect_refusal "lock_busy: mysql-move" 2 "lock busy"
  chk "lock_busy: flock args" 1 "$(count "^flock -E 75 -w 60 [0-9]+ @${DBSW_LOCK_FILE//./\\.}$" "$STUB_LOG")"
  new_env
  touch "$MARK/run-B"
  export STUB_FLOCK_MODE=busy
  run_sw clear-stop run-B
  expect_refusal "lock_busy: clear-stop" 2 "lock busy"
  chk_true "lock_busy: clear-stop kept the marker" test -e "$MARK/run-B"
}

t_deadline_shorter_than_lock_wait() {
  local w
  new_env
  export STUB_FLOCK_MODE=busy DBSW_DEADLINE_AT=$(($(now) + 10))
  run_sw mysql-move worker-node
  expect_refusal "deadline_shorter_than_lock_wait: busy" 2 "lock busy"
  w=$(sed -n "s|^flock -E 75 -w \([0-9]*\) [0-9]* @${DBSW_LOCK_FILE}$|\1|p" "$STUB_LOG")
  chk_true "deadline_shorter_than_lock_wait: -w ${w:-none} in 8..10" test "${w:-0}" -ge 8 -a "${w:-99}" -le 10
}

t_flock_error() {
  local c
  for c in "mysql-move worker-node" "clear-stop run-B"; do
    new_env
    touch "$MARK/run-B"
    export DBSW_LOCK_FILE="$T/no-such-dir/node-maintenance.lock"
    # shellcheck disable=SC2086
    run_sw $c
    expect_refusal "flock_error: $c" 2 "lock error"
    chk "flock_error: $c flock not started" 0 "$(count '^flock -E' "$STUB_LOG")"
  done
}

t_lock_free_status_passes_through() {
  new_env
  printf '1\n' >"$T/k/pods.rc"
  rm "$T/k/pods.out"
  run_sw mysql-move worker-node
  expect_result "lock_free_status_passes_through: 10 from check 8 under the lock, not 2" 10 skip cannot-read
  chk "lock_free_status_passes_through: the lock was taken" 1 "$(mlock_calls)"
}

t_lock_error_status() {
  local c how
  for how in missing status; do
    for c in "mysql-move worker-node" "clear-stop run-B"; do
      new_env
      touch "$MARK/run-B"
      if [[ $how == missing ]]; then export STUB_FLOCK_MODE=missing; else export STUB_FLOCK_STATUS=1; fi
      # shellcheck disable=SC2086
      run_sw $c
      expect_refusal "lock_error_status: $c, flock $how" 2 "lock error"
      chk_true "lock_error_status: $c, flock $how, run-B kept" test -e "$MARK/run-B"
      chk "lock_error_status: $c, flock $how, 0 kubectl" 0 "$(kcalls)"
    done
  done
}

t_marker_appears_during_lock_wait() {
  new_env
  export STUB_FLOCK_PRE="touch '$MARK/run-A'"
  run_sw mysql-move worker-node
  expect_result "marker_appears_during_lock_wait" 20 stop marker-present
  chk "marker_appears_during_lock_wait: 0 kubectl" 0 "$(kcalls)"
  chk "marker_appears_during_lock_wait: the lock was taken" 1 "$(mlock_calls)"
}

t_check7_under_lock() {
  local pid
  new_env
  export STUB_FLOCK_MODE=busy STUB_PHASE1=active
  run_sw mysql-move worker-node
  expect_refusal "check7_under_lock: a busy lock refuses first" 2 "lock busy"
  chk "check7_under_lock: no maintenance-state read" 0 "$(count '^systemctl' "$STUB_LOG")"
  new_env
  export STUB_PHASE1=STALL DBSW_DEADLINE_AT=$(($(now) + 4))
  "$SCRIPT" mysql-move worker-node >"$T/out" 2>"$T/err" &
  pid=$!
  chk_true "check7_under_lock: the helper stalls" wait_for 10 test -e "$T/k/systemctl.stalled"
  chk_true "check7_under_lock: another process finds the lock held while the helper runs" lock_held "$DBSW_LOCK_FILE"
  wait "$pid"
  release_stalls
}

wait_for() {
  local n=$(($1 * 10))
  shift
  while ((n-- > 0)); do
    if "$@"; then return 0; fi
    sleep 0.1
  done
  return 1
}
blocked_on_lock() { grep -qxF "flock-blocked @$DBSW_LOCK_FILE" "$STUB_LOG"; }
pids_of() { awk -v k="$1" '$1 == k { print $2 }' "$T/k/stall.pids" 2>/dev/null; }
# alive ROLE: the stubs recorded at least one ROLE process, and every one is running. kill -0
# also succeeds for a zombie, so the process state must not be Z.
alive() {
  local p n=0 st
  for p in $(pids_of "$1"); do
    n=$((n + 1))
    st=$(ps -o stat= -p "$p" 2>/dev/null) || return 1
    st=${st//[[:space:]]/}
    [[ -n $st && $st != Z* ]] || return 1
  done
  ((n > 0))
}
# gone ROLE: the stubs recorded at least one ROLE process, and none is running.
gone() {
  local p n=0
  for p in $(pids_of "$1"); do
    n=$((n + 1))
    if kill -0 "$p" 2>/dev/null; then return 1; fi
  done
  ((n > 0))
}
# release_stalls: every stub stall ends by itself once the release file exists, so cleanup
# never signals a recorded PID that may already belong to another process.
release_stalls() {
  local role p
  : >"$T/k/release"
  if [[ ! -f $T/k/stall.pids ]]; then return 0; fi
  while read -r role p; do
    wait_for 3 gone_pid "$p" || echo "WARN: $role $p still runs after release" >&2
  done <"$T/k/stall.pids"
}
gone_pid() { ! kill -0 "$1" 2>/dev/null; }
has_pids() { [[ -n $(pids_of "$1") ]]; }
is_zombie() { [[ $(ps -o stat= -p "$1" 2>/dev/null) == *Z* ]]; }
now_us() { printf '%s' "${EPOCHREALTIME/[.,]/}"; }

# The parent delays waitpid so the child stays a zombie during the assertions.
t_alive_rejects_zombie() {
  local pid r
  new_env
  mkdir -p "$T/k"
  perl -e '
    my ($pids, $release) = @ARGV;
    my $c = fork() // exit 1;
    if ($c == 0) { exit 0 }
    open(my $f, ">>", $pids) or exit 1;
    print $f "zchild $c\nzparent $$\n";
    close $f;
    for (1 .. 300) { last if -e $release; select(undef, undef, undef, 0.05) }
    waitpid($c, 0);
  ' "$T/k/stall.pids" "$T/k/release" &
  pid=$!
  chk_true "alive_rejects_zombie: the parent records the child PID" wait_for 5 has_pids zchild
  chk_true "alive_rejects_zombie: the child becomes a zombie" wait_for 5 is_zombie "$(pids_of zchild)"
  chk_true "alive_rejects_zombie: the parent runs" alive zparent
  chk_true "alive_rejects_zombie: kill -0 still finds the zombie" kill -0 "$(pids_of zchild)"
  if alive zchild; then r=counted; else r=rejected; fi
  chk "alive_rejects_zombie: alive rejects the zombie" rejected "$r"
  : >"$T/k/release"
  wait "$pid"
}

t_killed_with_read_stalled() {
  local pid
  new_env
  touch "$T/k/pods.stall"
  export DBSW_DEADLINE_AT=$(($(now) + 60))
  "$SCRIPT" mysql-move worker-node >"$T/out" 2>"$T/err" &
  pid=$!
  chk_true "killed_with_read_stalled: the pod read stalls" wait_for 10 test -e "$T/k/stall.ready"
  chk_true "killed_with_read_stalled: the lock is held while the read stalls" lock_held "$DBSW_LOCK_FILE"
  kill -KILL "$pid"
  wait "$pid" 2>/dev/null
  chk "killed_with_read_stalled: the script died of SIGKILL" 137 "$?"
  chk_true "killed_with_read_stalled: the stalled read is still alive" alive cmd
  chk_true "killed_with_read_stalled: its timeout is still alive" alive timeout
  chk_true "killed_with_read_stalled: a non-blocking lock attempt succeeds at once" lock_free "$DBSW_LOCK_FILE"
  release_stalls
}

# A second same-run caller waits on the lock while the first stalls in its pod read; then the
# harness SIGKILLs the first call. If a marker exists (as step 5.5 writes it), the second call
# stops under the lock; otherwise it proceeds.
t_second_caller_waits() {
  local first second variant
  for variant in no-marker marker; do
    new_env
    touch "$T/k/pods.1.stall"
    export DBSW_DEADLINE_AT=$(($(now) + 60))
    "$SCRIPT" mysql-move worker-node >"$T/out1" 2>"$T/err1" &
    first=$!
    wait_for 10 test -e "$T/k/stall.ready"
    "$SCRIPT" mysql-move worker-node >"$T/out" 2>"$T/err" &
    second=$!
    chk_true "second_caller_waits ($variant): the second caller is blocked on the lock" wait_for 10 blocked_on_lock
    if [[ $variant == marker ]]; then touch "$MARK/run-A"; fi
    kill -KILL "$first"
    wait "$first" 2>/dev/null
    wait "$second"
    RC=$?
    if [[ $variant == marker ]]; then
      expect_result "second_caller_waits (marker): the second caller stops" 20 stop marker-present
      chk "second_caller_waits (marker): only the first call read pods" 1 "$(kcalls)"
    else
      expect_proceeds "second_caller_waits (no-marker): the second caller proceeds"
      chk "second_caller_waits (no-marker): both calls read pods; the second also in its snapshot" 3 "$(count '^kubectl -n databases get pods' "$STUB_LOG")"
    fi
    release_stalls
  done
}

# The read ignores SIGTERM and has a child that keeps stdout open. timeout must kill the read
# by the deadline + 5 s; --foreground leaves the child running.
t_read_ignores_term() {
  local pid end_us limit_us
  new_env
  printf 'ignore-term child\n' >"$T/k/pods.stall"
  export DBSW_DEADLINE_AT=$(($(now) + 2))
  "$SCRIPT" mysql-check worker-node >"$T/out" 2>"$T/err" &
  pid=$!
  chk_true "read_ignores_term: the read stalls" wait_for 10 test -e "$T/k/stall.ready"
  chk_true "read_ignores_term: the read is running" alive cmd
  chk_true "read_ignores_term: its TERM-ignoring child is running" alive child
  wait "$pid"
  RC=$?
  end_us=$(now_us)
  limit_us=$(((DBSW_DEADLINE_AT + 5) * 1000000 + 500000))
  expect_result "read_ignores_term: deadline" 10 skip deadline
  chk_true "read_ignores_term: ended by the deadline + 5 s, 0.5 s tolerance (end_us $end_us, limit_us $limit_us)" test "$end_us" -le "$limit_us"
  chk_true "read_ignores_term: timeout killed the read" wait_for 1 gone cmd
  chk_true "read_ignores_term: the child outlives the timeout (--foreground)" alive child
  release_stalls
  chk_true "read_ignores_term: cleanup ended the surviving child" gone child
}

# The script waits for the metric lock while it holds the maintenance lock: a publisher takes
# the metric lock after check 6 and before check 3 runs again. A SIGKILL at that point must
# free the maintenance lock at once.
t_killed_in_metric_wait() {
  local pid
  new_env
  export STUB_FLOCK_PRE="while [ ! -e '$T/go' ]; do sleep 0.1; done"
  "$SCRIPT" mysql-move worker-node >"$T/out" 2>"$T/err" &
  pid=$!
  chk_true "killed_in_metric_wait: check 6 took the lock" wait_for 10 grep -qxF "flock-acquired @$DBSW_LOCK_FILE" "$STUB_LOG"
  hold_lock "$METRIC.lock" 15
  touch "$T/go"
  chk_true "killed_in_metric_wait: the script waits for the metric lock" wait_for 10 grep -qxF "flock-blocked @$METRIC.lock" "$STUB_LOG"
  chk "killed_in_metric_wait: the maintenance lock is held right before the kill" held "$(lock_probe "$DBSW_LOCK_FILE")"
  kill -KILL "$pid"
  wait "$pid" 2>/dev/null
  chk_true "killed_in_metric_wait: the maintenance lock is free at once" lock_free "$DBSW_LOCK_FILE"
  stop_holder
}

# The read exits, leaving a child that holds its stdout. The call must return at once, and the
# child, alive at the lock probe, must not hold the maintenance lock.
t_read_orphan_keeps_stdout() {
  new_env
  touch "$T/k/pods.orphan"
  run_sw mysql-move worker-node
  expect_proceeds "read_orphan_keeps_stdout: the read returns"
  chk_true "read_orphan_keeps_stdout: without waiting for the child ($ELAPSED s)" test "$ELAPSED" -le 3
  chk_true "read_orphan_keeps_stdout: the orphan is alive" alive orphan
  chk_true "read_orphan_keeps_stdout: the maintenance lock is free" lock_free "$DBSW_LOCK_FILE"
  release_stalls
}

# Attempt 1 fails and leaves a child that writes 60000 bytes after attempt 2 has started.
# Attempt 2 must read only its own reply.
t_read_late_writer() {
  new_env
  printf '1\n' >"$T/k/pods.1.rc"
  printf 'late-writer\n' >"$T/k/pods.1.orphan"
  touch "$T/k/pods.2.gate"
  cp "$FIX/pods.json" "$T/k/pods.2.out"
  run_sw pg-check worker-node
  expect_proceeds "read_late_writer: proceeds"
  chk_true "read_late_writer: every stub wait was met in order" test ! -e "$T/k/sync-failed"
  chk_true "read_late_writer: the late writer wrote" test -e "$T/k/orphan.wrote"
  chk "read_late_writer: attempt 2 was valid, no third read" 2 "$(kcalls)"
  release_stalls
}

# A Ctrl-C reaches the terminal's foreground process group. The script runs as the leader of
# its own group, and the harness sends SIGINT to that group while a pod read stalls.
t_ctrl_c_ends_read() {
  local pid watchdog start_us end_us
  new_env
  touch "$T/k/pods.stall"
  export DBSW_DEADLINE_AT=$(($(now) + 20))
  # A background job of this shell ignores SIGINT; perl restores the default before exec.
  # shellcheck disable=SC2016 # Perl code
  "$REAL_PERL" -e '$SIG{INT} = "DEFAULT"; setpgrp(0, 0); exec { $ARGV[0] } @ARGV or exit 127' \
    "$SCRIPT" mysql-move worker-node >"$T/out" 2>"$T/err" &
  pid=$!
  chk_true "ctrl_c_ends_read: the pod read stalls" wait_for 10 test -e "$T/k/stall.ready"
  start_us=$(now_us)
  kill -INT -- -"$pid"
  (
    sleep 4
    kill -KILL -- -"$pid" 2>/dev/null
  ) &
  watchdog=$!
  wait "$pid" 2>/dev/null
  end_us=$(now_us)
  kill "$watchdog" 2>/dev/null
  wait "$watchdog" 2>/dev/null
  chk_true "ctrl_c_ends_read: the script ended within 2 s ($(((end_us - start_us) / 1000)) ms)" test $((end_us - start_us)) -le 2000000
  chk_true "ctrl_c_ends_read: the read ended" wait_for 2 gone cmd
  chk_true "ctrl_c_ends_read: the maintenance lock is free" lock_free "$DBSW_LOCK_FILE"
  release_stalls
}

# The prune find stalls under the lock; after a SIGKILL of the script, another caller must get
# the lock at once while the find still runs.
t_killed_in_prune() {
  local pid
  new_env
  export DBSW_DEADLINE_AT=$(($(now) + 60))
  PATH="$STUBS/stall-find:$PATH" "$SCRIPT" mysql-move worker-node >"$T/out" 2>"$T/err" &
  pid=$!
  chk_true "killed_in_prune: the prune find stalls" wait_for 10 test -e "$T/k/find.stalled"
  chk "killed_in_prune: the maintenance lock is held during the prune" held "$(lock_probe "$DBSW_LOCK_FILE")"
  kill -KILL "$pid"
  wait "$pid" 2>/dev/null
  chk_true "killed_in_prune: the find still runs" alive find
  chk "killed_in_prune: another caller gets the lock at once" free "$(lock_probe "$DBSW_LOCK_FILE")"
  release_stalls
}

# The stub perl changes the reply file after it has read it, as a child the read left behind
# could. The decision must rest on the bytes perl checked: placeholder13 is no worker.
t_read_changed_after_check() {
  new_env
  jq '.items |= map(if .metadata.name == "main-mysql-mysql-0" then .spec.nodeName = "placeholder13" else . end)' "$FIX/pods.json" >"$T/k/pods.out"
  PATH="$STUBS/late-perl:$PATH" run_sw mysql-check immich-vm
  chk_true "read_changed_after_check: the stub changed the file" test -e "$T/k/late-perl.wrote"
  expect_refusal "read_changed_after_check: the checked bytes decide" 2 "unknown worker"
  chk "read_changed_after_check: one read" 1 "$(kcalls)"
}

# The retry sleep uses up the time left, then the temp file cannot be made: the overall
# deadline decides.
t_read_deadline_on_temp_failure() {
  local res
  new_env
  mkdir "$T/work"
  printf '1\n' >"$T/k/pods.1.rc"
  printf "chmod 0500 '%s'\n" "$T/work" >"$T/k/pods.1.post"
  export DBSW_DEADLINE_AT=$(($(now) + 2))
  res=$(
    exec 2>"$T/rd.err"
    # shellcheck disable=SC1090,SC1091
    . "$SCRIPT"
    # shellcheck disable=SC2034 # read_cmd uses this work directory
    WORK_DIR="$T/work"
    read_cmd '' valid_pod_list kubectl -n databases get pods -o json
    printf '%s' "$READ_RESULT"
  )
  chmod 0700 "$T/work"
  chk "read_deadline_on_temp_failure: deadline, not cannot-read" deadline "$res"
  chk_true "read_deadline_on_temp_failure: the temp-file branch decided" grep -Fq 'the overall deadline has passed' "$T/rd.err"
  chk "read_deadline_on_temp_failure: the first attempt ran" 1 "$(kcalls)"
}

t_run_bounded_no_time() {
  local res
  new_env
  res=$(
    # shellcheck disable=SC1090,SC1091 # the script is sourced from a path known only at run time
    . "$SCRIPT"
    run_bounded "$(epoch)" "$T/rb.out" "$T/rb.err" touch "$T/started"
    printf '%s' "$RUN_STARTED"
  )
  chk "run_bounded_no_time: not started" 0 "$res"
  chk_true "run_bounded_no_time: the command never ran" test ! -e "$T/started"
  chk "run_bounded_no_time: timeout never ran" 0 "$(count '^timeout' "$STUB_LOG")"
  res=$(
    # shellcheck disable=SC1090,SC1091
    . "$SCRIPT"
    run_bounded $(($(epoch) + 5)) "$T/rb.out" "$T/rb.err" touch "$T/started"
    printf '%s %s' "$RUN_STARTED" "$RUN_RC"
  )
  chk "run_bounded_no_time: with time left, started and 0" "1 0" "$res"
  chk_true "run_bounded_no_time: with time left, the command ran" test -e "$T/started"
}

wm() {
  (
    # shellcheck disable=SC1090,SC1091 # the script is sourced from a path known only at run time
    . "$SCRIPT"
    # shellcheck disable=SC2034 # write_marker and its log lines read these globals
    NM_RUN_ID=run-A WORKER=worker-node CTX_DB=mysql
    write_marker "reason=test"
  ) >"$T/out" 2>"$T/err"
  RC=$?
}

# If /bin/bash is older than 5, the script refuses it; on a system without one, nothing runs.
t_old_bash_refused() {
  new_env
  if [[ -x /bin/bash ]] && [[ $(/bin/bash -c 'echo "${BASH_VERSINFO[0]}"') -lt 5 ]]; then
    /bin/bash "$SCRIPT" report >"$T/out" 2>"$T/err"
    RC=$?
    expect_refusal "old_bash_refused: /bin/bash $(/bin/bash -c 'echo "$BASH_VERSION"')" 2 "bash 5.0 or later"
  fi
}

t_write_marker() {
  new_env
  wm
  chk "write_marker: writes, 0" 0 "$RC"
  printf 'run=run-A\nworker=worker-node\nreason=test\n' >"$T/expected"
  chk_true "write_marker: the whole content" cmp -s "$T/expected" "$MARK/run-A"
  chk_true "write_marker: mode 0640" test "$(find "$MARK/run-A" -perm 0640 | wc -l | tr -d ' ')" = 1
  chk "write_marker: no temp file left" 0 "$(find "$MARK" -name '.tmp-*' | wc -l | tr -d ' ')"

  new_env
  printf 'original\n' >"$MARK/run-A"
  cp "$MARK/run-A" "$T/original"
  wm
  chk "write_marker: an existing marker counts, 0" 0 "$RC"
  chk_true "write_marker: the existing marker keeps its bytes" cmp -s "$T/original" "$MARK/run-A"
  chk "write_marker: existing marker, no temp file left" 0 "$(find "$MARK" -name '.tmp-*' | wc -l | tr -d ' ')"

  new_env
  touch "$MARK/run-A"
  chmod 0500 "$MARK"
  wm
  chmod 0700 "$MARK"
  chk "write_marker: mktemp fails but the marker exists, 0" 0 "$RC"

  new_env
  chmod 0500 "$MARK"
  wm
  chmod 0700 "$MARK"
  chk "write_marker: the write fails, 1" 1 "$RC"
  chk "write_marker: the write fails, no marker" 0 "$(find "$MARK" -mindepth 1 | wc -l | tr -d ' ')"

  new_env
  mkdir "$MARK/run-A"
  wm
  chk "write_marker: a directory at the marker path, 1" 1 "$RC"
  chk "write_marker: nothing linked inside the directory" 0 "$(find "$MARK/run-A" -mindepth 1 | wc -l | tr -d ' ')"
  chk "write_marker: directory case, no temp file left" 0 "$(find "$MARK" -name '.tmp-*' | wc -l | tr -d ' ')"
}

t_read_commands_skip_lock() {
  local c
  for c in "mysql-check worker-node" "pg-check worker-node" "pg-ready worker-node" "pg-wait worker-node"; do
    new_env
    export STUB_FLOCK_MODE=busy
    # shellcheck disable=SC2086
    run_sw $c
    expect_proceeds "read_commands_skip_lock: $c"
    chk "read_commands_skip_lock: $c no maintenance lock" 0 "$(mlock_calls)"
  done
  new_env
  export STUB_FLOCK_MODE=busy
  run_sw report
  chk "read_commands_skip_lock: report exits 0" 0 "$RC"
  chk "read_commands_skip_lock: report no maintenance lock" 0 "$(mlock_calls)"
}

t_publish_metric_under_held_lock() {
  new_env
  export STUB_FLOCK_MODE=busy
  hold_lock "$DBSW_LOCK_FILE" 20
  run_sw publish-metric
  stop_holder
  chk "publish_metric_under_held_lock: exit 0" 0 "$RC"
  chk_true "publish_metric_under_held_lock: at once ($ELAPSED s)" test "$ELAPSED" -le 2
  chk "publish_metric_under_held_lock: file written" 0 "$(metric active)"
  chk "publish_metric_under_held_lock: no maintenance lock" 0 "$(mlock_calls)"
}

t_phase2_caller_not_refused() {
  new_env
  export DBSW_LOCK_HELD=1 STUB_PHASE2=active
  run_sw mysql-move worker-node
  expect_proceeds "phase2_caller_not_refused"
  chk "phase2_caller_not_refused: no maintenance lock" 0 "$(mlock_calls)"
  chk "phase2_caller_not_refused: no maintenance-state read" 0 "$(count '^systemctl' "$STUB_LOG")"
}

# ---------------------------------------------------------------- maintenance state (check 7)

t_ms_idle() {
  new_env
  run_ms
  chk "ms_idle: prints idle" idle "$(cat "$T/out")"
  chk "ms_idle: exit 0" 0 "$RC"
  : >"$STUB_LOG"
  run_sw mysql-move worker-node
  expect_proceeds "ms_idle: mysql-move proceeds"
  chk "ms_idle: both units read" 2 "$(count '^systemctl show -p ActiveState --value node-maintenance-phase[12]$' "$STUB_LOG")"
  new_env
  export STUB_PHASE1=failed
  run_ms
  chk "ms_idle: failed counts as idle" "idle 0" "$(cat "$T/out") $RC"
}

t_ms_busy_states() {
  local s
  for s in active activating reloading deactivating; do
    new_env
    export STUB_PHASE1=$s
    run_ms
    chk "ms_$s: busy 1" "busy 1" "$(cat "$T/out") $RC"
    run_sw mysql-move worker-node
    expect_refusal "ms_$s: mysql-move refused" 2 "maintenance state"
    chk "ms_$s: mysql-move 0 kubectl" 0 "$(kcalls)"
    new_env
    export STUB_PHASE2=$s
    run_ms
    chk "ms_$s: phase2 $s is busy" "busy 1" "$(cat "$T/out") $RC"
  done
}

# Check 7 needs exit 0 AND stdout exactly "idle". The real helper never breaks one without the
# other, so a copy of the script runs beside a fake helper.
t_ms_contract() {
  local out rc out_rc
  # Each case: printf %b text for the helper's stdout, then its exit status.
  for out_rc in 'idle\n 1' 'busy\n 0' 'idle-ish\n 0' '\n 0' 'idle\n\n 0' 'idle 0' 'idle\n\0x 0' 'idle\n 0'; do
    out=${out_rc% *}
    rc=${out_rc##* }
    new_env
    mkdir "$T/bin"
    cp "$SCRIPT" "$T/bin/db-switchover.sh"
    printf '#!/usr/bin/env bash\nprintf %%b %q\nexit %s\n' "$out" "$rc" >"$T/bin/maintenance-state.sh"
    chmod +x "$T/bin/db-switchover.sh" "$T/bin/maintenance-state.sh"
    "$T/bin/db-switchover.sh" mysql-move worker-node >"$T/out" 2>"$T/err"
    RC=$?
    if [[ $out_rc == 'idle\n 0' ]]; then
      expect_proceeds "ms_contract: helper prints exactly idle and a newline, exits 0"
    else
      expect_refusal "ms_contract: helper prints '$out' and exits $rc" 2 "maintenance state"
      chk "ms_contract: no bash NUL warning for '$out'" 0 "$(count 'null byte' "$T/err")"
    fi
  done
}

t_ms_stalls() {
  local end_us limit_us
  new_env
  export STUB_PHASE1=STALL DBSW_DEADLINE_AT=$(($(now) + 4))
  run_sw mysql-move worker-node
  end_us=$(now_us)
  limit_us=$(((DBSW_DEADLINE_AT + 5) * 1000000 + 500000))
  expect_result "ms_stalls: a stalled systemctl ends at the deadline" 10 skip deadline
  chk_true "ms_stalls: refused by check 7" grep -q ' step=dispatch-maintenance ' "$T/out"
  chk_true "ms_stalls: ended by the deadline + 5 s, 0.5 s tolerance (end_us $end_us, limit_us $limit_us)" test "$end_us" -le "$limit_us"
  chk "ms_stalls: 0 kubectl" 0 "$(kcalls)"
  chk_true "ms_stalls: the maintenance lock is free afterwards" lock_free "$DBSW_LOCK_FILE"
  release_stalls
}

t_ms_unit_unreadable() {
  local s
  for s in FAIL EMPTY maintenance; do
    new_env
    export STUB_PHASE2=$s
    run_ms
    chk "ms_unit_unreadable: phase2 $s" "unknown 2" "$(cat "$T/out") $RC"
  done
  new_env
  export STUB_PHASE2=FAIL
  run_sw mysql-move worker-node
  expect_refusal "ms_unit_unreadable: mysql-move refused" 2 "maintenance state"
  chk "ms_unit_unreadable: mysql-move 0 kubectl" 0 "$(kcalls)"
}

t_ms_busy_and_unknown() {
  new_env
  export STUB_PHASE1=active
  mkdir "$T/locked"
  export DBSW_STATE_DIR="$T/locked/nm"
  chmod 0000 "$T/locked"
  run_ms
  chk "ms_busy_and_unknown: unknown wins" "unknown 2" "$(cat "$T/out") $RC"
  new_env
  export STUB_PHASE1=active STUB_PHASE2=FAIL
  run_ms
  chk "ms_busy_and_unknown: unknown after busy" "unknown 2" "$(cat "$T/out") $RC"
}

t_ms_flag() {
  new_env
  touch "$T/state/phase2-pending"
  run_ms
  chk "ms_pending: busy 1" "busy 1" "$(cat "$T/out") $RC"
  run_sw mysql-move worker-node
  expect_refusal "ms_pending: mysql-move refused" 2 "maintenance state"
  new_env
  ln -s /nonexistent "$T/state/phase2-pending"
  run_ms
  chk "ms_pending: a dangling symlink flag is present" "busy 1" "$(cat "$T/out") $RC"
  new_env
  mkdir "$T/locked"
  export DBSW_STATE_DIR="$T/locked/nm"
  chmod 0000 "$T/locked"
  run_ms
  chk "ms_lookup_error: unknown 2" "unknown 2" "$(cat "$T/out") $RC"
  new_env
  PATH="$STUBS/extra:$PATH" run_ms
  chk "ms_perl_missing: unknown 2" "unknown 2" "$(cat "$T/out") $RC"
}

# ---------------------------------------------------------------- clear-stop, report, metric

t_clear_stop() {
  new_env
  touch "$MARK/A" "$MARK/B"
  set_mtime 1764400000 "$MARK/A"
  set_mtime 1764500000 "$MARK/B"
  run_sw clear-stop A
  chk "clear_stop: exit 0" 0 "$RC"
  chk "clear_stop: no stdout" "" "$(cat "$T/out")"
  chk_true "clear_stop: A gone" test ! -e "$MARK/A"
  chk_true "clear_stop: B kept" test -e "$MARK/B"
  chk "clear_stop: metric 1" 1 "$(metric active)"
  chk "clear_stop: since = B's mtime" 1764500000 "$(metric since_seconds)"
  chk "clear_stop: lock -w 60" 1 "$(count "^flock -E 75 -w 60 [0-9]+ @${DBSW_LOCK_FILE//./\\.}$" "$STUB_LOG")"
  run_sw clear-stop A
  chk "clear_stop: again exits 3" 3 "$RC"
  chk_true "clear_stop: again names the missing marker" grep -q 'no stop marker' "$T/err"
}

t_clear_stop_metric_lock_held() {
  new_env
  touch "$MARK/run-B"
  hold_lock "$METRIC.lock" 15
  run_sw clear-stop run-B
  stop_holder
  chk "clear_stop_metric_lock_held: exit 4" 4 "$RC"
  chk_true "clear_stop_metric_lock_held: marker gone" test ! -e "$MARK/run-B"
  chk_true "clear_stop_metric_lock_held: stderr names the stale metric" grep -q 'metric stale until the next publish-metric' "$T/err"
  chk_true "clear_stop_metric_lock_held: bounded wait ($ELAPSED s)" test "$ELAPSED" -le 14
}

t_clear_stop_while_pending() {
  new_env
  touch "$MARK/run-B" "$T/state/phase2-pending"
  export STUB_PHASE2=activating
  run_sw clear-stop run-B
  chk "clear_stop_while_pending: exit 0" 0 "$RC"
  chk_true "clear_stop_while_pending: marker gone" test ! -e "$MARK/run-B"
}

t_clear_stop_expired_deadline() {
  new_env
  touch "$MARK/A"
  export DBSW_DEADLINE_AT=$(($(now) - 100))
  run_sw clear-stop A
  chk "clear_stop_expired_deadline: exit 0" 0 "$RC"
  chk_true "clear_stop_expired_deadline: A removed" test ! -e "$MARK/A"
  chk "clear_stop_expired_deadline: flock -w 60" 1 "$(count "^flock -E 75 -w 60 " "$STUB_LOG")"
}

t_clear_stop_removal_fails() {
  new_env
  mkdir "$MARK/run-B"
  run_sw clear-stop run-B
  chk "clear_stop_removal_fails: exit 3" 3 "$RC"
}

t_publish_metric_values() {
  new_env
  run_sw publish-metric
  chk "publish_metric_values: none -> 0 0" "0 0 0" "$RC $(metric active) $(metric since_seconds)"
  chk_true "publish_metric_values: mode 0644" test "$(find "$METRIC" -perm 0644 | wc -l | tr -d ' ')" = 1
  touch "$MARK/A"
  set_mtime 1764400000 "$MARK/A"
  run_sw publish-metric
  chk "publish_metric_values: one marker" "0 1 1764400000" "$RC $(metric active) $(metric since_seconds)"
  touch "$MARK/B"
  set_mtime 1764300000 "$MARK/B"
  run_sw publish-metric
  chk "publish_metric_values: two markers, the older mtime" "0 1 1764300000" "$RC $(metric active) $(metric since_seconds)"
  chmod 0000 "$MARK"
  run_sw publish-metric
  chk "publish_metric_values: unlistable" "0 1 0" "$RC $(metric active) $(metric since_seconds)"
  chmod 0700 "$MARK"
  chk "publish_metric_values: no temp file left" 2 "$(find "$T/metric" -type f | wc -l | tr -d ' ')"
  new_env
  chmod 0500 "$T/metric"
  run_sw publish-metric
  chk "publish_metric_values: metric dir not writable" 3 "$RC"
  new_env
  touch "$METRIC.lock"
  write_metric 0 0
  chmod 0500 "$T/metric"
  touch "$MARK/A"
  run_sw publish-metric
  chk "publish_metric_values: lock opens but the write fails" 3 "$RC"
  chk "publish_metric_values: old file untouched" 0 "$(metric active)"
}

t_metric_lock_held_at_start() {
  new_env
  touch "$MARK/run-A"
  export DBSW_LOCK_HELD=1
  hold_lock "$METRIC.lock" 30
  run_sw mysql-move worker-node
  expect_result "metric_lock_held_at_start: same-run marker" 20 stop marker-present
  chk_true "metric_lock_held_at_start: marker case within 15 s ($ELAPSED s)" test "$ELAPSED" -le 15
  chk_true "metric_lock_held_at_start: marker case logs the failed publication" grep -q 'metric publication failed' "$T/err"
  rm "$MARK/run-A"
  : >"$T/err"
  export DBSW_DEADLINE_AT=$(($(now) - 1))
  run_sw mysql-move worker-node
  expect_result "metric_lock_held_at_start: expired deadline" 10 skip deadline
  chk_true "metric_lock_held_at_start: deadline case within 15 s ($ELAPSED s)" test "$ELAPSED" -le 15
  chk_true "metric_lock_held_at_start: deadline case logs the failed publication" grep -q 'metric publication failed' "$T/log/runs/run-A.log"
  stop_holder
}

t_publish_serialized() {
  new_env
  write_metric 0 0
  # The holder takes the lock before the publisher starts and holds it for 2 s. Before it
  # releases the lock, it writes active 0. The marker exists for the whole call.
  hold_lock "$METRIC.lock" 2 "printf 'node_maintenance_db_switchover_stop_active 0\nnode_maintenance_db_switchover_stop_since_seconds 0\n' >'$METRIC'"
  touch "$MARK/A"
  set_mtime 1764400000 "$MARK/A"
  run_sw publish-metric
  reap_holder
  chk "publish_serialized: exit 0" 0 "$RC"
  chk_true "publish_serialized: the second publisher waited ($ELAPSED s)" test "$ELAPSED" -ge 1
  chk "publish_serialized: the later observation wins" "1 1764400000" "$(metric active) $(metric since_seconds)"
}

# after_metric_flock SH: shell text for hold_lock. It waits up to 15 s for the metric lock call
# in the stub log, then runs SH. If the call never comes, it writes $T/sync-failed instead.
after_metric_flock() {
  printf '%s' "i=0; while ! grep -q '^flock -w 10 ' '$STUB_LOG'; do i=\$((i + 1)); if [ \$i -ge 150 ]; then touch '$T/sync-failed'; exit 0; fi; sleep 0.1; done; $1"
}

# If the marker appears after the waiting publisher reached flock, only the listing under the
# metric lock can see it.
t_marker_appears_during_publication() {
  new_env
  hold_lock "$METRIC.lock" 0 "$(after_metric_flock "touch '$MARK/run-A'")"
  run_sw mysql-check worker-node
  reap_holder
  chk_true "marker_appears_during_publication: synchronized" test ! -e "$T/sync-failed"
  expect_result "marker_appears_during_publication: stop" 20 stop marker-present
  chk "marker_appears_during_publication: 0 kubectl" 0 "$(kcalls)"
  chk "marker_appears_during_publication: metric 1" 1 "$(metric active)"
}

# The holder makes the marker directory unlistable only after the publisher reaches flock, so
# the first listing succeeds and only the listing under the metric lock fails.
t_second_listing_fails() {
  new_env
  hold_lock "$METRIC.lock" 0 "$(after_metric_flock "chmod 0000 '$MARK'")"
  run_sw mysql-check worker-node
  reap_holder
  chmod 0700 "$MARK"
  chk_true "second_listing_fails: synchronized" test ! -e "$T/sync-failed"
  expect_result "second_listing_fails: stop" 20 stop marker-unreadable
  chk "second_listing_fails: 0 kubectl" 0 "$(kcalls)"
  chk "second_listing_fails: metric 1, since 0" "1 0" "$(metric active) $(metric since_seconds)"
}

t_metric_file_is_directory() {
  new_env
  mkdir "$METRIC"
  run_sw publish-metric
  chk "metric_file_is_directory: publish-metric exits 3" 3 "$RC"
  chk "metric_file_is_directory: nothing moved into it" 0 "$(find "$METRIC" -mindepth 1 | wc -l | tr -d ' ')"
  touch "$MARK/run-B"
  run_sw clear-stop run-B
  chk "metric_file_is_directory: clear-stop exits 4" 4 "$RC"
  chk_true "metric_file_is_directory: clear-stop removed the marker" test ! -e "$MARK/run-B"
}

t_report() {
  new_env
  run_sw report
  chk "report: exit 0" 0 "$RC"
  chk_true "report: no markers" grep -qx 'markers: none' "$T/out"
  chk "report: publishes" 0 "$(metric active)"
  chk "report: one metric publication" 1 "$(metric_lock_calls)"
}

t_standalone_publication_count() {
  new_env
  export DBSW_LOCK_HELD=1
  run_sw mysql-move worker-node
  chk "standalone_publication_count: DBSW_LOCK_HELD, check 3 once" 1 "$(metric_lock_calls)"
  new_env
  run_sw mysql-move worker-node
  chk "standalone_publication_count: standalone, check 3 before and under the lock" 2 "$(metric_lock_calls)"
}

# ---------------------------------------------------------------- logging

t_log_mode() {
  new_env
  run_sw mysql-check worker-node
  chk_true "log_mode: runs log is 0640" test "$(find "$T/log/runs/run-A.log" -perm 0640 | wc -l | tr -d ' ')" = 1
}

t_log_line_format() {
  local bad_lines
  new_env
  touch "$MARK/run-B"
  printf '1\n' >"$T/k/pods.1.rc"
  run_sw mysql-check worker-node
  bad_lines=$(grep -cvE "$STEP_RE" "$T/log/runs/run-A.log")
  chk "log_line_format: every log line is a step or note line" 0 "$bad_lines"
  chk_true "log_line_format: the log holds the retry diagnostics" grep -q 'attempt 1 of kubectl' "$T/log/runs/run-A.log"
  chk "log_line_format: stderr carries the same lines in the same order" \
    "$(cat "$T/log/runs/run-A.log")" "$(grep -E "$STEP_RE" "$T/err")"
}

t_log_pruned() {
  local old
  new_env
  old=$(($(now) - 57 * 86400))
  touch "$T/log/runs/old-run.log" "$T/log/results/old-run.log" "$T/log/runs/new-run.log" "$T/log/results/new-run.log"
  touch "$T/log/runs/fresh55.log"
  set_mtime "$old" "$T/log/runs/old-run.log" "$T/log/results/old-run.log"
  set_mtime $(($(now) - 55 * 86400)) "$T/log/runs/fresh55.log"
  export DBSW_LOCK_HELD=1
  run_sw mysql-check worker-node
  chk_true "log_pruned: mysql-check does not prune" test -e "$T/log/runs/old-run.log"
  run_sw mysql-move worker-node
  expect_proceeds "log_pruned: mysql-move reached its body"
  chk_true "log_pruned: old runs file gone" test ! -e "$T/log/runs/old-run.log"
  chk_true "log_pruned: old results file gone" test ! -e "$T/log/results/old-run.log"
  chk_true "log_pruned: today's files kept" test -e "$T/log/runs/new-run.log" -a -e "$T/log/results/new-run.log"
  chk_true "log_pruned: a 55-day-old file kept" test -e "$T/log/runs/fresh55.log"
  chk_true "log_pruned: own log kept" test -e "$T/log/runs/run-A.log"
}

# ---------------------------------------------------------------- MySQL snapshot terms

# move_env: a move test under phase2's lock, so the snapshot is the only thing under test.
move_env() {
  new_env
  export DBSW_LOCK_HELD=1
}
# expect_skip NAME CODE: exit 10 with CODE, no change.
expect_skip() {
  expect_result "$1" 10 skip "$2"
  chk "$1: 0 changes" 0 "$(changes)"
}

t_primary_elsewhere_noop() {
  move_env
  run_sw mysql-move worker-node
  expect_result "primary_elsewhere_noop" 0 no-op no-op
  chk "primary_elsewhere_noop: from= the writer" main-mysql-mysql-0 "$(field from)"
  chk "primary_elsewhere_noop: to= empty" "" "$(field to)"
  chk "primary_elsewhere_noop: 0 changes" 0 "$(changes)"
  chk "primary_elsewhere_noop: one snapshot" 1 "$(snapshots)"
}

t_primary_elsewhere_noop_cordoned() {
  move_env
  cordon worker-node
  run_sw mysql-move worker-node
  expect_result "primary_elsewhere_noop_cordoned" 0 no-op no-op
}

t_missing_pod() {
  move_env
  jq_fx pods "" '.items |= map(select(.metadata.name != "main-mysql-mysql-1"))'
  run_sw mysql-move "$W"
  expect_skip "missing_pod" cannot-read
}

t_empty_node_name() {
  move_env
  pod_set "" main-mysql-mysql-0 '.spec.nodeName = ""'
  run_sw mysql-move "$W"
  expect_skip "empty_node_name: the writer pod" cannot-read
  move_env
  pod_set "" main-mysql-mysql-0 '.spec.nodeName = ""'
  run_sw mysql-check "$W"
  expect_result "empty_node_name: mysql-check" 10 skip cannot-read
}

t_raft_reads() {
  local key body name
  while IFS='|' read -r name key body; do
    move_env
    printf '%s\n' "$body" >"$(fx "$key").out"
    run_sw mysql-move "$W"
    expect_skip "$name" cannot-read
    chk "$name: the read was tried 3 times" 3 "$(count "^kubectl .*/api/${key#orc-}\$" "$STUB_LOG")"
  done <<'EOF'
raft_unhealthy|orc-raft-health|"unhealthy"
raft_leader_null|orc-raft-leader|null
raft_leader_error_object|orc-raft-leader|{"Code":"ERROR","Message":"raft not enabled"}
raft_leader_bad_octet|orc-raft-leader|"10.43.120.256:10008"
raft_leader_port_zero|orc-raft-leader|"10.43.120.25:0"
raft_leader_no_port|orc-raft-leader|"10.43.120.25"
raft_state_error|orc-raft-state|{"Code":"ERROR","Message":"raft not enabled"}
EOF
  move_env
  printf '"Leader"\n' >"$(fx orc-raft-state).out"
  printf '"192.168.1.127:65535"\n' >"$(fx orc-raft-leader).out"
  run_sw mysql-move "$W"
  expect_move_ready "raft reads: Leader and the highest port are valid"
}

t_recovery_payload() {
  local name body
  while IFS='|' read -r name body; do
    move_env
    printf '%s' "$body" >"$(fx orc-audit).out"
    run_sw mysql-move "$W"
    expect_skip "$name" cannot-read
  done <<'EOF'
recovery_not_array|{"Code":"OK"}
recovery_element_invalid|[{}]
recovery_http200_empty|
recovery_null|null
EOF
}

t_orc_sql_disagree() {
  move_env
  fix_fx orc-master "" orc-master-refreshed.txt
  run_sw mysql-move "$W"
  expect_skip "orc_sql_disagree" bad-start-state
  chk "orc_sql_disagree: from= the SQL writer" main-mysql-mysql-0 "$(field from)"
}

t_term2_writer() {
  move_env
  sql_fx 0 "" ro=1 sro=1
  run_sw mysql-move "$W"
  expect_skip "no_writer" bad-start-state
  chk "no_writer: from= empty" "" "$(field from)"
  move_env
  sql_fx 1 "" ro=0 sro=0
  run_sw mysql-move "$W"
  expect_skip "two_writers" bad-start-state
  chk "two_writers: from= empty" "" "$(field from)"
  move_env
  sql_fx 0 "" src="$FQ1" io=ON sql=ON
  run_sw mysql-move "$W"
  expect_skip "circular_at_start" bad-start-state
  move_env
  sql_fx 0 "" src="$FQ1.svc.cluster.local" io=ON sql=ON
  run_sw mysql-move "$W"
  expect_skip "circular_at_start: the long service name" bad-start-state
  # The writer's source must be absent: a source the script cannot match to a pod, or a named
  # channel, can still be the replica.
  local starting src
  for starting in full starting; do
    for src in nch=1 src=10.42.1.172 'src=?'; do
      move_env
      export DBSW_CATCHUP_WAIT=3
      if [[ $starting == starting ]]; then pod_set "" main-mysql-mysql-1 '.spec.nodeName = ""'; fi
      if [[ $src == nch=* ]]; then sql_fx 0 "" "$src"; else sql_fx 0 "" "$src" io=ON sql=ON; fi
      run_sw mysql-move "$W"
      expect_skip "circular_at_start: $starting snapshot, writer $src" bad-start-state
      if [[ $src == src=* ]]; then
        chk_true "circular_at_start: $starting snapshot, the reason names ${src#src=}" grep -qF "'${src#src=}'" "$T/out"
      else
        chk_true "circular_at_start: $starting snapshot, the reason names the channel" grep -qF 'named replication channel' "$T/out"
      fi
    done
  done
}

t_replica_writable() {
  move_env
  sql_fx 1 "" ro=0 sro=0
  run_sw mysql-move "$W"
  expect_skip "replica_writable" bad-start-state
}

t_replica_mixed_flags() {
  move_env
  sql_fx 1 "" sro=0
  run_sw mysql-move "$W"
  expect_skip "replica_mixed_flags" bad-start-state
  move_env
  sql_fx 1 "" ro=0
  run_sw mysql-move "$W"
  expect_skip "replica_mixed_flags: read_only=0 super_read_only=1" bad-start-state
}

t_haproxy_stale_before_move() {
  move_env
  fix_fx hap1 "" hap1-refreshed.txt
  run_sw mysql-move "$W"
  expect_skip "haproxy_stale_before_move" bad-start-state
  move_env
  printf '    backend mysql-replicas\n      mode tcp\n    backend mysql-x\n' >"$(fx hap0).out"
  run_sw mysql-move "$W"
  expect_skip "haproxy_stale_before_move: an empty list" bad-start-state
  move_env
  head -n 7 "$FIX/hap0.txt" >"$(fx hap0).out"
  run_sw mysql-move "$W"
  expect_skip "haproxy_stale_before_move: a reply cut before the next backend" cannot-read
  # The captured line with only field 3, the address HAProxy connects to, naming the writer.
  move_env
  sed 's/^server 10-42-1-172 10-42-1-172\./server 10-42-1-172 10-42-2-103./' "$FIX/hap0.txt" >"$(fx hap0).out"
  chk "haproxy_stale_before_move: field 3 edited, field 2 kept" "10-42-1-172 10-42-2-103.main-mysql-mysql-proxy.databases.svc.cluster.local:3306" "$(awk '$1 == "server" { print $2, $3 }' "$(fx hap0).out")"
  run_sw mysql-move "$W"
  expect_skip "haproxy_stale_before_move: the address names the writer" bad-start-state
  move_env
  awk '{ print } $1 == "server" { print }' "$FIX/hap0.txt" >"$(fx hap0).out"
  run_sw mysql-move "$W"
  expect_skip "haproxy_stale_before_move: two server lines" bad-start-state
}

# The server answers a status other than 2xx with a body that would be valid on success.
t_orc_http_error() {
  local code
  for code in 500 302; do
    move_env
    printf '[]\n' >"$(fx orc-blocked).out"
    printf '%s\n' "$code" >"$T/k/orc-blocked.http"
    run_sw mysql-move "$W"
    expect_skip "orc_http_error: HTTP $code with body [] on /api/blocked-recoveries" cannot-read
    chk "orc_http_error: HTTP $code, the read was tried 3 times" 3 "$(count '^kubectl .*/api/blocked-recoveries$' "$STUB_LOG")"
  done
  move_env
  printf '[]\n' >"$(fx orc-blocked).out"
  printf '200\n' >"$T/k/orc-blocked.http"
  run_sw mysql-move "$W"
  expect_move_ready "orc_http_error: HTTP 200 with body [] is valid"
  move_env
  printf '[]\n' >"$(fx orc-blocked).out"
  printf '203\n' >"$T/k/orc-blocked.http"
  run_sw mysql-move "$W"
  expect_move_ready "orc_http_error: HTTP 203 with body [] is valid"
}

# orc_cluster_fx PROGRAM: the orchestrator cluster reply, from PROGRAM applied to the default
# reply with $h the replica's hostname.
orc_cluster_fx() {
  jq --arg h "$FQ1" "$1" "$FIX/orc-cluster.json" >"$(fx orc-cluster).out"
}

# Terms 7 and 8 read the replica's one record with Key.Port 3306.
t_orc_replica_record() {
  local order
  for order in 3306-first 3307-first; do
    move_env
    export DBSW_CATCHUP_WAIT=2
    # shellcheck disable=SC2016 # a jq program, not shell
    orc_cluster_fx '(map(select(.Key.Hostname == $h)) | .[0]) as $r
      | ($r | .IsDowntimed = true) as $ours | ($r | .Key.Port = 3307) as $other
      | map(select(.Key.Hostname != $h)) + (if "'"$order"'" == "3306-first" then [$ours, $other] else [$other, $ours] end)'
    run_sw mysql-move "$W"
    expect_skip "orc_replica_record: a healthy :3307 record does not count ($order)" replica-unhealthy
    chk_true "orc_replica_record: the :3306 record is downtimed ($order)" grep -q 'IsDowntimed=true' "$T/out"
  done
  move_env
  # shellcheck disable=SC2016
  orc_cluster_fx '. + map(select(.Key.Hostname == $h))'
  run_sw mysql-move "$W"
  expect_skip "orc_replica_record: two :3306 records" cannot-read
  move_env
  # shellcheck disable=SC2016
  orc_cluster_fx 'map(select(.Key.Hostname != $h))'
  run_sw mysql-move "$W"
  expect_skip "orc_replica_record: no record" cannot-read
  move_env
  # shellcheck disable=SC2016
  orc_cluster_fx 'map(if .Key.Hostname == $h then del(.Key.Port) else . end)'
  run_sw mysql-move "$W"
  expect_skip "orc_replica_record: a record without Key.Port" cannot-read
  local name prog
  while IFS='|' read -r name prog; do
    move_env
    export DBSW_CATCHUP_WAIT=2
    pod_set "" main-mysql-mysql-1 '.spec.nodeName = ""'
    orc_cluster_fx "$prog"
    run_sw mysql-move "$W"
    expect_skip "orc_replica_record: starting replica, $name" cannot-read
    chk "orc_replica_record: starting replica, $name, no wait" 1 "$(snapshots)"
    new_env
    orc_cluster_fx "$prog"
    run_sw report
    chk "orc_replica_record: report, $name, exit 3" 3 "$RC"
    chk_true "orc_replica_record: report, $name, the replica's health is unknown" grep -q '^mysql pod=main-mysql-mysql-1 .* downtimed=? lag=?$' "$T/out"
  done <<'EOF'
no record|map(select(.Key.Hostname != $h))
two records|. + map(select(.Key.Hostname == $h))
EOF
}

t_recovery_active() {
  move_env
  jq_fx orc-audit "" '.[0].IsActive = true'
  run_sw mysql-move "$W"
  expect_skip "recovery_active_ours" recovery-in-progress
  move_env
  chk "recovery_completed_ours: the fixture holds our completed recoveries" true "$(jq 'any(.[]; .IsActive == false and .AnalysisEntry.ClusterDetails.ClusterAlias == "main-mysql.databases")' "$(fx orc-audit).out")"
  run_sw mysql-move "$W"
  expect_move_ready "recovery_completed_ours: proceeds"
  move_env
  jq_fx orc-audit "" '.[0].IsActive = true | .[0].AnalysisEntry.ClusterDetails.ClusterAlias = "other.databases"'
  run_sw mysql-move "$W"
  expect_move_ready "recovery_active_other_cluster: proceeds"
}

# The element follows the pinned BlockedTopologyRecovery struct (orchestrator v3.2.6-19).
blocked() { # CLUSTER-NAME-JSON-MEMBER
  printf '[{"FailedInstanceKey":{"Hostname":"%s","Port":3306},%s"Analysis":"DeadMaster","LastBlockedTimestamp":"2026-11-29T19:35:00Z","BlockingRecoveryId":9}]\n' "$FQ1" "$1" >"$(fx orc-blocked).out"
}

t_blocked_recoveries() {
  move_env
  blocked "\"ClusterName\":\"$FQ1:3306\","
  run_sw mysql-move "$W"
  expect_skip "blocked_ours" recovery-in-progress
  move_env
  blocked '"ClusterName":"other-db-0.other:3306",'
  run_sw mysql-move "$W"
  expect_move_ready "blocked_other_name: proceeds"
  move_env
  blocked "\"ClusterName\":\"$FQ1:3306x\","
  run_sw mysql-move "$W"
  expect_move_ready "blocked_other_name: a name that only starts like ours"
  move_env
  blocked ''
  run_sw mysql-move "$W"
  expect_skip "blocked_missing_name" cannot-read
  move_env
  blocked '"ClusterName":"",'
  run_sw mysql-move "$W"
  expect_skip "blocked_empty_name" cannot-read
}

t_term6_cordoned() {
  move_env
  cordon "$W"
  run_sw mysql-move "$W"
  expect_skip "source_node_cordoned" node-cordoned
  move_env
  cordon worker-node
  run_sw mysql-move "$W"
  expect_skip "replica_node_unschedulable" node-cordoned
  move_env
  cordon gmk-k3s-control-plane
  run_sw mysql-move "$W"
  expect_move_ready "term 6: a cordoned node that hosts no HAProxy pod and no replica"
  # The replica on a node that hosts no HAProxy pod: only the replica-node part of term 6 sees it.
  move_env
  pod_set "" main-mysql-mysql-1 '.spec.nodeName = "immich-vm"'
  run_sw mysql-move "$W"
  expect_move_ready "term 6: the replica alone on immich-vm, schedulable"
  move_env
  pod_set "" main-mysql-mysql-1 '.spec.nodeName = "immich-vm"'
  cordon immich-vm
  run_sw mysql-move "$W"
  expect_skip "replica_node_unschedulable: the replica alone on a cordoned node" node-cordoned
}

# term7_case NAME PART: the replica stays unhealthy for every poll up to DBSW_CATCHUP_WAIT.
term7_case() {
  run_sw mysql-move "$W"
  expect_skip "$1" replica-unhealthy
  chk_true "$1: skipped at the bound ($ELAPSED s)" test "$ELAPSED" -ge "$DBSW_CATCHUP_WAIT"
  chk_true "$1: the wait names part $2" grep -q "decision=wait reason=\"poll 1: term 7 failed, part=[^ ]*$2" "$T/log/runs/run-A.log"
  chk_true "$1: the result names the replica" grep -q 'the replica main-mysql-mysql-1 is not healthy' "$T/out"
}

t_replica_term7() {
  move_env
  export DBSW_CATCHUP_WAIT=2
  sql_fx 1 "" io=CONNECTING
  term7_case replica_io_connecting IO=CONNECTING
  move_env
  export DBSW_CATCHUP_WAIT=2
  sql_fx 1 "" sql=OFF
  term7_case replica_sql_off SQL=OFF
  move_env
  export DBSW_CATCHUP_WAIT=2
  pod_set "" main-mysql-mysql-1 '.spec.nodeName = "worker-node-2"'
  term7_case replica_same_node node=worker-node-2
  move_env
  export DBSW_CATCHUP_WAIT=2
  pod_set "" main-mysql-mysql-1 '(.status.conditions[] | select(.type == "Ready") | .status) = "False"'
  term7_case replica_not_ready Ready=false
  move_env
  export DBSW_CATCHUP_WAIT=2
  sql_fx 1 "" src=main-mysql-mysql-0.main-mysql-mysql.other
  term7_case replica_wrong_source source=
  move_env
  export DBSW_CATCHUP_WAIT=2
  orc_inst "" "$FQ1" '.IsDowntimed = true | .DowntimeReason = "lost-in-recovery"'
  term7_case replica_downtimed IsDowntimed=true
}

t_replica_rejoins() {
  local p
  move_env
  export DBSW_CATCHUP_WAIT=30
  for p in 1 2 3; do
    sql_fx 1 "$p" io=CONNECTING
    pod_set "$p" main-mysql-mysql-1 '(.status.conditions[] | select(.type == "Ready") | .status) = "False"'
  done
  run_sw mysql-move "$W"
  expect_move_ready "replica_rejoins: reaches the move after the replica rejoins"
  chk "replica_rejoins: 4 snapshots" 4 "$(snapshots)"
  chk "replica_rejoins: 3 waiting polls" 3 "$(count 'decision=wait' "$T/log/runs/run-A.log")"
}

t_replica_pod_starting() {
  local p
  move_env
  export DBSW_CATCHUP_WAIT=30
  # A Pending pod has no IP, so no HAProxy list can name it yet.
  for p in 1 2 3; do pod_set "$p" main-mysql-mysql-1 '.spec.nodeName = "" | del(.status.podIP)'; done
  lag 1 7
  run_sw mysql-move "$W"
  expect_move_ready "replica_pod_starting: reaches the move once the replica reads"
  chk "replica_pod_starting: the starting poll logs the lag it read" 1 "$(count 'decision=wait reason="poll 1: term 7 failed, part=starting lag=7;' "$T/log/runs/run-A.log")"
  chk "replica_pod_starting: 4 snapshots" 4 "$(snapshots)"
  chk "replica_pod_starting: no SQL read of the unscheduled pod" 1 "$(count '^kubectl -n databases exec main-mysql-mysql-1 ' "$STUB_LOG")"
  chk "replica_pod_starting: 3 waiting polls" 3 "$(count 'decision=wait reason="poll [0-9]: term 7 failed, part=starting' "$T/log/runs/run-A.log")"
  move_env
  export DBSW_CATCHUP_WAIT=4
  pod_set "" main-mysql-mysql-1 '.spec.nodeName = ""'
  run_sw mysql-move "$W"
  expect_skip "replica_pod_starting: past DBSW_CATCHUP_WAIT" replica-unhealthy
  # The container is not running, then the SQL read fails: both count as starting.
  move_env
  export DBSW_CATCHUP_WAIT=30
  pod_set 1 main-mysql-mysql-1 '.status.containerStatuses |= map(if .name == "mysql" then .state = {"waiting": {"reason": "PodInitializing"}} else . end)'
  printf '1\n' >"$(fx sql1 1).rc"
  printf '1\n' >"$(fx sql1 2).rc"
  printf '1\n' >"$(fx sql1 3).rc"
  run_sw mysql-move "$W"
  expect_move_ready "replica_pod_starting: container not running, then a failed SQL read"
  chk "replica_pod_starting: 3 snapshots" 3 "$(snapshots)"
  # The rule needs the other pod to be the writer that orchestrator names, on <worker>.
  move_env
  pod_set "" main-mysql-mysql-1 '.spec.nodeName = ""'
  fix_fx orc-master "" orc-master-refreshed.txt
  run_sw mysql-move "$W"
  expect_skip "replica_pod_starting: orchestrator names the starting pod" cannot-read
  move_env
  pod_set "" main-mysql-mysql-0 '.spec.nodeName = ""'
  run_sw mysql-move worker-node
  expect_skip "replica_pod_starting: the writer pod is the one starting" cannot-read
  move_env
  pod_set "" main-mysql-mysql-1 '.spec.nodeName = ""'
  sql_fx 0 "" src="$FQ1" io=ON sql=ON
  run_sw mysql-move "$W"
  expect_skip "replica_pod_starting: the writer replicates from the starting pod" bad-start-state
  move_env
  pod_set "" main-mysql-mysql-1 '.spec.nodeName = ""'
  cordon worker-node
  run_sw mysql-move "$W"
  expect_skip "replica_pod_starting: a HAProxy node is cordoned" node-cordoned
  move_env
  pod_set "" main-mysql-mysql-1 '.spec.nodeName = ""'
  jq_fx orc-audit "" '.[0].IsActive = true'
  run_sw mysql-move "$W"
  expect_skip "replica_pod_starting: a recovery is active" recovery-in-progress
  move_env
  # Term 3 waits only while the replica starts: once it reads, a wrong list skips at once.
  pod_set 1 main-mysql-mysql-1 '.spec.nodeName = "" | del(.status.podIP)'
  fix_fx hap0 2 hap0-refreshed.txt
  run_sw mysql-move "$W"
  expect_skip "replica_pod_starting: the list is wrong once the replica reads" bad-start-state
  chk "replica_pod_starting: the list is wrong once the replica reads: 2 snapshots" 2 "$(snapshots)"
}

t_replica_node_cordoned_during_wait() {
  move_env
  export DBSW_CATCHUP_WAIT=30
  sql_fx 1 "" io=CONNECTING
  cordon worker-node 2
  run_sw mysql-move "$W"
  expect_skip "replica_node_cordoned_during_wait" node-cordoned
  chk "replica_node_cordoned_during_wait: at once, on snapshot 2" 2 "$(snapshots)"
}

t_skip_reason_precedence() {
  move_env
  sql_fx 1 "" ro=0 sro=0
  cordon worker-node
  run_sw mysql-move "$W"
  expect_skip "skip_reason_precedence" bad-start-state
}

t_orc_pod_on_worker_uses_other() {
  move_env
  run_sw mysql-move "$W"
  expect_move_ready "orc_pod_on_worker_uses_other: proceeds"
  chk "orc_pod_on_worker_uses_other: no exec into main-mysql-orc-0 on $W" 0 "$(count '^kubectl -n databases exec main-mysql-orc-0 ' "$STUB_LOG")"
  chk "orc_pod_on_worker_uses_other: 7 reads from main-mysql-orc-1" 7 "$(count '^kubectl -n databases exec main-mysql-orc-1 ' "$STUB_LOG")"
  move_env
  pod_set "" main-mysql-orc-1 '(.status.conditions[] | select(.type == "Ready") | .status) = "False"'
  run_sw mysql-move "$W"
  expect_move_ready "orc_pod_on_worker_uses_other: a not-Ready pod is skipped"
  chk "orc_pod_on_worker_uses_other: reads from main-mysql-orc-2" 7 "$(count '^kubectl -n databases exec main-mysql-orc-2 ' "$STUB_LOG")"
  move_env
  pod_set "" main-mysql-orc-1 '.spec.nodeName = "worker-node-2"'
  pod_set "" main-mysql-orc-2 '.metadata.deletionTimestamp = "2026-11-29T19:35:00Z"'
  run_sw mysql-move "$W"
  expect_skip "orc_pod_on_worker_uses_other: no eligible orc pod" cannot-read
  chk "orc_pod_on_worker_uses_other: no orc exec at all" 0 "$(count '^kubectl -n databases exec main-mysql-orc' "$STUB_LOG")"
}

t_no_orc_answers() {
  local k
  move_env
  for k in raft-health raft-leader raft-state master cluster audit blocked; do printf '1\n' >"$(fx "orc-$k").rc"; done
  run_sw mysql-move "$W"
  expect_skip "no_orc_answers" cannot-read
  move_env
  printf 'wrong\n' >"$T/k/pod/etc/orchestrator/orchestrator-users-secret/orchestrator"
  run_sw mysql-move "$W"
  expect_skip "no_orc_answers: the orchestrator rejects the password" cannot-read
  move_env
  printf 'wrong\n' >"$T/k/pod/etc/mysql/mysql-users-secret/root"
  run_sw mysql-move "$W"
  expect_skip "no_orc_answers: MySQL rejects the password on both pods" cannot-read
}

t_read_error_is_skip() {
  move_env
  printf '1\n' >"$(fx pods 1).rc"
  run_sw mysql-move "$W"
  expect_move_ready "read_error_is_skip: proceeds after one failed pod-list read"
  move_env
  printf '1\n' >"$T/k/pods.2.rc"
  printf '1\n' >"$T/k/pods.3.rc"
  printf '1\n' >"$T/k/pods.4.rc"
  run_sw mysql-move "$W"
  expect_skip "read_error_is_skip: the pod list always fails" cannot-read
  chk "read_error_is_skip: 3 attempts in the snapshot" 4 "$(count '^kubectl -n databases get pods' "$STUB_LOG")"
  move_env
  printf '1\n' >"$(fx sql0).rc"
  run_sw mysql-move "$W"
  expect_skip "read_error_is_skip: the writer's SQL read fails" cannot-read
  chk "read_error_is_skip: the writer's read was tried 3 times" 3 "$(count '^kubectl -n databases exec main-mysql-mysql-0 ' "$STUB_LOG")"
  move_env
  printf '1\t1\n' >"$(fx sql1).out"
  run_sw mysql-check "$W"
  expect_result "read_error_is_skip: a short SQL row in mysql-check" 10 skip cannot-read
}

t_read_uses_remaining_deadline_snapshot() {
  local end_us limit_us
  move_env
  touch "$(fx orc-raft-leader).stall"
  export DBSW_DEADLINE_AT=$(($(now) + 3))
  run_sw mysql-move "$W"
  end_us=$(now_us)
  limit_us=$(((DBSW_DEADLINE_AT + 5) * 1000000 + 500000))
  expect_skip "read_uses_remaining_deadline (snapshot): deadline, not cannot-read" deadline
  chk_true "read_uses_remaining_deadline (snapshot): ended within 5 s of the deadline" test "$end_us" -le "$limit_us"
  chk "read_uses_remaining_deadline (snapshot): no retry after the deadline" 1 "$(count '^kubectl .*/api/raft-leader$' "$STUB_LOG")"
  chk "read_uses_remaining_deadline (snapshot): no read after it" 0 "$(count '^kubectl .*/api/raft-state$' "$STUB_LOG")"
  release_stalls
  move_env
  touch "$(fx orc-raft-leader).stall"
  export DBSW_DEADLINE_AT=$(($(now) + 3))
  run_sw mysql-check "$W"
  expect_result "read_uses_remaining_deadline (snapshot): mysql-check" 10 skip deadline
  chk_true "read_uses_remaining_deadline (snapshot): mysql-check, the raft-leader read stalled" test -e "$T/k/stall.ready"
  chk "read_uses_remaining_deadline (snapshot): mysql-check, one raft-leader read" 1 "$(count '^kubectl .*/api/raft-leader$' "$STUB_LOG")"
  release_stalls
}

t_mysql_check() {
  new_env
  run_sw mysql-check worker-node
  expect_result "mysql_check_elsewhere" 0 no-op no-op
  chk "mysql_check_elsewhere: from= the writer, to= empty" "main-mysql-mysql-0|" "$(field from)|$(field to)"
  new_env
  run_sw mysql-check "$W"
  expect_result "mysql_check_on_worker" 10 skip primary-on-worker
  chk "mysql_check_on_worker: from= the writer" main-mysql-mysql-0 "$(field from)"
  new_env
  printf '1\n' >"$(fx orc-raft-health).rc"
  run_sw mysql-check worker-node
  expect_result "mysql_check_cannot_read" 10 skip cannot-read
  chk "mysql_check: no catch-up wait" 1 "$(snapshots)"
  new_env
  cordon "$W"
  lag "" 12
  run_sw mysql-check "$W"
  expect_result "mysql_check_on_cordoned_worker" 10 skip primary-on-worker
  new_env
  sql_fx 1 "" ro=0 sro=0
  run_sw mysql-check "$W"
  expect_result "mysql_check_on_worker_and_bad_state" 10 skip bad-start-state
  new_env
  pod_set "" main-mysql-mysql-1 '.spec.nodeName = ""'
  run_sw mysql-check "$W"
  expect_result "mysql_check: a starting replica is cannot-read, no wait" 10 skip cannot-read
  chk "mysql_check: a starting replica, one snapshot" 1 "$(snapshots)"
}

# ---------------------------------------------------------------- catch-up loop

t_replica_lagging_waits_then_skips() {
  move_env
  export DBSW_CATCHUP_WAIT=4
  lag "" 12
  run_sw mysql-move "$W"
  expect_skip "replica_lagging_waits_then_skips" replica-unhealthy
  ended_after_bound "replica_lagging_waits_then_skips"
  move_env
  export DBSW_CATCHUP_WAIT=2
  orc_inst "" "$FQ1" '.SecondsBehindMaster = {"Int64": 0, "Valid": false}'
  run_sw mysql-move "$W"
  expect_skip "replica_lagging_waits_then_skips: a NULL lag is not 0" replica-unhealthy
}

t_replica_catches_up() {
  move_env
  export DBSW_CATCHUP_WAIT=30
  lag 1 12
  run_sw mysql-move "$W"
  expect_move_ready "replica_catches_up"
  chk "replica_catches_up: 2 snapshots" 2 "$(snapshots)"
  chk_true "replica_catches_up: the wait logs lag 12" grep -q 'decision=wait reason="poll 1: term 8 failed, part=lag lag=12' "$T/log/runs/run-A.log"
}

t_writer_moves_during_catchup() {
  move_env
  export DBSW_CATCHUP_WAIT=30
  lag 1 12
  use_refreshed 2
  run_sw mysql-move "$W"
  expect_result "writer_moves_during_catchup" 0 no-op no-op
  chk "writer_moves_during_catchup: from= the new writer" main-mysql-mysql-1 "$(field from)"
  chk "writer_moves_during_catchup: 0 changes" 0 "$(changes)"
  chk "writer_moves_during_catchup: 2 snapshots" 2 "$(snapshots)"
}

# Poll 1 lags; from poll 2 on the lag is 0 and IO is CONNECTING. When poll 2 completes, the wrapper
# moves the catch-up bound to the current second, so poll 2 is the last.
t_replica_io_stops_after_catchup() {
  move_env
  lag 1 12
  sql_fx 1 1
  sql_fx 1 "" io=CONNECTING
  # shellcheck disable=SC2016 # shell text for catchup_direct
  catchup_direct 'DBSW_CATCHUP_WAIT=300
    eval "real_$(declare -f read_snapshot)"
    read_snapshot() {
      real_read_snapshot "$@"
      if [[ -n $1 ]]; then bound=$(epoch); fi
    }'
  expect_skip "replica_io_stops_after_catchup" replica-unhealthy
  chk "replica_io_stops_after_catchup: 2 snapshots" 2 "$(snapshots)"
  chk_true "replica_io_stops_after_catchup: the last wait names IO" grep -q 'poll 2: term 7 failed, part=IO=CONNECTING lag=0' <(grep 'decision=wait' "$T/err" | tail -n 1)
}

t_state_changes_during_catchup() {
  move_env
  export DBSW_CATCHUP_WAIT=30
  lag "" 12
  jq_fx orc-audit 2 '.[0].IsActive = true'
  run_sw mysql-move "$W"
  expect_skip "state_changes_during_catchup: a recovery" recovery-in-progress
  chk "state_changes_during_catchup: a recovery, on snapshot 2" 2 "$(snapshots)"
  move_env
  export DBSW_CATCHUP_WAIT=30
  lag "" 12
  cordon "$W" 2
  run_sw mysql-move "$W"
  expect_skip "state_changes_during_catchup: a HAProxy node cordoned" node-cordoned
  chk "state_changes_during_catchup: cordoned, on snapshot 2" 2 "$(snapshots)"
  move_env
  export DBSW_CATCHUP_WAIT=30
  lag "" 12
  printf '1\n' >"$T/k/orc-raft-health.2.rc"
  printf '1\n' >"$T/k/orc-raft-health.3.rc"
  printf '1\n' >"$T/k/orc-raft-health.4.rc"
  run_sw mysql-move "$W"
  expect_skip "state_changes_during_catchup: a read fails in poll 2" cannot-read
}

# The catch-up budget is 300 s, so poll 2 always reaches its stalled read; cut_read then sets the
# bound that cuts it.
t_catchup_bound_cuts_a_poll() {
  move_env
  export DBSW_CATCHUP_WAIT=300
  lag "" 12
  touch "$T/k/orc-raft-leader.2.stall"
  catchup_direct "$(cut_read /api/raft-leader)"
  expect_skip "catchup_bound_cuts_a_poll: the last complete snapshot's code" replica-unhealthy
  cut_checks "catchup_bound_cuts_a_poll"
  chk "catchup_bound_cuts_a_poll: the read's limit is the bound" "$(cat "$T/bound" 2>/dev/null)" "$(cat "$T/cut-limit" 2>/dev/null)"
  release_stalls
  # The bound cuts only the writer's SQL read, the second one: the poll is partial, not failed.
  move_env
  export DBSW_CATCHUP_WAIT=300 WORKER_ARG=worker-node
  use_refreshed ""
  orc_inst "" main-mysql-mysql-0.main-mysql-mysql.databases '.SecondsBehindMaster = {"Int64": 12, "Valid": true}'
  touch "$T/k/sql1.2.stall"
  catchup_direct "$(cut_read ' main-mysql-mysql-1 -c mysql ')"
  unset WORKER_ARG
  expect_skip "catchup_bound_cuts_a_poll: the writer's SQL read cut" replica-unhealthy
  cut_checks "catchup_bound_cuts_a_poll: the writer's SQL read"
  chk "catchup_bound_cuts_a_poll: the writer's read limit is the bound" "$(cat "$T/bound" 2>/dev/null)" "$(cat "$T/cut-limit" 2>/dev/null)"
  release_stalls
  # Attempts 1 and 2 fail at once. At the start of attempt 3 the wrapper moves the bound and that
  # attempt's limit 1 s ahead and gives it a 1 s timeout.
  move_env
  export DBSW_CATCHUP_WAIT=300
  lag "" 12
  printf '1\n' >"$T/k/orc-raft-leader.2.rc"
  printf '1\n' >"$T/k/orc-raft-leader.3.rc"
  touch "$T/k/orc-raft-leader.4.stall"
  # shellcheck disable=SC2016 # shell text for catchup_direct
  catchup_direct '
    eval "real_$(declare -f run_bounded)"
    eval "real_$(declare -f seconds_left)"
    seconds_left() { if [[ -n ${CUT_NOW:-} ]]; then printf 1.000000; else real_seconds_left "$1"; fi; }
    run_bounded() {
      if [[ -n ${bound_at:-} && " $* " == *" /api/raft-leader "* ]]; then
        CUT_SEEN=$((${CUT_SEEN:-0} + 1))
        if ((CUT_SEEN == 3)); then
          bound=$(($(epoch) + 1))
          SNAP_BOUND=$bound
          bound_at=$bound
          limit=$bound
          printf "%s\n" "$bound" >"$T/bound"
          CUT_NOW=1
          real_run_bounded "$limit" "${@:2}"
          CUT_NOW=""
          return 0
        fi
      fi
      real_run_bounded "$@"
    }'
  expect_skip "catchup_bound_cuts_a_poll: attempt 3 cut" replica-unhealthy
  cut_checks "catchup_bound_cuts_a_poll: attempt 3"
  chk "catchup_bound_cuts_a_poll: attempt 3, three raft-leader reads in poll 2" 4 "$(count '^kubectl .*/api/raft-leader$' "$STUB_LOG")"
  release_stalls
}

bound_at() { sed -n 's/.*note="catch-up bound_at=\([0-9]*\)"$/\1/p' "${1:-$T/log/runs/run-A.log}" | head -n 1; }
# ended_after_bound NAME: the last run_sw ended at or after the catch-up bound it logged.
ended_after_bound() {
  local b
  b=$(bound_at)
  chk_true "$1: the catch-up bound is logged (${b:-none})" test -n "$b"
  chk_true "$1: ended at or after the bound" test "$END_US" -ge $((${b:-0} * 1000000))
}
# cut_checks NAME: the stalled read of poll 2 started, the result names the cut, and the call
# ended at or after the bound the wrapper set.
cut_checks() {
  local b
  b=$(cat "$T/bound" 2>/dev/null)
  chk_true "$1: the stalled read started" test -e "$T/k/stall.ready"
  chk_true "$1: the result says the bound ended poll 2" grep -q 'ended during poll 2' "$T/out"
  chk_true "$1: ended at or after the bound ${b:-none}" test -n "$b" -a "$END_US" -ge $((${b:-0} * 1000000))
}
# cut_read PATTERN [DEADLINE-GAP]: shell text for catchup_direct. When poll 2 starts the read whose
# arguments hold PATTERN, the wrapper sets the catch-up bound 1 s ahead and gives that read a
# 1 s timeout, so the read starts and the bound has passed when the timeout ends it. The script
# still chooses the read's limit; $T/cut-limit records it. With DEADLINE-GAP, the overall
# deadline moves to that many seconds after the bound, and the wrapper resumes after it.
cut_read() {
  local pat=$1 gap=${2:-}
  # shellcheck disable=SC2016 # shell text for catchup_direct
  printf '%s' '
    eval "real_$(declare -f read_cmd)"
    eval "real_$(declare -f run_bounded)"
    eval "real_$(declare -f seconds_left)"
    seconds_left() { if [[ -n ${CUT_NOW:-} ]]; then printf 1.000000; else real_seconds_left "$1"; fi; }
    run_bounded() {
      if [[ -n ${CUT_NOW:-} ]]; then printf "%s
" "$1" >"$T/cut-limit"; fi
      real_run_bounded "$@"
      if [[ -n ${CUT_NOW:-} && -n "'"$gap"'" ]]; then
        while (($(epoch) < DBSW_DEADLINE_AT)); do sleep 0.2; done
      fi
    }
    read_cmd() {
      if [[ -n $1 && ! -e $T/bound && " $* " == *"'"$pat"'"* ]]; then
        bound=$(($(epoch) + 1))
        SNAP_BOUND=$bound
        if [[ -n "'"$gap"'" ]]; then DBSW_DEADLINE_AT=$((bound + '"${gap:-0}"')); fi
        printf "%s
" "$bound" >"$T/bound"
        CUT_NOW=1
        real_read_cmd "$bound" "${@:2}"
        CUT_NOW=""
        return 0
      fi
      real_read_cmd "$@"
    }'
}

# PAUSE_TRACE: shell text for a subshell that sourced the script. When read_attempts or
# mysql_catchup asks how much time a pause has left, the answer is the microseconds in
# $T/pause-left, and "pause <us>" goes to $T/pauses. Each sleep the script starts adds
# "sleep <requested seconds>".
# shellcheck disable=SC2016 # shell text that runs in the sourced script
PAUSE_TRACE='
  eval "real_$(declare -f usec_left)"
  usec_left() {
    local v
    case ${FUNCNAME[1]} in
    read_attempts | mysql_catchup)
      v=$(<"$T/pause-left")
      printf "pause %s\n" "$v" >>"$T/pauses"
      ;;
    *) v=$(real_usec_left "$1") ;;
    esac
    printf "%s" "$v"
  }
  nolock() {
    if [[ $1 == sleep ]]; then printf "sleep %s\n" "$2" >>"$T/pauses"; fi
    (unlocked "$@")
  }'
# trace_is NAME WANT: $T/pauses, its lines joined by "|", is WANT.
trace_is() { chk "$1" "$2" "$(tr '\n' '|' 2>/dev/null <"$T/pauses")"; }

# catchup_direct SETUP: runs mysql_catchup in a subshell that sourced the script, so the test sets
# the clock limits right before the call. SETUP is shell text run after init_env. No dispatch
# read comes first, so the snapshot number is the pod-list call number.
catchup_direct() {
  FS_BEFORE=$(fs_state)
  (
    # shellcheck disable=SC1090,SC1091 # the script is sourced from a path known only at run time
    . "$SCRIPT"
    # shellcheck disable=SC2034 # the script's log lines read these globals
    NM_RUN_ID=run-A WORKER=${WORKER_ARG:-$W} CTX_DB=mysql
    init_env
    eval "$1"
    mysql_catchup
  ) >"$T/out" 2>"$T/err"
  RC=$?
  END_US=$(now_us)
}

# After poll 1 the wrapper sets the catch-up bound and the overall deadline to the same second, and
# gives the pause a fixed time left below the 2 s interval. If the pause has 0 left, the deadline
# has passed and the script requests no sleep. If it has 1.234567 s left, the deadline is at most
# 1 s ahead, so the script requests a 1.234567 s sleep and the deadline passes during it.
t_catchup_deadline_in_sleep() {
  local left gap want
  for left in 1234567 0; do
    gap=1
    want="pause 1234567|sleep 1.234567|"
    if ((left == 0)); then
      gap=0
      want="pause 0|"
    fi
    move_env
    export DBSW_POLL_INTERVAL=2
    lag "" 12
    printf '%s\n' "$left" >"$T/pause-left"
    # shellcheck disable=SC2016 # shell text for catchup_direct
    catchup_direct "$PAUSE_TRACE"'
      eval "real_$(declare -f read_snapshot)"
      read_snapshot() {
        real_read_snapshot "$@"
        if [[ -z $1 ]]; then
          bound=$(($(epoch) + '"$gap"'))
          DBSW_DEADLINE_AT=$bound
        fi
      }'
    expect_skip "catchup_deadline_in_sleep ($left us left)" deadline
    chk_true "catchup_deadline_in_sleep ($left us left): the deadline ends the wait" grep -q 'during the catch-up wait' "$T/out"
    chk "catchup_deadline_in_sleep ($left us left): one snapshot" 1 "$(snapshots)"
    trace_is "catchup_deadline_in_sleep ($left us left): the pause and its sleep" "$want"
  done
}

# mysql_catchup's bound is its start, in whole seconds, plus DBSW_CATCHUP_WAIT. The wrapper records
# the second that mysql_catchup's first epoch call returns.
t_catchup_bound_computed() {
  local b started
  move_env
  export DBSW_CATCHUP_WAIT=7
  # shellcheck disable=SC2016 # shell text for catchup_direct
  catchup_direct 'eval "real_$(declare -f epoch)"
    epoch() {
      local v
      v=$(real_epoch)
      if [[ ${FUNCNAME[1]} == mysql_catchup && ! -e $T/started ]]; then printf "%s\n" "$v" >"$T/started"; fi
      printf "%s" "$v"
    }'
  chk "catchup_bound_computed: the catch-up returns" 0 "$RC"
  b=$(bound_at "$T/err")
  started=$(cat "$T/started" 2>/dev/null)
  chk "catchup_bound_computed: bound_at is the start ${started:-none} plus 7" "$((${started:-0} + 7))" "${b:-none}"
}

# Poll 2 resumes only after the catch-up bound and then the later overall deadline have passed.
# The deadline decides, not the bound.
t_catchup_late_resume() {
  move_env
  lag "" 12
  # shellcheck disable=SC2016 # shell text for catchup_direct
  catchup_direct 'DBSW_CATCHUP_WAIT=300
    eval "real_$(declare -f read_snapshot)"
    read_snapshot() {
      if [[ -n $1 ]]; then
        bound=$(($(epoch) - 2))
        DBSW_DEADLINE_AT=$((bound + 1))
        : >"$T/poll2-entered"
        set -- "$bound"
      fi
      real_read_snapshot "$@"
    }'
  expect_skip "catchup_late_resume" deadline
  chk "catchup_late_resume: one complete snapshot" 1 "$(snapshots)"
  chk_true "catchup_late_resume: poll 2 started after both limits passed" test -e "$T/poll2-entered"
  chk_true "catchup_late_resume: poll 2's first read did not start" grep -q 'the pod list: the overall deadline leaves no time' "$T/err"
  # The catch-up bound kills poll 2's raft-leader read, and the script resumes only after the
  # overall deadline, 1 s after the bound.
  move_env
  export DBSW_CATCHUP_WAIT=300
  lag "" 12
  touch "$T/k/orc-raft-leader.2.stall"
  catchup_direct "$(cut_read /api/raft-leader 1)"
  expect_skip "catchup_late_resume: a read the bound killed" deadline
  chk "catchup_late_resume: the killed read's limit is the catch-up bound" "$(cat "$T/bound" 2>/dev/null)" "$(cat "$T/cut-limit" 2>/dev/null)"
  chk_true "catchup_late_resume: the killed read counts as stopped at the deadline" grep -q 'raft-leader from main-mysql-orc-1: stopped at the overall deadline' "$T/err"
  chk_true "catchup_late_resume: the stalled read started" test -e "$T/k/stall.ready"
  release_stalls
}

# When poll 2 completes, the wrapper moves the catch-up bound to the current second, so the
# evaluation starts at or after the bound. In poll 2 the replica has an empty spec.nodeName and a
# recovery is active: the recovery decides, not poll 1's code.
t_catchup_completed_after_bound() {
  local POD_OFFSET=0
  move_env
  lag "" 12
  pod_set 2 main-mysql-mysql-1 '.spec.nodeName = "" | del(.status.podIP)'
  jq_fx orc-audit 2 '.[0].IsActive = true'
  # shellcheck disable=SC2016 # shell text for catchup_direct
  catchup_direct 'DBSW_CATCHUP_WAIT=300
    eval "real_$(declare -f read_snapshot)"
    read_snapshot() {
      real_read_snapshot "$@"
      if [[ -n $1 ]]; then
        printf "%s\n" "$1" >>"$T/returned"
        bound=$(epoch)
      fi
    }'
  expect_skip "catchup_completed_after_bound" recovery-in-progress
  chk "catchup_completed_after_bound: 2 snapshots" 2 "$(snapshots)"
  chk "catchup_completed_after_bound: poll 2 read under the catch-up bound, once" 1 "$(grep -c '^[0-9][0-9]*$' "$T/returned" 2>/dev/null)"
}

t_catchup_poll_logs_term() {
  local lines p
  move_env
  export DBSW_CATCHUP_WAIT=30
  orc_inst 1 "$FQ1" '.IsDowntimed = true | .DowntimeReason = "lost-in-recovery"'
  orc_inst 2 "$FQ1" '.IsDowntimed = true | .DowntimeReason = "lost-in-recovery"'
  run_sw mysql-move "$W"
  expect_move_ready "catchup_poll_logs_term: reaches the move"
  for p in 1 2; do
    lines=$(grep -c "decision=wait reason=\"poll $p: term 7 failed, part=IsDowntimed=true lag=0;" "$T/log/runs/run-A.log")
    chk "catchup_poll_logs_term: poll $p logs term 7, IsDowntimed and the lag once" 1 "$lines"
  done
  chk_true "catchup_poll_logs_term: the wait duration is logged" grep -q 'terms 1-8 hold after [0-9]*s and 3 snapshot' "$T/log/runs/run-A.log"
}

# ---------------------------------------------------------------- move steps 5.1-5.3

t_move_headroom() {
  move_env
  export DBSW_DEADLINE_AT=$(($(now) + 200))
  run_sw mysql-move "$W"
  expect_skip "move_headroom" deadline
  chk_true "move_headroom: refused at step 5.3" grep -q ' step=move-headroom ' "$T/out"
  chk "move_headroom: from= the writer" main-mysql-mysql-0 "$(field from)"
  move_env
  export DBSW_DEADLINE_AT=$(($(now) + 330)) DBSW_MOVE_HEADROOM=320
  run_sw mysql-move "$W"
  expect_move_ready "move_headroom: enough time left"
}

# headroom_at NOW [HEADROOM]: step 5.3 with EPOCHREALTIME frozen at NOW, the deadline at 1300 and
# DBSW_MOVE_HEADROOM HEADROOM (default 300).
headroom_at() {
  (
    # shellcheck disable=SC1090,SC1091 # the script is sourced from a path known only at run time
    . "$SCRIPT"
    # shellcheck disable=SC2030,SC2034 # the script reads these, in this subshell only
    NM_RUN_ID=run-A WORKER=$W CTX_DB=mysql DBSW_DEADLINE_AT=1300 DBSW_MOVE_HEADROOM=${2:-300}
    unset EPOCHREALTIME
    # shellcheck disable=SC2030 # the frozen clock belongs to this subshell only
    EPOCHREALTIME=$1
    check_headroom
    echo "headroom ok"
  ) >"$T/out" 2>"$T/err"
  RC=$?
}

t_move_headroom_boundary() {
  new_env
  headroom_at 1000.000001
  expect_result "move_headroom_boundary: 1 us below the headroom" 10 skip deadline
  chk_true "move_headroom_boundary: below, at step 5.3" grep -q ' step=move-headroom ' "$T/out"
  headroom_at 1000.000000
  chk "move_headroom_boundary: exactly the headroom" "0 headroom ok" "$RC $(cat "$T/out")"
  headroom_at 1300.000000 0
  expect_result "move_headroom_boundary: no headroom, exactly at the deadline" 10 skip deadline
  headroom_at 1300.500000 0
  expect_result "move_headroom_boundary: no headroom, after the deadline" 10 skip deadline
}

t_retry_after_completed_move() {
  move_env
  use_refreshed ""
  run_sw mysql-move "$W"
  expect_result "retry_after_completed_move" 0 no-op no-op
  chk "retry_after_completed_move: from= the new writer" main-mysql-mysql-1 "$(field from)"
  chk "retry_after_completed_move: 0 changes" 0 "$(changes)"
}

t_move_state_block() {
  move_env
  run_sw mysql-move "$W"
  expect_move_ready "move_state_block: reaches the placeholder"
  chk_true "move_state_block: logs the writer" grep -q 'note="state: mysql pod=main-mysql-mysql-0 node=worker-node-2 ip=10.42.2.103 ready read_only=0 super_read_only=0' "$T/log/runs/run-A.log"
  chk_true "move_state_block: logs the orchestrator" grep -q 'note="state: mysql orchestrator pod=main-mysql-orc-1 .* master=main-mysql-mysql-0 ' "$T/log/runs/run-A.log"
  chk_true "move_state_block: logs a HAProxy list" grep -q 'note="state: mysql haproxy pod=main-mysql-haproxy-1 node=worker-node mysql-replicas=10-42-1-172"' "$T/log/runs/run-A.log"
  chk "move_state_block: 0 changes" 0 "$(changes)"
  chk_true "move_state_block: every log line is a step or note line" test "$(grep -cvE "$STEP_RE" "$T/log/runs/run-A.log")" = 0
}

t_marker_other_run_skip_paths() {
  move_env
  touch "$MARK/run-B"
  run_sw mysql-move worker-node
  expect_result "marker_other_run_noop_keeps" 0 no-op no-op
  chk_true "marker_other_run_noop_keeps: marker kept" test -e "$MARK/run-B"
  chk "marker_other_run_noop_keeps: metric 1" 1 "$(metric active)"
  move_env
  touch "$MARK/run-B"
  sql_fx 1 "" ro=0 sro=0
  run_sw mysql-move "$W"
  expect_result "marker_other_run_bad_state" 10 skip bad-start-state
  chk_true "marker_other_run_bad_state: marker kept" test -e "$MARK/run-B"
}

t_log_has_no_password() {
  local f hits=0
  move_env
  run_sw mysql-move "$W"
  expect_move_ready "log_has_no_password: the move reads"
  cp "$T/out" "$T/out.move"
  cp "$T/err" "$T/err.move"
  run_sw mysql-check "$W"
  expect_result "log_has_no_password: mysql-check reads" 10 skip primary-on-worker
  cp "$T/out" "$T/out.check"
  cp "$T/err" "$T/err.check"
  run_sw report
  chk "log_has_no_password: report reads" 0 "$RC"
  chk_true "log_has_no_password: the in-pod mysql ran" grep -q '^pod-mysql ' "$T/k/pod-argv"
  chk_true "log_has_no_password: the in-pod orchestrator-client ran" grep -q '^pod-orchestrator-client ' "$T/k/pod-argv"
  for f in "$T/out" "$T/err" "$T/out.move" "$T/err.move" "$T/out.check" "$T/err.check" "$STUB_LOG" "$T/k/kubectl.argv" "$T"/log/runs/* "$T"/log/results/*; do
    if [[ -f $f ]] && grep -qF -e "$MYSQL_PW" -e "$ORC_PW" "$f"; then hits=$((hits + 1)); fi
  done
  chk "log_has_no_password: no password in stdout, stderr, logs or kubectl argv" 0 "$hits"
  chk "log_has_no_password: the MySQL password is in no in-pod argv" 0 "$(count "$MYSQL_PW" "$T/k/pod-argv")"
}

# Pod 0's row reads writable, then pod 1's SQL read reaches the deadline.
t_deadline_keeps_writer() {
  local c
  for c in mysql-check mysql-move; do
    move_env
    touch "$(fx sql1).stall"
    # shellcheck disable=SC2031 # headroom_at sets its own copy in a subshell; this is the test's
    export DBSW_DEADLINE_AT=$(($(now) + 4))
    run_sw "$c" "$W"
    expect_result "deadline_keeps_writer: $c" 10 skip deadline
    chk "deadline_keeps_writer: $c from= the writer read so far" main-mysql-mysql-0 "$(field from)"
    release_stalls
  done
}

# Each first reply passes the dispatch validator but not the snapshot's; the retry is valid.
t_snapshot_pod_list_retry() {
  local name prog
  while IFS='|' read -r name prog; do
    move_env
    export DBSW_CATCHUP_WAIT=5
    jq "(.items[] | select(.metadata.name == \"main-mysql-mysql-1\")) |= ($prog)" "$FIX/pods.json" >"$(fx pods 1).out"
    run_sw mysql-move "$W"
    expect_move_ready "snapshot_pod_list_retry: $name"
    chk "snapshot_pod_list_retry: $name, read again" 3 "$(count '^kubectl -n databases get pods' "$STUB_LOG")"
    chk "snapshot_pod_list_retry: $name, one snapshot" 1 "$(snapshots)"
  done <<'EOF'
an IP octet above 255|.status.podIP = "10.42.1.256"
state.running is false|.status.containerStatuses |= map(if .name == "mysql" then .state = {"running": false} else . end)
a MySQL pod name with a suffix|.metadata.name = "main-mysql-mysql-1x"
a Ready status that is not a string|(.status.conditions[] | select(.type == "Ready") | .status) = true
EOF
}

t_orc_master_lines() {
  move_env
  printf 'main-mysql-mysql-0.main-mysql-mysql.databases:3306\n\n' >"$(fx orc-master).out"
  run_sw mysql-move "$W"
  expect_skip "orc_master_lines: the line and a blank line" cannot-read
  chk "orc_master_lines: the read was tried 3 times" 3 "$(count '^kubectl .* which-cluster-master ' "$STUB_LOG")"
  move_env
  printf 'main-mysql-mysql-0.main-mysql-mysql.databases:3306' >"$(fx orc-master).out"
  run_sw mysql-move "$W"
  expect_move_ready "orc_master_lines: the line without a newline"
}

# An authenticated read fails, and the client prints a credential on stderr or in its reply.
t_read_failure_hides_reply() {
  local name key mode label status pw f hits
  while IFS='|' read -r name key mode label status; do
    move_env
    pw=$MYSQL_PW
    if [[ $key == orc-* ]]; then pw=$ORC_PW; fi
    case $mode in
    reply) printf '"%s"\n' "$pw" >"$(fx "$key").out" ;;
    nul) printf '"%s\0"\n' "$pw" >"$(fx "$key").out" ;;
    stderr)
      printf 'auth as root:%s failed\n' "$pw" >"$(fx "$key").err"
      printf '1\n' >"$(fx "$key").rc"
      ;;
    esac
    run_sw mysql-move "$W"
    expect_skip "read_failure_hides_reply: $name" cannot-read
    hits=0
    for f in "$T/out" "$T/err" "$T"/log/runs/*; do
      if [[ -f $f ]] && grep -qF -- "$pw" "$f"; then hits=$((hits + 1)); fi
    done
    chk "read_failure_hides_reply: $name, no credential in stdout, stderr or the log" 0 "$hits"
    chk_true "read_failure_hides_reply: $name, the log names the read and its status only" \
      grep -qE "note=\"attempt 3 of $label started_at=[0-9]+ failed: $status\"$" "$T/log/runs/run-A.log"
  done <<'EOF'
mysql invalid reply|sql0|reply|the SQL state of main-mysql-mysql-0|status 0: invalid reply
mysql stderr|sql0|stderr|the SQL state of main-mysql-mysql-0|status 1
mysql reply with a NUL byte|sql0|nul|the SQL state of main-mysql-mysql-0|status 0: the reply holds a NUL byte or cannot be read
curl invalid reply|orc-raft-health|reply|orchestrator /api/raft-health from main-mysql-orc-1|status 0: invalid reply
curl stderr|orc-raft-health|stderr|orchestrator /api/raft-health from main-mysql-orc-1|status 1
orchestrator-client invalid reply|orc-master|reply|the orchestrator master from main-mysql-orc-1|status 0: invalid reply
orchestrator-client stderr|orc-master|stderr|the orchestrator master from main-mysql-orc-1|status 1
EOF
}

# changes() sees argument boundaries and newlines: each call below logs, space-joined, the
# same text as an allowed read.
t_changes_sees_argv() {
  new_env
  FS_BEFORE=$(fs_state)
  kubectl -n 'databases get' pods -o json >/dev/null 2>&1
  chk "changes_sees_argv: a changed argument boundary is a change" 1 "$(changes)"
  new_env
  FS_BEFORE=$(fs_state)
  kubectl -n databases get pods -o $'json\nkubectl get nodes -o json' >/dev/null 2>&1
  chk "changes_sees_argv: an embedded newline is a change" 1 "$(changes)"
  new_env
  FS_BEFORE=$(fs_state)
  kubectl -n databases get pods -o json >/dev/null 2>&1
  chk "changes_sees_argv: an allowed read is no change" 0 "$(changes)"
}

# A valid reply that ends in 20000 newlines: stripping them must take linear time.
t_reply_trailing_newlines() {
  local nl
  new_env
  printf -v nl '%*s' 20000 ''
  {
    cat "$FIX/pods.json"
    printf '%s' "${nl// /$'\n'}"
  } >"$T/k/pods.1.out"
  run_sw pg-check worker-node
  expect_proceeds "reply_trailing_newlines: the reply is valid"
  chk "reply_trailing_newlines: valid at the first read" 1 "$(count '^kubectl -n databases get pods' "$STUB_LOG")"
  chk_true "reply_trailing_newlines: fast ($ELAPSED s)" test "$ELAPSED" -le 6
}

t_poll_interval_validation() {
  local v
  for v in 0 -1 2.5 abc 1.1234567 2.000001; do
    new_env
    DBSW_POLL_INTERVAL=$v run_sw mysql-check worker-node
    expect_refusal "poll_interval_validation: '$v' refused" 2 "DBSW_POLL_INTERVAL"
  done
  for v in 2 0.1 0.000001; do
    new_env
    DBSW_POLL_INTERVAL=$v run_sw mysql-check worker-node
    expect_proceeds "poll_interval_validation: '$v' accepted"
  done
}

sleeps() { sed -n 's/^sleep //p' "$STUB_LOG" | tr '\n' '|'; }

# events: L for each pod-list read, S for each SQL read, P for each sleep, in STUB_LOG order.
events() {
  awk '$1 == "sleep" { printf "P" }
    /^kubectl -n databases get pods -o json$/ { printf "L" }
    /^kubectl -n databases exec main-mysql-mysql-[0-9]+ / { printf "S" }' "$STUB_LOG"
}

# Production pauses 2 s between read attempts and between catch-up polls; the harness's default
# DBSW_POLL_INTERVAL of 0.1 replaces both.

t_poll_interval() {
  local iv want
  for iv in default 0.1; do
    want=2.000000
    new_env
    if [[ $iv == default ]]; then unset DBSW_POLL_INTERVAL; else want=0.100000; fi
    printf '1\n' >"$T/k/pods.1.rc"
    printf '1\n' >"$T/k/pods.2.rc"
    PATH="$STUBS/log-sleep:$PATH" run_sw pg-check worker-node
    expect_proceeds "poll_interval ($iv): the third read attempt succeeds"
    chk "poll_interval ($iv): the pauses between read attempts" "$want|$want|" "$(sleeps)"
    chk "poll_interval ($iv): read, pause, read, pause, read" LPLPL "$(events)"
    if [[ $iv == default ]]; then
      chk_true "poll_interval (default): 4 s of pauses ($ELAPSED s)" test "$ELAPSED" -ge 4
    fi
    move_env
    if [[ $iv == default ]]; then unset DBSW_POLL_INTERVAL; fi
    lag 1 12
    PATH="$STUBS/log-sleep:$PATH" run_sw mysql-move "$W"
    expect_move_ready "poll_interval ($iv): poll 2 holds"
    chk "poll_interval ($iv): the pause between polls" "$want|" "$(sleeps)"
    # Dispatch's pod list, then poll 1 from its pod list to its two SQL reads, the pause, poll 2.
    chk "poll_interval ($iv): poll 1, pause, poll 2" LLSSPLSS "$(events)"
    if [[ $iv == default ]]; then
      chk_true "poll_interval (default): 2 s between polls ($ELAPSED s)" test "$ELAPSED" -ge 2
    fi
  done
  local left gap want
  for left in 1234567 0; do
    gap=1
    want="pause 1234567|sleep 1.234567|"
    if ((left == 0)); then
      gap=0
      want="pause 0|"
    fi
    # Every pod-list read fails. After attempt 1 the wrapper sets the deadline at most GAP s ahead;
    # the pause before attempt 2 gets LEFT us left.
    new_env
    unset DBSW_POLL_INTERVAL
    printf '1\n' >"$T/k/pods.rc"
    rm "$T/k/pods.out"
    printf '%s\n' "$left" >"$T/pause-left"
    (
      # shellcheck disable=SC1090,SC1091 # the script is sourced from a path known only at run time
      . "$SCRIPT"
      eval "$PAUSE_TRACE"
      # shellcheck disable=SC2030 # the script reads this copy, in this subshell only
      DBSW_DEADLINE_AT=$(($(epoch) + 600))
      eval "real_$(declare -f run_bounded)"
      # shellcheck disable=SC2329 # read_cmd calls it
      run_bounded() {
        real_run_bounded "$@"
        if [[ ! -e $T/limit ]]; then
          # shellcheck disable=SC2030 # the script reads this copy, in this subshell only
          DBSW_DEADLINE_AT=$(($(epoch) + gap))
          : >"$T/limit"
        fi
      }
      read_cmd '' valid_pod_list kubectl -n databases get pods -o json
      printf '%s' "$READ_RESULT" >"$T/result"
    ) 2>"$T/err"
    chk "poll_interval: a read retry, $left us left: deadline" deadline "$(cat "$T/result" 2>/dev/null)"
    trace_is "poll_interval: a read retry, $left us left: the pause and its sleep" "$want"
    # The replica always lags. After poll 1 the wrapper sets the catch-up bound at most GAP s ahead;
    # the pause before poll 2 gets LEFT us left.
    move_env
    unset DBSW_POLL_INTERVAL
    lag "" 12
    printf '%s\n' "$left" >"$T/pause-left"
    # shellcheck disable=SC2016 # shell text for catchup_direct
    catchup_direct "$PAUSE_TRACE"'
      eval "real_$(declare -f read_snapshot)"
      read_snapshot() {
        real_read_snapshot "$@"
        if [[ -z $1 ]]; then bound=$(($(epoch) + '"$gap"')); fi
      }'
    expect_skip "poll_interval: a catch-up poll, $left us left" replica-unhealthy
    trace_is "poll_interval: a catch-up poll, $left us left: the pause and its sleep" "$want"
  done
}

t_report_mysql() {
  new_env
  run_sw report
  chk "report_mysql: exit 0" 0 "$RC"
  chk_true "report_mysql: the writer line" grep -q '^mysql pod=main-mysql-mysql-0 node=worker-node-2 .* read_only=0 super_read_only=0 ' "$T/out"
  chk_true "report_mysql: the replica's lag and downtime" grep -q '^mysql pod=main-mysql-mysql-1 .* io=ON sql=ON downtimed=false lag=0$' "$T/out"
  chk_true "report_mysql: terms 1-4" grep -q '^mysql terms 1-4: ok ' "$T/out"
  chk_true "report_mysql: the Postgres placeholder" grep -qx 'postgres: not implemented yet (Task 2)' "$T/out"
  new_env
  printf '1\n' >"$(fx orc-audit).rc"
  run_sw report
  chk "report_mysql: a failed read exits 3" 3 "$RC"
  chk_true "report_mysql: a failed read is named" grep -q '^mysql terms 1-4: cannot-read ' "$T/out"
  new_env
  touch "$(fx sql0).stall"
  # shellcheck disable=SC2031 # t_poll_interval sets its own copy in a subshell; this is the test's
  export DBSW_DEADLINE_AT=$(($(now) + 3))
  run_sw report
  chk "report_mysql: the deadline during a read exits 3" 3 "$RC"
  chk_true "report_mysql: the deadline is named" grep -q '^mysql: deadline' "$T/out"
  release_stalls
  new_env
  sql_fx 1 "" ro=0 sro=0
  run_sw report
  chk "report_mysql: a bad state still reads, exit 0" 0 "$RC"
  chk_true "report_mysql: the bad state is named" grep -q '^mysql terms 1-4: bad-start-state ' "$T/out"
}

TESTS=(
  t_usage t_bad_run_id t_clear_stop_bad_arg t_pg_wait_bad_before t_pg_wait_bad_before_same_run_marker
  t_env_validation t_not_root_refused t_not_root_with_same_run_marker t_log_unwritable
  t_marker_outranks_log t_marker_same_run_blocks t_marker_dir_unlistable t_marker_dir_missing
  t_marker_tmp_ignored t_marker_other_run_logged t_deadline_expired_at_start
  t_alive_rejects_zombie t_read_uses_remaining_deadline t_read_ignores_term t_read_orphan_keeps_stdout t_read_late_writer
  t_ctrl_c_ends_read t_run_bounded_no_time t_old_bash_refused t_killed_in_metric_wait
  t_killed_in_prune t_read_changed_after_check t_read_deadline_on_temp_failure
  t_worker_read_retry t_pending_replica t_worker_read_fails t_worker_read_invalid
  t_unknown_worker t_lock_busy t_deadline_shorter_than_lock_wait t_flock_error
  t_lock_free_status_passes_through t_lock_error_status t_marker_appears_during_lock_wait
  t_check7_under_lock t_killed_with_read_stalled t_second_caller_waits t_write_marker
  t_read_commands_skip_lock t_publish_metric_under_held_lock
  t_phase2_caller_not_refused t_ms_idle t_ms_busy_states t_ms_contract t_ms_stalls
  t_ms_unit_unreadable t_ms_busy_and_unknown t_ms_flag t_clear_stop t_clear_stop_metric_lock_held
  t_clear_stop_while_pending t_clear_stop_expired_deadline t_clear_stop_removal_fails
  t_publish_metric_values t_metric_lock_held_at_start t_publish_serialized
  t_marker_appears_during_publication t_second_listing_fails t_metric_file_is_directory t_report
  t_standalone_publication_count t_log_mode t_log_line_format t_log_pruned
  t_primary_elsewhere_noop t_primary_elsewhere_noop_cordoned t_missing_pod t_empty_node_name
  t_raft_reads t_recovery_payload t_orc_sql_disagree t_term2_writer t_replica_writable
  t_replica_mixed_flags t_haproxy_stale_before_move t_recovery_active t_blocked_recoveries
  t_term6_cordoned t_replica_term7 t_replica_rejoins t_replica_pod_starting
  t_replica_node_cordoned_during_wait t_skip_reason_precedence t_orc_pod_on_worker_uses_other
  t_no_orc_answers t_read_error_is_skip t_read_uses_remaining_deadline_snapshot t_mysql_check
  t_replica_lagging_waits_then_skips t_replica_catches_up t_writer_moves_during_catchup
  t_replica_io_stops_after_catchup t_state_changes_during_catchup t_catchup_bound_cuts_a_poll
  t_catchup_poll_logs_term t_move_headroom t_retry_after_completed_move t_move_state_block
  t_marker_other_run_skip_paths t_log_has_no_password t_report_mysql
  t_orc_http_error t_orc_replica_record t_catchup_deadline_in_sleep t_catchup_completed_after_bound
  t_move_headroom_boundary t_deadline_keeps_writer t_snapshot_pod_list_retry t_orc_master_lines
  t_read_failure_hides_reply t_catchup_late_resume t_changes_sees_argv t_reply_trailing_newlines
  t_poll_interval_validation t_poll_interval t_catchup_bound_computed
)

if (($#)); then TESTS=("$@"); fi
for t in "${TESTS[@]}"; do "$t"; done

echo "---- $pass passed, $fail failed ----"
for f in "${FAILED[@]}"; do echo "  failed: $f"; done
[[ $fail -eq 0 ]]
