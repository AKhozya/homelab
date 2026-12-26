#!/usr/bin/env bash
# Offline harness for db-switchover.sh and maintenance-state.sh. Stubs kubectl, flock, timeout, id
# and systemctl on PATH (tests/stubs) and sets KUBECONFIG=/nonexistent, so no call reaches a
# cluster. Each test gets its own temp tree, passed to the script through the DBSW_* variables.
# new_env sets DBSW_POLL_INTERVAL=0.1, so read retries and catch-up polls pause 0.1 s, not the
# production 2 s; t_poll_interval checks the 2 s, and t_catchup_deadline_in_sleep uses it.
# Needs: bash 5.2+ (run_watched's waits; see its contract; the script itself needs 5.0), jq, perl,
# GNU timeout (`gnutimeout`, `gtimeout` or `timeout`). Run as a normal user: the permission tests (unwritable
# and mode-0000 directories) mean nothing as root.
# Run: bash node-maintenance/ansible/roles/db_switchover/tests/test-db-switchover.sh
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SCRIPT="$HERE/../files/db-switchover.sh"
MS="$HERE/../files/maintenance-state.sh"
FIX="$HERE/fixtures"
STUBS="$HERE/stubs"

if [ "${BASH_VERSINFO[0]:-0}" -lt 5 ] || { [ "${BASH_VERSINFO[0]}" -eq 5 ] && [ "${BASH_VERSINFO[1]:-0}" -lt 2 ]; }; then
  echo "the harness needs bash 5.2 or later, not ${BASH_VERSION:-unknown}" >&2
  exit 1
fi
if [[ $EUID -eq 0 ]]; then
  echo "run as a non-root user: root ignores the file modes the permission tests set" >&2
  exit 1
fi
# The PATH this harness started with; t_harness_exit_kills_run starts a second harness with it.
HARNESS_PATH=$PATH
REAL_PERL="$(command -v perl)" || {
  echo "perl is required" >&2
  exit 1
}
# The nodes run GNU timeout. uutils timeout, the default `timeout` on Ubuntu 26.04, exits 124 on a
# SIGINT instead of dying from it, so the script would retry a read after a Ctrl-C.
STUB_REAL_TIMEOUT="$(command -v gnutimeout || command -v gtimeout || command -v timeout)" || {
  echo "GNU timeout (gnutimeout, gtimeout or timeout) is required" >&2
  exit 1
}
if [[ $("$STUB_REAL_TIMEOUT" --version 2>/dev/null) != *"GNU coreutils"* ]]; then
  echo "$STUB_REAL_TIMEOUT is not GNU timeout" >&2
  exit 1
fi
command -v jq >/dev/null || {
  echo "jq is required" >&2
  exit 1
}

# Physical path: the flock stub logs the path the fd resolves to (/private/var on macOS). The
# template names TMPDIR, because macOS mktemp -d without one ignores it.
if ! tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/db-switchover-test.XXXXXX")"; then
  echo "mktemp -d failed" >&2
  exit 1
fi
if ! ROOT="$(cd -P "$tmp_root" && pwd)" || [[ -z $ROOT || $ROOT == / ]]; then
  echo "cannot resolve the physical path of $tmp_root" >&2
  rm -rf "$tmp_root"
  exit 1
fi
RUN_SUP='' RUN_SF='' RUN_SEQ=0 RUN_ACTIVE='' SUP_LINE='' JOBS_L=() CLEANUP_HOOK=''
# jobs_l: sets JOBS_L to the lines of `jobs -l`. A command substitution lists this shell's
# running jobs and writes no file, so a full or read-only disk cannot hide a job; a later
# `wait -n` still names a job that had ended (bash 5.2.21 and 5.3.20). It forks, so run_sup must
# not call it. The EXIT trap calls it, so it is defined before the trap.
jobs_l() {
  local rest
  JOBS_L=()
  rest=$(jobs -l)
  while [[ -n $rest ]]; do
    JOBS_L+=("${rest%%$'\n'*}")
    if [[ $rest == *$'\n'* ]]; then rest=${rest#*$'\n'}; else rest=''; fi
  done
}
# ENV_TEST[T]: the test that made test directory T, so sync_check can name it after it ended.
declare -A ENV_TEST=()
# cleanup sends TERM, then CONT, through a job spec to every job of this shell, so the signals reach
# only children that bash has not reaped, and then waits for them. A stopped job keeps a TERM
# pending until it gets CONT, and `jobs -l` lists it as Running, because the harness has no job
# control (bash 5.2.21 and 5.3.20). A supervisor (run_watched) ends its run and timer on that TERM.
# A background script that waits on a stub stall acts on its TERM once the stall ends, so cleanup
# first writes the current test's release file. Each of the other jobs (holders, FIFO readers,
# watchdogs, the second harness's perl parent) ends on TERM.
cleanup() {
  local l
  if [[ -n ${T:-} && -d $T/k ]]; then : >"$T/k/release" 2>/dev/null; fi
  jobs_l
  for l in "${JOBS_L[@]}"; do
    if [[ $l =~ ^\[([0-9]+)\] ]]; then
      kill -TERM "%${BASH_REMATCH[1]}" 2>/dev/null
      kill -CONT "%${BASH_REMATCH[1]}" 2>/dev/null
    fi
  done
  # CLEANUP_HOOK: test only; exit_fixture sets it to check a stopped job before the wait. It runs
  # in the harness, not in a supervisor, so it may run external commands.
  if [[ -n $CLEANUP_HOOK ]]; then eval "$CLEANUP_HOOK"; fi
  while :; do
    wait
    (($? > 128)) || break
  done
  chmod -R u+rwx "$ROOT" 2>/dev/null
  rm -rf "$ROOT"
}
trap cleanup EXIT

mkdir -p "$ROOT/bin" "$ROOT/sup"
# macOS shim: the script targets Linux and reads marker mtimes and the list's size with GNU
# `stat -c %Y` and `stat -c %s`.
if ! stat -c %Y / >/dev/null 2>&1; then
  cat >"$ROOT/bin/stat" <<'EOF'
#!/usr/bin/env bash
args=()
while (($#)); do
  case $1 in
    -c)
      case $2 in
        %Y) args+=(-f %m) ;;
        %s) args+=(-f %z) ;;
        *)
          echo "stat shim: unsupported format $2" >&2
          exit 1
          ;;
      esac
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
# The lost-transactions query around the old primary's GTID set.
# shellcheck disable=SC2089 # the quotes belong to the SQL text
H_LOST_SQL_A="SELECT IFNULL(NULLIF(REPLACE(GTID_SUBTRACT('"
# shellcheck disable=SC2089
H_LOST_SQL_B="', @@gtid_executed), CHAR(10), ''), ''), '-')"
# Every read a snapshot or a move may make, quoted as the stub kubectl logs it in kubectl.argv,
# with the pod number replaced by N.
# The harness's own copy of the script's replication query, so a change to either fails.
STUB_PG_SQL='select application_name, state from pg_stat_replication'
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
  qline -n databases exec main-mysql-mysql-N -c mysql -- bash -c "$H_IN_POD" in-pod /etc/mysql/mysql-users-secret/root \
    -uroot -N -B -e "${H_LOST_SQL_A}GTIDS$H_LOST_SQL_B"
  qline -n databases get endpointslices -l kubernetes.io/service-name=main-mysql-mysql-primary -o json
  qline -n databases get clusters.postgresql.cnpg.io main-postgres -o json
  qline -n databases exec main-postgres-N -c postgres -- psql -XAtq -v ON_ERROR_STOP=1 -F '|' -c "$STUB_PG_SQL"
} >"$READS_ALLOW"

# pods-refreshed.json: pods.json with the three pods that the takeover and the HAProxy refresh
# changed, from their capture. endpointslices-refreshed.json: the endpoint moved to the new master.
# The other lists are pods.json after the first and the second HAProxy delete, with
# main-mysql-haproxy-0, then both HAProxy pods, taken from pods-refreshed.json (new UIDs and IPs, Ready).
DERIVED="$ROOT/derived"
mkdir -p "$DERIVED"
# swap_pods SRC REPLACEMENT-SOURCE POD...: if either file does not hold a named pod exactly once, it
# fails. Otherwise a missing pod would only make the built list shorter.
swap_pods() {
  local src=$1 from=$2
  shift 2
  # shellcheck disable=SC2016 # a jq program, not shell
  jq -e --slurpfile r "$from" --args '$ARGS.positional as $names
    | ((., $r[0]) | [.items[].metadata.name] as $have | $names[] as $n | [$have[] | select(. == $n)] | length
      | if . == 1 then empty else error("\($n): \(.) entries") end),
      (.items |= map(.metadata.name as $n | if ($names | index($n)) then ($r[0].items[] | select(.metadata.name == $n)) else . end))' \
    "$@" <"$src"
}
if ! swap_pods "$FIX/pods.json" "$FIX/pods-changed.json" main-mysql-haproxy-0 main-mysql-haproxy-1 main-mysql-mysql-1 >"$DERIVED/pods-refreshed.json" ||
  ! jq '.items[0].endpoints[0] |= (.addresses = ["10.42.1.172"] | .nodeName = "worker-node" | .targetRef.name = "main-mysql-mysql-1"
    | .targetRef.uid = "b71ed770-e8b2-4918-9338-f8c218870ade")' "$FIX/endpointslices.json" >"$DERIVED/endpointslices-refreshed.json" ||
  ! swap_pods "$FIX/pods.json" "$DERIVED/pods-refreshed.json" main-mysql-haproxy-0 >"$DERIVED/pods-del1.json" ||
  ! swap_pods "$FIX/pods.json" "$DERIVED/pods-refreshed.json" main-mysql-haproxy-0 main-mysql-haproxy-1 >"$DERIVED/pods-del2.json" ||
  ! swap_pods "$DERIVED/pods-refreshed.json" "$FIX/pods.json" main-mysql-haproxy-0 >"$DERIVED/pods-back-del1.json" ||
  ! swap_pods "$DERIVED/pods-refreshed.json" "$FIX/pods.json" main-mysql-haproxy-0 main-mysql-haproxy-1 >"$DERIVED/pods-back-del2.json"; then
  echo "cannot build the derived pod and endpoint lists" >&2
  exit 1
fi

STUB_REAL_PERL=$REAL_PERL
STUB_REAL_SLEEP="$(command -v sleep)"
STUB_STATE_SQL=$H_STATE_SQL
STUB_LOST_SQL_A=$H_LOST_SQL_A
STUB_LOST_SQL_B=$H_LOST_SQL_B
# shellcheck disable=SC2090 # the fake mysql compares the exported text, quotes included
export PATH="$STUBS:$ROOT/bin:$PATH" KUBECONFIG=/nonexistent STUB_REAL_TIMEOUT STUB_REAL_PERL STUB_REAL_SLEEP \
  STUB_STATE_SQL STUB_LOST_SQL_A STUB_LOST_SQL_B STUB_PG_SQL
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
  local f
  T="$(mktemp -d "$ROOT/t.XXXXXX")"
  ENV_TEST[$T]='?'
  for f in "${FUNCNAME[@]}"; do
    if [[ $f == t_* ]]; then
      ENV_TEST[$T]=$f
      break
    fi
  done
  mkdir -p "$T/log/runs" "$T/log/results" "$T/state/db-switchover-stop" "$T/metric" "$T/k"
  MARK="$T/state/db-switchover-stop"
  METRIC="$T/metric/node_maintenance_db_switchover_stop.prom"
  export DBSW_LOG_DIR="$T/log" DBSW_STATE_DIR="$T/state" DBSW_METRIC_FILE="$METRIC"
  export DBSW_LOCK_FILE="$T/node-maintenance.lock" NM_RUN_ID=run-A
  export STUB_LOG="$T/stub.log" STUB_K="$T/k" STUB_UID=0 STUB_PHASE1=inactive STUB_PHASE2=inactive
  unset DBSW_LOCK_HELD DBSW_DEADLINE_AT DBSW_CATCHUP_WAIT DBSW_MOVE_HEADROOM DBSW_TAKEOVER_WAIT \
    DBSW_ENDPOINT_WAIT DBSW_HAPROXY_WAIT DBSW_PG_WAIT DBSW_PG_REJOIN_WAIT STUB_FLOCK_MODE STUB_FLOCK_PRE STUB_FLOCK_STATUS \
    STUB_MLOCK_PRE STUB_MLOCK_NOEXPIRE STUB_TRACE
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
  cp "$FIX/endpointslices.json" "$T/k/endpointslices.out"
  cp "$FIX/pg-cluster.json" "$T/k/pgcluster.out"
  cp "$FIX/pg-repl.txt" "$T/k/pg12.out"
  stage_move forward
  mkdir -p "$T/k/pod/etc/mysql/mysql-users-secret" "$T/k/pod/etc/orchestrator/orchestrator-users-secret"
  export STUB_MYSQL_PW=$MYSQL_PW STUB_ORC_PW=$ORC_PW
  printf '%s\n' "$MYSQL_PW" >"$T/k/pod/etc/mysql/mysql-users-secret/root"
  printf '%s\n' "$ORC_PW" >"$T/k/pod/etc/orchestrator/orchestrator-users-secret/orchestrator"
}

# stage_move forward|back: the takeover's reply, and the stub answers after the takeover ("taken")
# and after each HAProxy delete ("del1", "del2"), the reply to the downtime of the old primary, and
# the new primary's answer that it lacks no transaction (the old one has no answer), for a move from main-mysql-mysql-0 to
# main-mysql-mysql-1 (forward) or back. "taken": orchestrator names the new master, the SQL rows
# swap roles and the primary Service lists the new master; the pods and HAProxy lists stay as they
# were. After each delete, that HAProxy pod has a new UID and its list names the old master. A key
# with a stage answer uses it in that stage; a key without one falls back to the default answer,
# so a test that edits a default answer also changes the reads of keys that no stage answers.
stage_move() {
  local s new_w=1 old_w=0 pods=pods hap=hap ref=-refreshed
  if [[ $1 == back ]]; then
    new_w=0 old_w=1 pods=pods-back ref=''
  fi
  sed "s/^main-mysql-mysql-1\./main-mysql-mysql-$new_w./" "$FIX/takeover-reply.txt" >"$T/k/orc-takeover.out"
  # The real client answers begin-downtime and the takeover in the same form, host:port.
  sed "s/^main-mysql-mysql-1\./main-mysql-mysql-$old_w./" "$FIX/takeover-reply.txt" >"$T/k/orc-downtime.out"
  rm -f "$T/k"/lost?.out
  printf -- '-\n' >"$T/k/lost$new_w.out"
  rm -rf "$T/k/taken" "$T/k/del1" "$T/k/del2"
  for s in taken del1 del2; do
    mkdir "$T/k/$s"
    if [[ $1 == back ]]; then
      cp "$FIX/orc-master.txt" "$T/k/$s/orc-master.out"
      cp "$FIX/orc-cluster.json" "$T/k/$s/orc-cluster.out"
      cp "$FIX/endpointslices.json" "$T/k/$s/endpointslices.out"
    else
      cp "$FIX/orc-master-refreshed.txt" "$T/k/$s/orc-master.out"
      cp "$FIX/orc-cluster-refreshed.json" "$T/k/$s/orc-cluster.out"
      cp "$DERIVED/endpointslices-refreshed.json" "$T/k/$s/endpointslices.out"
    fi
    cp "$FIX/sql-writer.tsv" "$T/k/$s/sql$new_w.out"
    cp "$FIX/sql-replica-of-$new_w.tsv" "$T/k/$s/sql$old_w.out"
  done
  cp "$DERIVED/$pods-del1.json" "$T/k/del1/pods.out"
  cp "$DERIVED/$pods-del2.json" "$T/k/del2/pods.out"
  cp "$FIX/${hap}0$ref.txt" "$T/k/del1/hap0.out"
  cp "$FIX/${hap}0$ref.txt" "$T/k/del2/hap0.out"
  cp "$FIX/${hap}1$ref.txt" "$T/k/del2/hap1.out"
}
# reset_stage: the cluster as before the takeover, with fresh call counts, for a second move in
# one test.
reset_stage() {
  rm -f "$T/k/stage" "$T/k/deletes" "$T/k"/*.count "$T/k"/*/*.count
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
  cp "$DERIVED/pods-refreshed.json" "$(fx pods "$1").out"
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
# changes: kubectl calls that are neither exactly an allowed read nor the downtime of the old
# primary, which expires by itself and which downtime_calls counts; a takeover tried inside a pod, and
# 1 more if the last run_sw changed a marker or a results file. A move's takeover counts twice,
# once as a kubectl call and once inside the pod, so a full move counts 5: the takeover twice,
# two deletes, and the results file. takeover_calls and delete_calls count each kind exactly.
changes() {
  local n=0
  if [[ -f $T/k/kubectl.argv ]]; then
    n=$(sed -E -e 's/^(-n databases exec main-mysql-(orc|mysql|haproxy))-[0-9]+ /\1-N /' \
      -e 's/^(-n databases exec main-postgres)-[0-9]+ /\1-N /' \
      -e "s/(GTID_SUBTRACT\\\\\(\\\\')[^']*(\\\\')/\1GTIDS\2/" "$T/k/kubectl.argv" |
      grep -v ' orc -c begin-downtime -i ' |
      grep -cvxF -f "$READS_ALLOW")
  fi
  n=$((n + $(count 'takeover' "$T/k/pod-argv")))
  if [[ $(fs_state) != "$FS_BEFORE" ]]; then n=$((n + 1)); fi
  echo "$n"
}
# takeover_calls, delete_calls: kubectl calls that run a takeover, or delete a pod.
takeover_calls() { count 'graceful-master-takeover-auto' "$T/k/kubectl.argv"; }
downtime_calls() { count ' -c begin-downtime ' "$T/k/kubectl.argv"; }
# count_pre PATTERN: stub log lines before the takeover that match the extended regex; the reads
# of steps 5.8-5.10 come after it.
count_pre() {
  awk '/graceful-master-takeover-auto/ { exit } { print }' "$STUB_LOG" | grep -cE -- "$1" || true
}
delete_calls() { count '^delete ' "$T/k/kubectl.argv"; }
field() { sed -n "s/.* $1=\([^ ]*\) .*/\1/p" "$T/out"; }
field_reason() { sed -n 's/.* reason="\(.*\)"$/\1/p' "$T/out"; }
results_file() { printf '%s' "$T/log/results/${NM_RUN_ID}.log"; }
# expect_moved NAME [FROM TO]: exit 0 and one moved line from FROM to TO (default pod 0 to pod
# 1); exactly one takeover and two deletes; the results file holds the stdout line; no marker of
# this run; the metric says 0.
expect_moved() {
  local from=${2:-main-mysql-mysql-0} to=${3:-main-mysql-mysql-1}
  expect_result "$1" 0 moved moved
  chk "$1: from= and to=" "$from $to" "$(field from) $(field to)"
  chk "$1: 5 changes (the takeover twice, two deletes, the results file)" 5 "$(changes)"
  chk "$1: no Postgres read during the move" "0 0" "$(pg_cluster_reads) $(pg_execs)"
  chk "$1: one downtime call, one takeover call, two deletes" "1 1 2" "$(downtime_calls) $(takeover_calls) $(delete_calls)"
  chk_true "$1: the results file holds the stdout bytes" cmp -s "$T/out" "$(results_file)"
  chk_true "$1: no stop marker of this run" test ! -e "$MARK/$NM_RUN_ID"
  chk "$1: metric 0" 0 "$(metric active)"
}
# expect_post_stop NAME STEP FROM TO TAKEOVERS DELETES: exit 20 postcondition at STEP; the marker
# kept with the bytes it had at the downtime call (STUB_TRACE must be on); no moved line; metric 1.
expect_post_stop() {
  expect_result "$1" 20 stop postcondition
  chk "$1: step, from= and to=" "$2 $3 $4" "$(field step) $(field from) $(field to)"
  chk "$1: takeover and delete calls" "$5 $6" "$(takeover_calls) $(delete_calls)"
  chk_true "$1: the marker is kept" test -f "$MARK/$NM_RUN_ID"
  chk "$1: the marker is unchanged since the downtime call" "$(marker_sum_at_downtime)" "$(marker_sum)"
  chk "$1: no moved line in the results file" 0 "$(count '^result=moved ' "$(results_file)")"
  chk "$1: metric 1" 1 "$(metric active)"
  chk_true "$1: the log names the stop at $2" grep -q " step=$2 decision=stop reason=\"postcondition: " "$T/log/runs/$NM_RUN_ID.log"
}
marker_sum() { if [[ -f $MARK/$NM_RUN_ID ]]; then cksum <"$MARK/$NM_RUN_ID" | tr -s ' ' '-'; else echo -; fi; }
# trace_on: the stub kubectl and flock log, before each call, a line "fs markers=<names>
# sum=<cksum of this run's marker> results=<lines|absent> metric=<stop_active|absent>".
trace_on() {
  cat >"$T/trace.sh" <<EOT
m=\$(ls -A '$MARK' 2>/dev/null | grep -v '^\.' | tr '\n' ',')
if [ -f '$MARK/$NM_RUN_ID' ]; then sum=\$(cksum <'$MARK/$NM_RUN_ID' | tr -s ' ' '-'); else sum=-; fi
if [ -f '$(results_file)' ]; then r=\$(wc -l <'$(results_file)' | tr -d ' '); else r=absent; fi
a=\$(awk '\$1 == "node_maintenance_db_switchover_stop_active" { print \$2 }' '$METRIC' 2>/dev/null)
printf 'fs markers=%s sum=%s results=%s metric=%s\n' "\${m%,}" "\$sum" "\$r" "\${a:-absent}"
EOT
  export STUB_TRACE="sh '$T/trace.sh'"
}
# trace_events: the traced events in order: P (a metric publication), L (the maintenance lock),
# T (the takeover), D (a delete), each with [markers,results,metric] as the trace saw them, and R
# (an rm of a stop marker, logged only by the abort sweep's rm wrapper).
trace_events() {
  awk '/^fs / { st = $2 "," $4 "," $5; gsub(/markers=|results=|metric=/, "", st); next }
    /^rm-marker / { printf "R "; next }
    /^flock -w 10 / { printf "P[%s] ", st; next }
    /^flock -E / { printf "L[%s] ", st; next }
    /^kubectl .*graceful-master-takeover-auto/ { printf "T[%s] ", st; next }
    /^kubectl delete / { printf "D[%s] ", st; next }' "$STUB_LOG" | sed 's/ $//'
}
marker_sum_at_downtime() {
  awk '/^fs / { s = $3; sub(/^sum=/, "", s); next } /^kubectl .* -c begin-downtime / { print s; exit }' "$STUB_LOG"
}
# stage_post STAGE KEY SH: in STAGE, KEY answers as by default and then runs SH.
stage_post() {
  cp "$T/k/$1/$2.out" "$T/k/$1/$2.out.tmp" 2>/dev/null || cp "$T/k/$2.out" "$T/k/$1/$2.out.tmp"
  mv "$T/k/$1/$2.out.tmp" "$T/k/$1/$2.out"
  printf '%s\n' "$3" >"$T/k/$1/$2.post"
}

# RUN_LIMIT: the wall-clock bound, in seconds, of one run_sw or move_direct run (default 900). It
# must stay well above the longest sweep run under the stress pass's load, and below the sweeps'
# 3600 s step bounds.
# run_watched FUNC ARGS...: runs FUNC ARGS... under a supervisor, with the harness's stdin, stdout
# in $T/out and stderr in $T/err. Sets RC to the run's status, RUN_END_US to its end in
# microseconds, RUN_WHY to the supervisor's reason (pass, bound, startup, timer-failed:STATUS,
# wait-bound or wait-bound-failed:STATUS if the wait bound ended first, wait-failed:STATUS if
# `wait -n` named no job, timer-unended if a disowned or reaped timer outlived the poll,
# group-unknown, with RC -, if the process-group lookup kept failing, anchor-failed if the run's
# command did not run because its anchor did not start in the run's own group or the run could
# not record the anchor's PID, start-unverified if the run passed but its start record does not
# say started, or, after the cancel, ack-expired:STATUS, ack-bound-failed:STATUS or
# ack-wait-failed:STATUS) and, after a pass, RUN_TIMER_RC to the timer's status.
# Supervision contract:
# - The supervisor S (run_sup) is the only child that run_watched starts. S starts the run as its
#   job %1, in a process group of its own, a perl timer as its job %2 and a real sleep of
#   RUN_WAIT_LIMIT seconds (the wait bound) as its job %3, and waits for the first to end with
#   `wait -n -p`. If the run ends first, S cancels the timer: it closes its end of the cancel
#   FIFO, and the timer creates the ack file and exits 12 on that EOF; a sleep of RUN_ACK_LIMIT
#   seconds (default 60) bounds S's wait for that answer. If the timer or the wait bound ends
#   first, or `wait -n` names no job, S SIGKILLs the run's process group, closes both FIFOs, then
#   SIGKILLs the timer through its job spec. If that kill fails and `wait -n` did not name the
#   timer, a hook may have disowned it, so S then polls for up to RUN_ACK_LIMIT seconds until the
#   timer has ended. For the timer and the sleeps, bash signals a process only while its job table
#   lists it as alive, and a child that S has not reaped keeps its PID. S signals the run's group
#   only after ps shows a process that holds the group's number (run_group). If the lookup fails
#   on all 10 x RUN_ACK_LIMIT (rounded up) + 1 tries, S sends no group kill and does not wait for
#   the run. S writes one status line to a file and exits 0.
# - The timer only counts. It exits 10 after RUN_LIMIT seconds. If RUN_READY names a file, the
#   count starts once that file exists, and the timer exits 11 if it does not appear within
#   RUN_START_LIMIT seconds (default 600). That startup loop counts polls of 0.1 s, so under load
#   it gives up later. If RUN_STAMPS names a file, the timer writes to it the monotonic times at
#   which its count started and ended, before it exits 10; an open that would block is skipped.
#   It creates $sf.ack and exits 12 if its stdin, the cancel FIFO, reads EOF. Any other timer
#   status is a failure, and only 12 with the ack file after `wait -n` named the run is a pass
#   (sup_line).
# - The harness makes the cancel FIFO next to the status file, under $ROOT/sup. If mkfifo fails,
#   the harness calls bad and starts nothing. It removes the status, FIFO, ack and start files
#   once S has ended.
# - S runs neither `jobs` nor kill_job, and only builtins between the run's launch and its wait.
#   The comment above run_sup gives the probe result behind each rule.
# - The harness waits on S with a plain `wait -p`, which gives the status even of a child that
#   bash has already reaped and dropped from its job table. A trapped signal ends the wait with no
#   PID named and a status above 128; the harness then waits again and counts the retry in
#   RUN_RETRIES. `wait -p` needs bash 5.1, and 5.1 does not reset a wait after a trapped signal, so
#   the harness needs 5.2.
# - A pass sets RUN_HIT to 0. Any other reason sets RUN_HIT to 1 and calls RUN_REPORT (default
#   bad) with a message that names RUN_LABEL, or else the test, the reason and the run's status.
#   If S wrote no status line, the harness calls bad with S's status.
# - The EXIT trap sends TERM and CONT through a job spec to every job of the harness, so it reaches
#   an S that RUN_SUP does not name yet. Its job listing writes no file (jobs_l). S's TERM trap
#   SIGKILLs its jobs, reaps them and exits 143. A TERM before S sets that trap ends S before it has
#   children.
# - A nested call, from RUN_HOOK, RUN_REPORT or a subshell of either, calls bad and runs nothing:
#   a subshell inherits RUN_ACTIVE. A bad that runs in S does not reach the harness's count.
# - If RUN_SUP is still set when a call starts, the harness calls bad, sends that S TERM through
#   its job spec and reaps it.
# - Limits: a kill of the run reaches its process group: the run's children, unless one has moved
#   to a group of its own. A SIGKILL from outside to the harness's group misses the run's group.
# Hooks: if RUN_HOOK_AT names a stage, the harness evals RUN_HOOK there. In the harness:
# sup-launched, after S starts and before RUN_SUP is set ($! is S, and the harness has saved it, so
# a job that the hook starts does not change RUN_SUP). In S: run-forked, after the run's launch,
# before c is set and while job control is still on; then, with the run's PID in c and the
# timer's in s: run-started (s is empty), timer-started and before-wait. If RUN_PIDS names a file,
# S writes the wait bound's PID to $RUN_PIDS.wait and then its own PID, the run's and the timer's to
# it, before timer-started; the run writes its anchor's PID and the anchor's FIFO path to
# $RUN_PIDS.anchor once the anchor has opened its FIFO, before the run's command.
run_watched() {
  local rc
  if [[ -n $RUN_ACTIVE ]]; then
    bad "run_watched: a nested call from RUN_HOOK or RUN_REPORT runs nothing"
    return 1
  fi
  RUN_ACTIVE=1
  run_watched_once "$@"
  rc=$?
  RUN_ACTIVE=''
  return "$rc"
}
run_watched_once() {
  local w rc f text sf sup why end trc err name=${RUN_LABEL:-}
  RUN_HIT=0 RUN_RETRIES=0 RUN_WHY='' RUN_TIMER_RC=''
  if [[ -n $RUN_SUP ]]; then
    bad "run_watched: an earlier run left its supervisor $RUN_SUP registered; the harness ends it"
    # A stopped supervisor holds a TERM until it gets CONT.
    kill_job TERM "$RUN_SUP"
    kill_job CONT "$RUN_SUP"
    reap_child "$RUN_SUP"
    # If RUN_SF is empty, the operands would name .tmp and .fifo in the working directory.
    if [[ -n $RUN_SF ]]; then rm -f "$RUN_SF" "$RUN_SF.tmp" "$RUN_SF.fifo" "$RUN_SF.grp" "$RUN_SF.ack" "$RUN_SF.start"; fi
    RUN_SUP='' RUN_SF=''
  fi
  RUN_SEQ=$((RUN_SEQ + 1))
  sf="$ROOT/sup/$BASHPID.$RUN_SEQ"
  rm -f "$sf" "$sf.tmp" "$sf.fifo" "$sf.grp" "$sf.ack" "$sf.start"
  if ! err=$(mkfifo "$sf.fifo" 2>&1) || ! err=$(mkfifo "$sf.grp" 2>&1); then
    rm -f "$sf.fifo" "$sf.grp"
    RC='' RUN_END_US=$(now_us) RUN_HIT=1
    bad "${name:-a run}: the harness cannot make the supervisor's FIFOs, so nothing ran: $err"
    return 1
  fi
  run_sup "$sf" "$@" <&0 &
  sup=$!
  run_hook sup-launched
  RUN_SUP=$sup RUN_SF=$sf
  while :; do
    w=''
    # Bash reports a job that a signal ended after the wait returns, so a redirection on the wait
    # alone does not hide that report.
    {
      wait -p w "$RUN_SUP"
      rc=$?
    } 2>/dev/null
    if [[ -n ${w:-} ]] || ((rc <= 128)); then break; fi
    RUN_RETRIES=$((RUN_RETRIES + 1))
  done
  RUN_SUP='' RUN_SF=''
  if ! read -r why RC end trc 2>/dev/null <"$sf"; then
    rm -f "$sf" "$sf.tmp" "$sf.fifo" "$sf.grp" "$sf.ack" "$sf.start"
    RC='' RUN_END_US=$(now_us) RUN_HIT=1
    bad "${name:-a run}: the run's supervisor ended with status $rc and wrote no status line"
    return 0
  fi
  rm -f "$sf" "$sf.fifo" "$sf.grp" "$sf.ack" "$sf.start"
  RUN_WHY=$why RUN_END_US=$end
  if [[ $why == pass ]]; then
    RUN_TIMER_RC=$trc
    return 0
  fi
  RUN_HIT=1
  text=$(run_hit_text "$why" "$RC")
  if [[ -z $name ]]; then
    for f in "${FUNCNAME[@]}"; do
      if [[ $f == t_* ]]; then
        name=${f#t_}
        break
      fi
    done
  fi
  "${RUN_REPORT:-bad}" "${name:-a run}: $text"
}
# run_group SUP RUN GRP: prints the process group of S's run if ps shows a process that holds the
# group's number: the run, still S's child and the leader of its own group, or its anchor, whose
# command ends with GRP, a FIFO path that no other run uses. While such a process exists, no other
# group can take that number. SUP is S's PID. If RUN is set, the group must be RUN's. If RUN is
# empty (a TERM before S read $!), only the run itself counts, and two such groups give nothing.
# The group is never S's own, which is the harness's. Prints nothing if ps shows none of these.
# Returns ps's or awk's failure, or 2 if the listing has no line for SUP, which is alive at every
# call, so the listing is incomplete: a caller must not read a failure as "no group". -ww: procps
# cuts the command at COLUMNS even in a pipe, so the path would not match.
run_group() {
  ps -ww -A -o pid=,ppid=,pgid=,command= 2>/dev/null | awk -v s="$1" -v c="$2" -v g=" $3" '
    $1 == s { mine = $3 }
    ($2 == s && $1 == $3) || (c != "" && length($0) > length(g) && substr($0, length($0) - length(g) + 1) == g) {
      if (c != "" && $3 != c) next
      if (found != "" && found != $3) many = 1
      found = $3
    }
    END {
      if (mine == "") exit 2
      if (!many && found != "" && found != mine) print found
    }'
}
# sup_term: S's TERM trap. It runs in S, so it reads run_sup's locals. If run_group finds
# nothing, the run has ended, and the plain wait does not block on it. If the lookup fails, the
# trap sends no group kill and skips the wait, which a hung run would block; S's exit closes the
# FIFOs.
# A TERM after the run's fork and before `c=$!` runs the trap with job control on and no run PID
# to filter by. Then the $(...) below leads a process group of its own (macOS bash 5.3.20, Linux
# bash 5.2.21), and run_group would count two groups of S's children and print nothing, so the
# wait would block on the run (sup_bounds: term-forked). So the trap turns job control off first.
sup_term() {
  local pg w=1
  set +m
  {
    if ((${grp:-0})); then
      if pg=$(run_group "$me" "${c:-}" "$sf.grp"); then
        if [[ -n $pg ]]; then kill -KILL -- "-$pg"; fi
      else
        w=0
      fi
    fi
    kill -KILL %2
    kill -KILL '%?RUN_WAIT_LIMIT'
    kill -KILL '%?RUN_ACK_LIMIT'
    if ((w)); then wait; fi
  } 2>/dev/null
  exit 143
}
# run_sup STATUS-FILE FUNC ARGS...: the supervisor S (see run_watched). Its status line is
# "pass RC END_US TIMER_STATUS" or "REASON RC END_US".
# Constraints, from probes on bash 5.2.21 and 5.3.20 (the README's run_watched rows):
# - S never runs `jobs`, so it never calls kill_job. If S runs `jobs` after the run ends, bash 5.3
#   drops the run's job, and `wait -n -p w %1 %2` fails with "%1: no such job" and waits for the
#   timer. Bash 5.2 returns the run only after the timer ends too.
# - Between the run's launch and `wait -n`, S runs builtins only, hooks included. If the run dies
#   by a signal while S waits for a foreground external command, bash 5.2 drops the run's job,
#   and `wait -n` misses it by job spec and by PID. A `$(...)` also forks and waits for its child,
#   so the rule covers it; no probe tested that case. S runs only these there: the run's launch,
#   run_hook run-forked, `c=$!`, `set +m`, `exec {afd}>&-`, which closes S's copy of the start
#   record, run_hook run-started, the timer's and the wait bound's launches with `&`,
#   `s=$!`, `g=$!`, the RUN_PIDS printfs, and run_hook timer-started and before-wait. The end-time
#   reads, the poll for the timer and the `mv` come after the wait.
# - A hook in S starts no job, because a new job would shift the job specs %1, %2 and %3. At
#   run-forked it would also change $! before `c=$!`, and with job control on it would lead a
#   group of its own, which run_group counts while c is empty.
# - S holds the cancel FIFO and $sf.grp open read-write from before the run's launch. The run, its
#   anchor, the timer and the wait bound close both copies at launch; the anchor opens $sf.grp
#   for reading only. Any other process that S forks after the open holds the FIFOs, so the timer
#   sees no EOF until that process exits. Before `wait -n`, only the nested-subshell hook forks,
#   and its subshell exits at once; after it, limit_secs, the run_group checks and their sleeps
#   fork before the close, and each returns only after its processes exit. If such a process
#   still holds the FIFO after the run, the run cannot pass: the timer sees no EOF, so the line
#   says ack-expired, or bound if the timer's own limit ends first. After `wait -n`, S closes its
#   copy on every branch before the poll and the `mv`.
# - S cancels the timer by EOF, not by a signal. A TERM can arrive before perl has set its handler
#   (a run that exits at once: 40 of 40 timers ended 143, bash 5.2.21 and 5.3.20), and a
#   successful kill proves nothing, because a zombie accepts a signal too. A closed FIFO stays at
#   EOF, so the cancel cannot be lost.
run_sup() {
  trap sup_term TERM
  local sf=$1 me=$BASHPID c='' s='' g='' w st rc end wfd gfd afd m='' b v ack=0 n grp=0 unended=0 anchor pg k found=0 unknown=0
  shift
  # The read-write open does not block, with or without a reader (macOS, and Linux in
  # dbsw-test:24.04). If it fails, S writes no status line, and the harness calls bad.
  exec {wfd}<>"$sf.fifo" || exit 1
  exec {gfd}<>"$sf.grp" || exit 1
  # The start record: S creates it empty before the launch, and the run writes `started` or
  # `noanchor` to its inherited descriptor. A run that S did not wait for then cannot recreate the
  # path after the harness removed it, and a failed write leaves no `started`, so S gives no pass.
  exec {afd}>"$sf.start" || exit 1
  wait_bound_secs
  # Bash starts a background job with SIGINT and SIGQUIT ignored; the run resets them, as a
  # foreground run has them. Job control is on for this launch only, so the run leads a process
  # group of its own, and a kill of that group reaches the run's children too. With it off
  # again, a stopped job still does not end `wait -n`, and neither S's group nor a terminal's
  # foreground group changes (probes: bash 5.2.21 and 5.3.20, with and without a terminal).
  # A group kill after bash has reaped the run could reach another group that took its number,
  # and bash's `kill %1` sends one (probe: "No such process"). So the run first starts an anchor
  # in its group: perl checks that its group is the run's PID, opens $sf.grp, forks, prints the
  # child's PID and exits, and the child is the anchor. The run reads that line before its
  # command, so ps shows the anchor's command by then. The anchor is not the run's child, so a
  # plain `wait` in the run skips it. The run leads its group only if a setpgid for it worked:
  # one macOS run printed bash's "child setpgid (PID to PID): Operation not permitted". If perl
  # fails, even after it printed a PID, or prints no PID, or the run cannot write
  # $RUN_PIDS.anchor, the run writes `noanchor` to $sf.start and exits 125 before its command,
  # and S's line says anchor-failed. Otherwise the run writes `started` before its command; if
  # that write fails, the run exits 125 too.
  # The anchor exits once no writer holds $sf.grp, which only S holds open, and S closes it with
  # the cancel FIFO. In the sup_bounds cases anchorless and no-group, the wrapper perl-hold gives
  # the anchor a writer of its own, so there only a signal ends it.
  # The anchor polls, because select reports no EOF on a FIFO opened after its last writer closed
  # (macOS and Linux). It has a FIFO of its own: its non-blocking reads on the cancel FIFO made a
  # timer waiting in select miss the EOF on macOS (5 of 200 trials; 0 of 200 with a separate
  # FIFO). While S holds $sf.grp, the anchor keeps the group's number in use. S sends the group
  # kill only to the group that run_group finds; its TERM trap also needs grp to be 1. S clears
  # grp once its own lookup has succeeded, before it closes the FIFOs, and keeps it if every
  # lookup failed.
  # shellcheck disable=SC2016 # Perl code
  anchor='use Fcntl; exit 1 if getpgrp() != $ARGV[0]; sysopen(my $f, $ARGV[1], O_RDONLY | O_NONBLOCK) or exit 1; my $p = fork() // exit 1; if ($p) { print "$p\n"; exit 0 } open(STDOUT, ">", "/dev/null"); while (1) { my $n = sysread($f, my $b, 1); last if defined $n && $n == 0; select(undef, undef, undef, 0.1) }'
  grp=1
  set -m
  (
    trap - INT QUIT
    # Inside the $(...) below, BASHPID is the substitution's own PID. The FIFO path comes last:
    # run_group and the harness-exit fallback match the end of the anchor's command.
    run_pid=$BASHPID
    # The harness-exit fallback needs $RUN_PIDS.anchor to find the run's group.
    if ! anchor_pid=$("$STUB_REAL_PERL" -e "$anchor" "$run_pid" "$sf.grp" </dev/null 2>/dev/null {afd}>&-) ||
      [[ ! $anchor_pid =~ ^[1-9][0-9]*$ ]] ||
      { [[ -n ${RUN_PIDS:-} ]] && ! printf '%s %s\n' "$anchor_pid" "$sf.grp" >"$RUN_PIDS.anchor"; }; then
      printf 'noanchor\n' >&"$afd"
      exit 125
    fi
    printf 'started\n' >&"$afd" || exit 125
    exec {afd}>&-
    "$@"
  ) <&0 >"$T/out" 2>"$T/err" {wfd}>&- {gfd}>&- &
  run_hook run-forked
  c=$!
  set +m
  exec {afd}>&-
  run_hook run-started
  # The stamps open does not block: if RUN_STAMPS is a FIFO with no reader, it fails with ENXIO
  # (macOS, and Linux in dbsw-test:24.04), and the timer skips the stamps and still exits. Only S
  # holds a writer of the cancel FIFO and writes nothing, so a readable stdin means EOF. On EOF the
  # timer creates $sf.ack before it exits 12, so S can tell its answer from a 12 for another reason.
  # shellcheck disable=SC2016 # Perl code
  "$REAL_PERL" -e '
    use Fcntl;
    use Time::HiRes qw(clock_gettime CLOCK_MONOTONIC);
    my ($lim, $ready, $slim, $stamps, $ack) = @ARGV;
    my $rin = "";
    vec($rin, 0, 1) = 1;
    sub nap {
      my $r = $rin;
      return unless select($r, undef, undef, $_[0]) > 0;
      open(my $f, ">", $ack) and close $f;
      exit 12;
    }
    if (length $ready) {
      my $n = 0;
      until (-e $ready) {
        exit 11 if ++$n > $slim * 10;
        nap(0.1);
      }
    }
    my $t0 = clock_gettime(CLOCK_MONOTONIC);
    while ((my $left = $t0 + $lim - clock_gettime(CLOCK_MONOTONIC)) > 0) { nap($left) }
    my $t1 = clock_gettime(CLOCK_MONOTONIC);
    if (length $stamps && sysopen(my $f, $stamps, O_WRONLY | O_CREAT | O_TRUNC | O_NONBLOCK)) {
      printf $f "%.6f %.6f\n", $t0, $t1;
      close $f;
    }
    exit 10;
  ' "${RUN_LIMIT:-900}" "${RUN_READY:-}" "${RUN_START_LIMIT:-600}" "${RUN_STAMPS:-}" "$sf.ack" <"$sf.fifo" >/dev/null 2>&1 {wfd}>&- {gfd}>&- &
  s=$!
  # The wait bound (wait_bound_secs): a stopped timer never ends, so without it a hung run would
  # hold the first wait forever. It starts before the hooks timer-started and before-wait, so a
  # `wait` or `disown -a` there covers it too. The spec %?RUN_WAIT_LIMIT names it by the text of
  # RUN_WAIT_LIMIT_SECS, which no other job holds; a wait on its PID would still find it after a
  # hook reaped it.
  "$STUB_REAL_SLEEP" "$RUN_WAIT_LIMIT_SECS" </dev/null >/dev/null 2>&1 {wfd}>&- {gfd}>&- &
  g=$!
  # $RUN_PIDS comes last: the harness-exit test acts once it exists.
  if [[ -n ${RUN_PIDS:-} ]]; then
    printf '%s\n' "$g" >"$RUN_PIDS.wait"
    printf '%s %s %s\n' "$BASHPID" "$c" "$s" >"$RUN_PIDS"
  fi
  run_hook timer-started
  run_hook before-wait
  # wait -n unsets w if it names no job, so each read of w has a default under set -u.
  {
    while :; do
      w=''
      wait -n -p w %1 %2 '%?RUN_WAIT_LIMIT'
      st=$?
      if [[ -n ${w:-} ]] || ((st <= 128)); then break; fi
    done
  } 2>/dev/null
  # A wait on one PID reads the status that bash keeps after it drops a job.
  if [[ ${w:-} == "$c" ]]; then
    end=${EPOCHREALTIME/[.,]/}
    grp=0
    exec {wfd}>&- {gfd}>&-
    # S bounds its wait for the timer's answer with a real sleep of RUN_ACK_LIMIT s (test only;
    # default 60): a stopped timer never reads the EOF, and a plain wait blocks until it gets CONT
    # (bash 5.2.21 and 5.3.20). The spec %?RUN_ACK_LIMIT names the sleep's job by its text, which no
    # other job holds, so the job's number does not matter; the quotes stop a file name from
    # replacing it. ACK records which job `wait -n` named, not which ended first: the timer (1 if
    # its ack file exists, else 0), the sleep (expired, or bound-failed:STATUS if the sleep
    # failed) or none (unnamed). If both had ended, it can name either, so a timer that answered
    # after the bound can still pass; the pass still means the timer saw the EOF.
    {
      "$STUB_REAL_SLEEP" "${RUN_ACK_LIMIT:-60}" </dev/null >/dev/null 2>&1 &
      b=$!
      v=''
      wait -n -p v "$s" "$b"
      rc=$?
      if [[ ${v:-} == "$s" ]]; then
        if [[ -e $sf.ack ]]; then ack=1; fi
      else
        if [[ ${v:-} != "$b" ]]; then
          ack=unnamed
        elif ((rc == 0)); then
          ack=expired
        else
          ack=bound-failed:$rc
        fi
        kill -KILL %2
        wait "$s"
        rc=$?
      fi
      kill -KILL '%?RUN_ACK_LIMIT'
      wait "$b"
    } 2>/dev/null
  else
    # A failed lookup is not "no group", so S retries it 0.1 s apart: RUN_ACK_LIMIT, rounded up,
    # times 10 tries, plus one, so one try even at 0. The limit counts the sleeps, not the time
    # ps takes, and a ps that blocks holds S.
    # If every try fails, S sends no group kill, keeps grp, does not wait for the run, which may
    # hang, and the line says group-unknown.
    limit_secs "${RUN_ACK_LIMIT:-60}" 60
    {
      for ((n = LIMIT_SECS * 10; n >= 0; n--)); do
        if pg=$(run_group "$me" "$c" "$sf.grp"); then
          found=1
          break
        fi
        if ((n > 0)); then "$STUB_REAL_SLEEP" 0.1; fi
      done
      if ((found)); then
        if [[ -n $pg ]]; then kill -KILL -- "-$pg"; fi
        grp=0
      fi
      exec {wfd}>&- {gfd}>&-
      if ((found)); then
        wait "$c"
        rc=$?
      else
        rc=- unknown=1
      fi
      kill -KILL %2
      k=$?
      wait "$s"
    } 2>/dev/null
    end=${EPOCHREALTIME/[.,]/}
    # `kill %2` fails if the timer is no longer S's job: a hook disowned it, and the kill cannot
    # reach it, or a hook or `wait -n` reaped it (bash 5.2.21 and 5.3.20). The `wait "$s"` above
    # returns at once for a disowned timer (5.2.21: 127, 5.3.20: 0). A disowned timer ends on
    # the closed FIFO, and S waits for that, so within the poll the timer cannot create its ack
    # file after the harness has removed the run's files. S checks before the first 0.1 s sleep and
    # after the last; a timer still alive then gives timer-unended. If `wait -n` named the timer,
    # S has reaped it, so a check could only find a reused PID; after a hook reaped it, the check
    # has the same risk.
    if [[ ${w:-} != "$s" ]] && ((k != 0)); then
      unended=1
      for ((n = LIMIT_SECS * 10; ; n--)); do
        if gone_pid "$s"; then
          unended=0
          break
        fi
        if ((n <= 0)); then break; fi
        "$STUB_REAL_SLEEP" 0.1
      done
    fi
  fi
  {
    kill -KILL '%?RUN_WAIT_LIMIT'
    wait "$g"
  } 2>/dev/null
  sup_line "${w:-}" "$st" "$c" "$rc" "$end" "$ack" "$g"
  if ((unknown)); then
    SUP_LINE="group-unknown - $end"
  elif ((unended)); then
    SUP_LINE="timer-unended $rc $end"
  fi
  # A pass without `started` may follow a failed write of the record or a failed read here, so S
  # cannot tell whether the run's command ran.
  read -r m 2>/dev/null <"$sf.start" || m=''
  if [[ $m == noanchor ]]; then
    read -r _ rc _ <<<"$SUP_LINE"
    SUP_LINE="anchor-failed $rc $end"
  elif [[ $m != started && $SUP_LINE == "pass "* ]]; then
    read -r _ rc _ <<<"$SUP_LINE"
    SUP_LINE="start-unverified $rc $end"
  fi
  printf '%s\n' "$SUP_LINE" >"$sf.tmp" && mv "$sf.tmp" "$sf"
}
# sup_line NAMED STATUS RUN OTHER END ACK [BOUND]: sets SUP_LINE to the supervisor's status line.
# NAMED is the PID that `wait -n` named (empty if none), STATUS its status, RUN the run's PID,
# OTHER the status of the job that the supervisor collected after it, BOUND the wait bound's PID,
# and ACK, after the run named first, 1 if the timer's ack file exists, 0 if not, expired if the
# ack wait named the sleep, bound-failed:STATUS if it named a sleep that failed, or unnamed if it
# named no job. If both jobs ended before `wait -n`, it can name either, so the line fails closed:
# only a timer status of 12 with ACK 1, its answer to the supervisor's cancel, after `wait -n`
# named the run gives a pass. If NAMED is BOUND, the line is wait-bound, or
# wait-bound-failed:STATUS if the sleep failed, with OTHER as the run's status. Any other result
# gives its reason, with the run's status.
sup_line() {
  local rrc trc
  if [[ -n $1 && $1 == "${7:-}" ]]; then
    if (($2 == 0)); then SUP_LINE="wait-bound $4 $5"; else SUP_LINE="wait-bound-failed:$2 $4 $5"; fi
    return 0
  fi
  if [[ -n $1 && $1 == "$3" ]]; then
    rrc=$2 trc=$4
    if ((trc == 12)) && [[ $6 == 1 ]]; then
      SUP_LINE="pass $rrc $5 $trc"
      return 0
    fi
    case $6 in
    expired)
      SUP_LINE="ack-expired:$trc $rrc $5"
      return 0
      ;;
    unnamed)
      SUP_LINE="ack-wait-failed:$trc $rrc $5"
      return 0
      ;;
    bound-failed:*)
      SUP_LINE="ack-bound-failed:${6#bound-failed:} $rrc $5"
      return 0
      ;;
    esac
  elif [[ -n $1 ]]; then
    rrc=$4 trc=$2
  else
    SUP_LINE="wait-failed:$2 $4 $5"
    return 0
  fi
  case $trc in
  10) SUP_LINE="bound $rrc $5" ;;
  11) SUP_LINE="startup $rrc $5" ;;
  *) SUP_LINE="timer-failed:$trc $rrc $5" ;;
  esac
}
# run_hit_text REASON RC: the report text for a run that did not pass. REASON is the supervisor's,
# and RC is the run's status.
run_hit_text() {
  local why
  case $1 in
  bound) why="the run passed its ${RUN_LIMIT:-900} s bound" ;;
  startup) why="$RUN_READY did not appear within ${RUN_START_LIMIT:-600} s" ;;
  timer-failed:*) why="the run's timer failed with status ${1#timer-failed:}" ;;
  ack-expired:*) why="the wait for the timer's answer named the ${RUN_ACK_LIMIT:-60} s sleep, not the timer (status ${1#ack-expired:})" ;;
  ack-bound-failed:*) why="the sleep that bounds the timer's answer failed with status ${1#ack-bound-failed:}" ;;
  wait-bound)
    wait_bound_secs
    why="the supervisor's wait named its $RUN_WAIT_LIMIT_SECS s bound, not the run or its timer"
    ;;
  wait-bound-failed:*) why="the sleep that bounds the supervisor's wait failed with status ${1#wait-bound-failed:}" ;;
  timer-unended)
    limit_secs "${RUN_ACK_LIMIT:-60}" 60
    why="the run's timer had not ended $LIMIT_SECS s after the supervisor closed its input"
    ;;
  group-unknown)
    limit_secs "${RUN_ACK_LIMIT:-60}" 60
    printf '%s\n' "the process-group lookup failed on all $((LIMIT_SECS * 10 + 1)) tries, so the supervisor sent no kill to the run's process group and did not wait for the run"
    return 0
    ;;
  anchor-failed) why="the run's anchor did not start in the run's own process group, or the run could not record its PID, so the run's command did not run" ;;
  start-unverified) why="the run's start record does not say started, so the supervisor cannot tell whether the run's command ran" ;;
  *) why="the run's supervisor gave the reason '$1'" ;;
  esac
  printf '%s; the run ended with status %s\n' "$why" "$2"
}
# limit_secs VALUE DEFAULT: sets LIMIT_SECS to VALUE in whole seconds, rounded up, if perl reads
# VALUE as a number from 0 to 1e15, else to DEFAULT. Perl decides because the timer is perl: it
# reads 08 as 8, 0.5 and .5 as halves and 1e4 as 10000, and bash arithmetic would not. The
# timer may be a fake in a test (REAL_PERL), so this runs STUB_REAL_PERL. Up to 15 digits with no
# leading zero need no perl, which saves two starts a run.
limit_secs() {
  local v
  if [[ $1 =~ ^(0|[1-9][0-9]{0,14})$ ]]; then
    LIMIT_SECS=$1
    return 0
  fi
  # shellcheck disable=SC2016 # Perl code
  if v=$("$STUB_REAL_PERL" -MPOSIX=ceil -MScalar::Util=looks_like_number -e \
    'my $v = shift; printf "%d\n", ceil($v) if looks_like_number($v) && $v >= 0 && $v <= 1e15' -- "$1" 2>/dev/null) &&
    [[ $v =~ ^[0-9]+$ ]]; then
    LIMIT_SECS=$v
  else
    LIMIT_SECS=$2
  fi
}
# wait_bound_secs: sets RUN_WAIT_LIMIT_SECS to RUN_WAIT_LIMIT if it is set (test only), else to
# twice the sum of RUN_LIMIT and RUN_START_LIMIT, so under load the timer's own reasons come first.
wait_bound_secs() {
  local l
  if [[ -n ${RUN_WAIT_LIMIT:-} ]]; then
    RUN_WAIT_LIMIT_SECS=$RUN_WAIT_LIMIT
    return 0
  fi
  limit_secs "${RUN_LIMIT:-900}" 900
  l=$LIMIT_SECS
  limit_secs "${RUN_START_LIMIT:-600}" 600
  RUN_WAIT_LIMIT_SECS=$((2 * (l + LIMIT_SECS)))
}
# run_hook STAGE: evals RUN_HOOK if RUN_HOOK_AT is STAGE (see run_watched).
run_hook() {
  if [[ ${RUN_HOOK_AT:-} == "$1" ]]; then eval "${RUN_HOOK:-}"; fi
}
# stop_job PID: sends STOP through PID's job spec and polls ps, at most 600 times 0.1 s, until
# PID shows stopped; returns 1 if it never does or PID is not a running job of this shell. On
# macOS a STOP sent just after the fork is sometimes lost (2 of 1200 in a probe, bash 5.3.20, and a
# second STOP stopped both), so the poll sends it again every second.
stop_job() {
  local n
  for ((n = 0; n < 600; n++)); do
    if ((n % 10 == 0)) && ! kill_job STOP "$1"; then return 1; fi
    if [[ $(ps -o stat= -p "$1") == T* ]]; then return 0; fi
    sleep 0.1
  done
  return 1
}
# reap_child PID: waits for the child PID with a plain wait, which names it even after bash has
# dropped it from its job table, and sets REAP_RC to its status. A trapped signal ends the wait
# with no PID named, so the wait repeats until it names PID or fails.
reap_child() {
  local w
  while :; do
    w=''
    {
      wait -p w "$1"
      REAP_RC=$?
    } 2>/dev/null
    if [[ -n ${w:-} ]] || ((REAP_RC <= 128)); then return 0; fi
  done
}
# kill_job SIG PID: sends SIG to PID through its job spec if PID is a running job of this shell;
# returns 1 if it is not. Bash then signals PID only while its job table lists it as alive, so
# the signal cannot reach a PID that bash has reaped.
kill_job() {
  if ! job_spec "$2"; then return 1; fi
  kill -s "$1" "$JOB_SPEC" 2>/dev/null
  # In a trap handler, a bare return gives the status from before the trap on bash 5.2.21 (a USR1
  # during a wait: 138), not the kill's; 5.3.20 gives the kill's.
  return "$?"
}
# job_spec PID: sets JOB_SPEC to PID's job spec (%N) if `jobs -l` lists PID; returns 1 if not.
job_spec() {
  local l
  jobs_l
  for l in "${JOBS_L[@]}"; do
    if [[ $l =~ ^\[([0-9]+)\][-+\ ]+$1\  ]]; then
      JOB_SPEC=%${BASH_REMATCH[1]}
      return 0
    fi
  done
  return 1
}
# wait_or_kill PID SECONDS: waits for the child PID. If PID has not ended after SECONDS, sends it
# SIGKILL through kill_job and waits again. A real sleep bounds the wait, so the kill cannot reach
# a PID that bash has reaped. If `jobs -l` does not list PID, as after bash (5.2.21 and
# 5.3.20) dropped a child that a signal ended during a foreground command, it reads the saved
# status at once: on 5.2.21, `wait -n` skips that PID ("no such job") and waits out the sleep;
# 5.3.20 finds it. Sets WOK_RC to PID's status, WOK_NAMED to child, bound, none or unlisted,
# WOK_FIRED to 1 if the kill was sent, and WOK_BOUND to the sleep's PID (empty if unlisted),
# which it always ends and reaps.
wait_or_kill() {
  local w rc
  WOK_FIRED=0 WOK_BOUND=''
  if ! job_spec "$1"; then
    reap_child "$1"
    WOK_RC=$REAP_RC WOK_NAMED=unlisted
    return 0
  fi
  "$STUB_REAL_SLEEP" "$2" </dev/null >/dev/null 2>&1 &
  WOK_BOUND=$!
  while :; do
    w=''
    {
      wait -n -p w "$1" "$WOK_BOUND"
      rc=$?
    } 2>/dev/null
    if [[ -n ${w:-} ]] || ((rc <= 128)); then break; fi
  done
  if [[ ${w:-} == "$1" ]]; then
    WOK_RC=$rc WOK_NAMED=child
  else
    WOK_NAMED=none
    if [[ ${w:-} == "$WOK_BOUND" ]]; then WOK_NAMED=bound; fi
    if kill_job KILL "$1"; then WOK_FIRED=1; fi
    reap_child "$1"
    WOK_RC=$REAP_RC
  fi
  kill_job KILL "$WOK_BOUND"
  reap_child "$WOK_BOUND"
}
run_sw_child() { exec "$SCRIPT" "$@"; }
# run_sw ARGS...: runs db-switchover.sh under run_watched; sets RC, ELAPSED and END_US (its end,
# in microseconds), stdout in $T/out, stderr in $T/err.
run_sw() {
  local t0
  FS_BEFORE=$(fs_state)
  t0=$(now)
  run_watched run_sw_child "$@"
  END_US=$RUN_END_US
  ELAPSED=$((END_US / 1000000 - t0))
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

# hold_lock FILE SECONDS [SH]: a background process takes a real lock on FILE, holds it SECONDS or
# until $T/release-lock exists, runs SH while it still holds it, then exits. Returns once the lock
# is held. If SECONDS is "release", only $T/release-lock ends the hold; after 600 s without it, a
# watchdog writes $T/k/sync-failed and the hold goes on.
hold_lock() {
  local ready="$T/held.$RANDOM"
  # shellcheck disable=SC2016 # Perl code
  "$REAL_PERL" -MFcntl=:flock -MTime::HiRes=time -e '
    open(my $f, ">>", $ARGV[0]) or die "hold: $!\n";
    flock($f, LOCK_EX) or die "hold: $!\n";
    open(my $r, ">", $ARGV[1]) or die; close $r;
    my $rel = $ARGV[2] eq "release";
    my $end = time + ($rel ? 600 : $ARGV[2]);
    while (!-e $ARGV[4]) {
      if (time >= $end) {
        last unless $rel;
        if (open(my $w, ">", $ARGV[5])) { close $w }
        $end = 9**9**9;
      }
      select(undef, undef, undef, 0.1);
    }
    system("/bin/sh", "-c", $ARGV[3]) if length $ARGV[3];
  ' "$1" "$ready" "$2" "${3:-}" "$T/release-lock" "$T/k/sync-failed" &
  HOLDER=$!
  for _ in $(seq 1 600); do
    if [[ -e $ready ]]; then return 0; fi
    sleep 0.1
  done
  echo "hold_lock: lock not taken" >&2
  return 1
}
reap_holder() { wait "$HOLDER" 2>/dev/null; }
stop_holder() {
  kill_job TERM "$HOLDER"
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
  expect_result "pg_wait_bad_before: main-postgres-99 is not an instance pod" 10 skip cannot-read
  chk "pg_wait_bad_before: one poll's pod list, no Cluster read" "2 0" "$(count '^kubectl -n databases get pods' "$STUB_LOG") $(count ' clusters\.postgresql\.cnpg\.io ' "$STUB_LOG")"
  # The check waits for a pod list with two instance pods.
  new_env
  jq --arg r "$PG_R" '.items |= map(select(.metadata.name != $r))' "$FIX/pods.json" >"$T/k/pods.2.out"
  run_sw pg-wait worker-node --before main-postgres-99
  expect_result "pg_wait_bad_before: checked on the first two-pod list" 10 skip cannot-read
  chk_true "pg_wait_bad_before: the check names --before" grep -q 'main-postgres-99 is not one of the instance pods' "$T/out"
  chk "pg_wait_bad_before: two polls' pod lists, no Cluster read" "3 0" "$(count '^kubectl -n databases get pods' "$STUB_LOG") $(count ' clusters\.postgresql\.cnpg\.io ' "$STUB_LOG")"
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
  new_env
  touch "$T/k/pods.stall"
  export DBSW_DEADLINE_AT=$(($(now) + 600))
  move_direct "$(dl_cut ' get pods ')" mysql-check worker-node
  expect_result "read_uses_remaining_deadline: deadline, not cannot-read" 10 skip deadline
  expect_dl_cut "read_uses_remaining_deadline"
  chk "read_uses_remaining_deadline: no retry after the deadline" 1 "$(kcalls)"
  release_stalls
}

# pg-check: its body reads the pod list, the Cluster and pg_stat_replication once each, so a case
# that passes check 8 makes 3 kubectl calls after the check-8 reads.
t_worker_read_retry() {
  new_env
  printf '1\n' >"$T/k/pods.1.rc"
  echo "Unable to connect to the server" >"$T/k/pods.1.err"
  run_sw pg-check worker-node
  expect_proceeds "worker_read_retry: proceeds after one failed read"
  chk "worker_read_retry: 5 kubectl calls" 5 "$(kcalls)"
  chk_true "worker_read_retry: failure logged with stderr" grep -q 'Unable to connect' "$T/log/runs/run-A.log"
  new_env
  printf '{"items":[1]}\n' >"$T/k/pods.1.out"
  run_sw pg-check worker-node
  expect_proceeds "worker_read_retry: a malformed first reply is retried"
  chk "worker_read_retry: malformed reply, 5 kubectl calls" 5 "$(kcalls)"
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
  chk "worker_read_retry: non-string label, 5 kubectl calls" 5 "$(kcalls)"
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
  chk "worker_read_retry: two documents, 5 kubectl calls" 5 "$(kcalls)"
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

# The script's epoch stays at one second, so the lock wait is exactly the 10 s left.
t_deadline_shorter_than_lock_wait() {
  local w t0
  new_env
  t0=$(now)
  export STUB_FLOCK_MODE=busy DBSW_DEADLINE_AT=$((t0 + 10))
  move_direct "epoch() { printf %s $t0; }" mysql-move worker-node
  expect_refusal "deadline_shorter_than_lock_wait: busy" 2 "lock busy"
  w=$(sed -n "s|^flock -E 75 -w \([0-9]*\) [0-9]* @${DBSW_LOCK_FILE}$|\1|p" "$STUB_LOG")
  chk "deadline_shorter_than_lock_wait: -w is the 10 s left" 10 "${w:-none}"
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
  export STUB_PHASE1=STALL DBSW_DEADLINE_AT=$(($(now) + 600))
  direct_bg "$(dl_cut maintenance-state.sh "$T/cut-go")" mysql-move worker-node
  pid=$BG_PID
  chk_true "check7_under_lock: the helper stalls" wait_for 60 test -e "$T/k/systemctl.stalled"
  chk_true "check7_under_lock: another process finds the lock held while the helper runs" lock_held "$DBSW_LOCK_FILE"
  : >"$T/cut-go"
  wait "$pid"
  chk_true "check7_under_lock: the deadline ended the helper through its timeout" test -e "$T/cut-fired"
  release_stalls
  chk_true "check7_under_lock: no stall watchdog fired" test ! -e "$T/k/sync-failed"
  # The caller holds the lock itself, so only its death shows a copy held by another process: the
  # stalled helper and the cut_run watcher outlive it.
  new_env
  export STUB_PHASE1=STALL DBSW_DEADLINE_AT=$(($(now) + 600))
  direct_bg "$(dl_cut maintenance-state.sh "$T/cut-go")" mysql-move worker-node
  pid=$BG_PID
  chk_true "check7_under_lock, caller killed: the helper stalls" wait_for 60 test -e "$T/k/systemctl.stalled"
  chk_true "check7_under_lock, caller killed: the watcher closed its copies" wait_for 60 test -e "$T/cut-closed"
  kill -KILL "$pid"
  wait "$pid" 2>/dev/null
  chk_true "check7_under_lock, caller killed: the lock is free while the helper and the watcher run" lock_free "$DBSW_LOCK_FILE"
  : >"$T/cut-go"
  chk_true "check7_under_lock, caller killed: the watcher still ends the helper" wait_for 60 test -e "$T/cut-fired"
  release_stalls
  chk_true "check7_under_lock, caller killed: no stall watchdog fired" test ! -e "$T/k/sync-failed"
}

# One limit the script computed expires by itself. In check 7 only, a wrapper of usec_left reads
# EPOCHREALTIME once, sets the deadline to that second + 3, and returns the microseconds left from
# that same sample, so no second clock reading can make the duration 0. It records the limit it
# was passed, the deadline before and after, and the value it returned. A timeout wrapper on PATH
# records its argv before it execs the real timeout, which must then expire by itself. Load can
# only make the call end later, so the end is checked one way; the watchdog only catches a hang.
t_real_deadline_expiry() {
  local name="real_deadline_expiry" dur limit before dl left want
  new_env
  export STUB_PHASE1=STALL DBSW_DEADLINE_AT=$(($(now) + 600))
  mkdir -p "$T/xbin"
  # shellcheck disable=SC2016 # shell text for the wrapper
  printf '#!/bin/sh\nprintf "%%s\\n" "$*" >>%s\nexec %s "$@"\n' "'$T/timeout.args'" "$(command -v timeout)" >"$T/xbin/timeout"
  chmod +x "$T/xbin/timeout"
  # seconds_left calls usec_left in a substitution subshell, so the run_bounded wrapper copies
  # the deadline the usec_left wrapper set into the main shell, where check 7 compares it with
  # the clock after the helper ends.
  # shellcheck disable=SC2016 # shell text that runs in the sourced script
  PATH="$T/xbin:$PATH" direct_bg 'eval "real_$(declare -f check_maintenance)"
    eval "real_$(declare -f run_bounded)"
    check_maintenance() { CHK7=1; real_check_maintenance "$@"; }
    eval "real_$(declare -f usec_left)"
    usec_left() {
      local now_us before=$DBSW_DEADLINE_AT left_us
      if [[ ${CHK7:-} != 1 ]]; then real_usec_left "$@"; return; fi
      now_us=${EPOCHREALTIME/[.,]/}
      DBSW_DEADLINE_AT=$((now_us / 1000000 + 3))
      left_us=$((DBSW_DEADLINE_AT * 1000000 - now_us))
      printf "%s %s %s %s\n" "$1" "$before" "$DBSW_DEADLINE_AT" "$left_us" >"$T/dl"
      printf "%d" "$left_us"
    }
    run_bounded() {
      real_run_bounded "$@"
      if [[ ${CHK7:-} == 1 && -s $T/dl ]]; then read -r _ _ DBSW_DEADLINE_AT _ <"$T/dl"; fi
    }' mysql-move worker-node
  wait_or_kill "$BG_PID" 300
  RC=$WOK_RC
  END_US=$(now_us)
  read -r limit before dl left <"$T/dl" 2>/dev/null
  dur=$(sed -n 's/^--foreground -k 5 \([0-9.]*\) .*maintenance-state\.sh.*/\1/p' "$T/timeout.args" 2>/dev/null | head -n 1)
  want=$(if [[ $left =~ ^[0-9]+$ ]]; then printf '%d.%06d' $((left / 1000000)) $((left % 1000000)); fi)
  expect_result "$name: the stalled helper ends at the deadline" 10 skip deadline
  chk_true "$name: refused by check 7" grep -q ' step=dispatch-maintenance ' "$T/out"
  chk "$name: the limit passed is the deadline in force" yes \
    "$(if [[ $limit =~ ^[0-9]+$ && $limit == "$before" ]]; then echo yes; else echo "no: limit=$limit deadline=$before"; fi)"
  chk "$name: the duration timeout got is the wrapper's value, as seconds_left formats it" "${want:-none}" "${dur:-none}"
  chk_true "$name: the call ended at or after the deadline" test -n "$dl" -a "$END_US" -ge $((${dl:-0} * 1000000))
  release_stalls
}
# usec_left's arithmetic: with EPOCHREALTIME frozen, the exact microseconds, and 0 once the
# deadline has passed; with the real clock and a deadline 3 s ahead, a value between the deadline
# minus the clock read after the call and the deadline minus the clock read before it.
t_usec_left() {
  local name="usec_left" got before left after dl
  new_env
  # shellcheck disable=SC1090,SC2030 # the script is sourced from a path known only at run time
  got=$(
    . "$SCRIPT"
    unset EPOCHREALTIME
    EPOCHREALTIME=1000.250000
    printf '%s %s' "$(usec_left 1003)" "$(usec_left 999)"
  )
  chk "$name: the frozen clock, 2.75 s left and none left" "2750000 0" "$got"
  # shellcheck disable=SC1090,SC2031 # the script is sourced from a path known only at run time
  read -r before left after < <(
    . "$SCRIPT"
    b=${EPOCHREALTIME/[.,]/}
    l=$(usec_left $((b / 1000000 + 3)))
    printf '%s %s %s\n' "$b" "$l" "${EPOCHREALTIME/[.,]/}"
  )
  dl=$((${before:-0} / 1000000 + 3))
  chk_true "$name: the real clock, 3 s ahead (before=${before:-none} left=${left:-none} after=${after:-none})" \
    test -n "$after" -a "${left:-0}" -ge $((dl * 1000000 - ${after:-0})) -a "${left:-0}" -le $((dl * 1000000 - ${before:-0}))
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
# release_stalls: every stub stall ends by itself once the release file exists, so cleanup
# never signals a recorded PID that may already belong to another process.
release_stalls() {
  local role p
  : >"$T/k/release"
  if [[ ! -f $T/k/stall.pids ]]; then return 0; fi
  while read -r role p; do
    wait_for 60 gone_pid "$p" || echo "WARN: $role $p still runs after release" >&2
  done <"$T/k/stall.pids"
}
# gone_pid PID: PID, exactly one number, has exited. A zombie counts: its parent may reap it late,
# and kill -0 still finds it. ps exits 1 with no output and no message for a PID that does not
# exist; any other failure (a message such as macOS's "process id too large") counts as not gone.
gone_pid() {
  local st rc
  if (($# != 1)) || [[ ! $1 =~ ^[1-9][0-9]*$ ]]; then
    echo "gone_pid: want one PID, got [$*]" >&2
    return 1
  fi
  # A failed redirection also gives status 1 and no output; it leaves no regular file. If the old
  # file cannot be removed, it could pass for this call's, so that counts as not gone.
  if ! rm -f "$T/gone_pid.err" 2>/dev/null; then return 1; fi
  if st=$(ps -o stat= -p "$1" 2>"$T/gone_pid.err"); then rc=0; else rc=$?; fi
  st=${st//[[:space:]]/}
  if ((rc == 0)); then
    [[ -z $st || $st == Z* ]]
  else
    ((rc == 1)) && [[ -z $st && -f $T/gone_pid.err && ! -s $T/gone_pid.err ]]
  fi
}
# all_gone ROLE: the stubs recorded at least one ROLE process, and gone_pid holds for each.
all_gone() {
  local p n=0
  for p in $(pids_of "$1"); do
    n=$((n + 1))
    gone_pid "$p" || return 1
  done
  ((n > 0))
}
has_pids() { [[ -n $(pids_of "$1") ]]; }
is_zombie() { [[ $(ps -o stat= -p "$1" 2>/dev/null) == *Z* ]]; }
now_us() { printf '%s' "${EPOCHREALTIME/[.,]/}"; }

# The parent delays waitpid so the child stays a zombie during the assertions.
t_alive_rejects_zombie() {
  local pid r
  new_env
  mkdir -p "$T/k"
  # Only the release file lets the parent reap the zombie. If it does not appear within 1200 polls
  # of 0.05 s, the parent writes sync-failed and goes on waiting; cleanup ends it.
  perl -e '
    my ($pids, $release, $sync) = @ARGV;
    my $c = fork() // exit 1;
    if ($c == 0) { exit 0 }
    open(my $f, ">>", $pids) or exit 1;
    print $f "zchild $c\nzparent $$\n";
    close $f;
    my $n = 0;
    until (-e $release) {
      if (++$n == 1200 && open(my $w, ">", $sync)) { close $w }
      select(undef, undef, undef, 0.05);
    }
    waitpid($c, 0);
  ' "$T/k/stall.pids" "$T/k/release" "$T/k/sync-failed" &
  pid=$!
  chk_true "alive_rejects_zombie: the parent records the child PID" wait_for 60 has_pids zchild
  chk_true "alive_rejects_zombie: the child becomes a zombie" wait_for 60 is_zombie "$(pids_of zchild)"
  chk_true "alive_rejects_zombie: the parent runs" alive zparent
  chk_true "alive_rejects_zombie: kill -0 still finds the zombie" kill -0 "$(pids_of zchild)"
  if alive zchild; then r=counted; else r=rejected; fi
  chk "alive_rejects_zombie: alive rejects the zombie" rejected "$r"
  chk_true "alive_rejects_zombie: gone_pid counts the zombie" gone_pid "$(pids_of zchild)"
  chk_true "alive_rejects_zombie: all_gone counts the zombie" all_gone zchild
  chk_true "alive_rejects_zombie: gone_pid rejects the running parent" not gone_pid "$(pids_of zparent)"
  chk_true "alive_rejects_zombie: gone_pid rejects two PIDs in one word, both of them gone" not gone_pid "$(pids_of zchild) $(pids_of zchild)"
  chk_true "alive_rejects_zombie: gone_pid rejects an empty PID" not gone_pid ''
  mkdir -p "$T/xbin"
  printf '#!/bin/sh\necho "ps: cannot read the process table" >&2\nexit 1\n' >"$T/xbin/ps"
  chmod +x "$T/xbin/ps"
  chk_true "alive_rejects_zombie: gone_pid counts a failing ps as not gone" not env_path "$T/xbin" gone_pid "$(pids_of zchild)"
  : >"$T/k/release"
  wait "$pid"
  HOLDER=$pid
  reap_holder
  chk_true "alive_rejects_zombie: gone_pid counts the reaped child" gone_pid "$(pids_of zchild)"
  # A read-only test directory: the redirection fails and leaves no file to test.
  rm -f "$T/gone_pid.err"
  chmod 0500 "$T"
  chk_true "alive_rejects_zombie: gone_pid counts a failed stderr redirection as not gone" \
    not gone_pid "$(pids_of zchild)" 2>/dev/null
  # The same, with a stale empty err file that the harness can neither remove nor write.
  chmod 0700 "$T"
  : >"$T/gone_pid.err"
  chmod 0400 "$T/gone_pid.err"
  chmod 0500 "$T"
  chk_true "alive_rejects_zombie: gone_pid counts a stale err file it cannot remove as not gone" \
    not gone_pid "$(pids_of zchild)" 2>/dev/null
  chmod 0700 "$T"
  chmod 0600 "$T/gone_pid.err"
}
not() { ! "$@"; }
# env_path DIR CMD...: runs the function or command CMD with DIR first on PATH.
env_path() {
  local PATH="$1:$PATH"
  "${@:2}"
}

t_killed_with_read_stalled() {
  local pid
  new_env
  touch "$T/k/pods.stall"
  export DBSW_DEADLINE_AT=$(($(now) + 600))
  "$SCRIPT" mysql-move worker-node >"$T/out" 2>"$T/err" &
  pid=$!
  chk_true "killed_with_read_stalled: the pod read stalls" wait_for 60 test -e "$T/k/stall.ready"
  chk_true "killed_with_read_stalled: the lock is held while the read stalls" lock_held "$DBSW_LOCK_FILE"
  kill -KILL "$pid"
  wait "$pid" 2>/dev/null
  chk "killed_with_read_stalled: the script died of SIGKILL" 137 "$?"
  chk "killed_with_read_stalled: no result line" 0 "$(wc -c <"$T/out" | tr -d ' ')"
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
    export DBSW_DEADLINE_AT=$(($(now) + 600))
    "$SCRIPT" mysql-move worker-node >"$T/out1" 2>"$T/err1" &
    first=$!
    wait_for 60 test -e "$T/k/stall.ready"
    "$SCRIPT" mysql-move worker-node >"$T/out" 2>"$T/err" &
    second=$!
    chk_true "second_caller_waits ($variant): the second caller is blocked on the lock" wait_for 60 blocked_on_lock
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

# The read ignores SIGTERM and has a child that keeps stdout open, so only timeout's SIGKILL, 5 s
# after its SIGTERM, can end it; --foreground leaves the child running.
t_read_ignores_term() {
  local pid
  new_env
  printf 'ignore-term child\n' >"$T/k/pods.stall"
  export DBSW_DEADLINE_AT=$(($(now) + 600))
  direct_bg "$(dl_cut ' get pods ' "$T/cut-go")" mysql-check worker-node
  pid=$BG_PID
  chk_true "read_ignores_term: the read stalls" wait_for 60 test -e "$T/k/stall.ready"
  chk_true "read_ignores_term: the read is running" alive cmd
  chk_true "read_ignores_term: its TERM-ignoring child is running" alive child
  : >"$T/cut-go"
  wait "$pid"
  RC=$?
  expect_result "read_ignores_term: deadline" 10 skip deadline
  expect_dl_cut "read_ignores_term"
  chk_true "read_ignores_term: timeout killed the read" wait_for 60 all_gone cmd
  chk_true "read_ignores_term: the child outlives the timeout (--foreground)" alive child
  release_stalls
  chk_true "read_ignores_term: cleanup ended the surviving child" all_gone child
}

# The script waits for the metric lock while it holds the maintenance lock: a publisher takes
# the metric lock after check 6 and before check 3 runs again. A SIGKILL at that point must
# free the maintenance lock at once.
t_killed_in_metric_wait() {
  local pid
  new_env
  export STUB_FLOCK_PRE="while [ ! -e '$T/go' ] && [ ! -e '$T/k/release' ]; do sleep 0.1; done"
  "$SCRIPT" mysql-move worker-node >"$T/out" 2>"$T/err" &
  pid=$!
  chk_true "killed_in_metric_wait: check 6 took the lock" wait_for 60 grep -qxF "flock-acquired @$DBSW_LOCK_FILE" "$STUB_LOG"
  hold_lock "$METRIC.lock" 600
  touch "$T/go"
  chk_true "killed_in_metric_wait: the script waits for the metric lock" wait_for 60 grep -qxF "flock-blocked @$METRIC.lock" "$STUB_LOG"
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
  chk_true "read_orphan_keeps_stdout: the orphan is alive" alive orphan
  chk_true "read_orphan_keeps_stdout: the maintenance lock is free" lock_free "$DBSW_LOCK_FILE"
  release_stalls
}

# main keeps a copy of the caller's stdout for the result line. A read child left running must not
# inherit it: the caller reads stdout through a pipe and must see EOF once the call has exited.
t_orphan_does_not_hold_caller_stdout() {
  new_env
  touch "$T/k/pods.orphan"
  {
    "$SCRIPT" mysql-move worker-node 2>"$T/err"
    echo "$?" >"$T/rc"
  } | {
    cat >"$T/out"
    : >"$T/eof"
  } &
  chk_true "orphan_does_not_hold_caller_stdout: the call exits" wait_for 300 test -e "$T/rc"
  chk_true "orphan_does_not_hold_caller_stdout: the orphan is alive" alive orphan
  chk_true "orphan_does_not_hold_caller_stdout: the pipe reader sees EOF while the orphan runs" wait_for 300 test -e "$T/eof"
  chk_true "orphan_does_not_hold_caller_stdout: the orphan is still alive after EOF" alive orphan
  release_stalls
  wait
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
  chk "read_late_writer: attempt 2 was valid, no third read; then the body's one pod list" 3 "$(count '^kubectl -n databases get pods' "$STUB_LOG")"
  release_stalls
}

# A Ctrl-C reaches the terminal's foreground process group. The script runs as the leader of
# its own group, and the harness sends SIGINT to that group while a pod read stalls.
t_ctrl_c_ends_read() {
  local pid rc
  new_env
  touch "$T/k/pods.stall"
  # A call that waited for the read would wait for the deadline; the 60 s SIGKILL comes long
  # before it, so the status tells the two apart.
  export DBSW_DEADLINE_AT=$(($(now) + 600))
  # A background job of this shell ignores SIGINT; perl restores the default before exec.
  # shellcheck disable=SC2016 # Perl code
  "$REAL_PERL" -e '$SIG{INT} = "DEFAULT"; setpgrp(0, 0); exec { $ARGV[0] } @ARGV or exit 127' \
    "$SCRIPT" mysql-move worker-node >"$T/out" 2>"$T/err" &
  pid=$!
  # The group SIGINT goes out only after the script reached its stalled read (stall.ready).
  if wait_for 60 test -e "$T/k/stall.ready"; then
    ok "ctrl_c_ends_read: the pod read stalls"
    kill -INT -- -"$pid"
  else
    bad "ctrl_c_ends_read: the pod read stalls"
  fi
  # If the script outlives the SIGINT, the SIGKILL after 60 s reaches the script only, not its
  # stalled read; release_stalls at the end ends that read.
  wait_or_kill "$pid" 60
  rc=$WOK_RC
  chk_true "ctrl_c_ends_read: the read ended" wait_for 60 all_gone cmd
  # Before the marker write no guard is armed: SIGINT ends the call with its usual status.
  chk "ctrl_c_ends_read: the usual SIGINT status" 130 "$rc"
  chk "ctrl_c_ends_read: no result line" 0 "$(wc -c <"$T/out" | tr -d ' ')"
  chk_true "ctrl_c_ends_read: the maintenance lock is free" lock_free "$DBSW_LOCK_FILE"
  release_stalls
}

# The prune find stalls under the lock; after a SIGKILL of the script, another caller must get
# the lock at once while the find still runs.
t_killed_in_prune() {
  local pid
  new_env
  export DBSW_DEADLINE_AT=$(($(now) + 600))
  PATH="$STUBS/stall-find:$PATH" "$SCRIPT" mysql-move worker-node >"$T/out" 2>"$T/err" &
  pid=$!
  chk_true "killed_in_prune: the prune find stalls" wait_for 60 test -e "$T/k/find.stalled"
  chk "killed_in_prune: the maintenance lock is held during the prune" held "$(lock_probe "$DBSW_LOCK_FILE")"
  kill -KILL "$pid"
  wait "$pid" 2>/dev/null
  chk_true "killed_in_prune: the find still runs" alive find
  chk "killed_in_prune: another caller gets the lock at once" free "$(lock_probe "$DBSW_LOCK_FILE")"
  release_stalls
  chk_true "killed_in_prune: no stall watchdog fired" test ! -e "$T/k/sync-failed"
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
  export DBSW_DEADLINE_AT=$(($(now) + 600))
  res=$(
    exec 2>"$T/rd.err"
    # shellcheck disable=SC1090,SC1091
    . "$SCRIPT"
    # shellcheck disable=SC2034 # read_cmd uses this work directory
    WORK_DIR="$T/work"
    # The pause after attempt 1 moves the deadline to the current second, so the deadline has
    # passed when attempt 2 cannot make its temp files.
    eval "real_$(declare -f nolock)"
    # shellcheck disable=SC2329 # read_cmd calls it
    nolock() {
      if [[ $1 == sleep && ! -e $T/dl-moved ]]; then
        printf '%s\n' "$DBSW_DEADLINE_AT" >"$T/dl-moved"
        DBSW_DEADLINE_AT=$(epoch)
      fi
      real_nolock "$@"
    }
    read_cmd '' valid_pod_list kubectl -n databases get pods -o json
    printf '%s' "$READ_RESULT"
  )
  chmod 0700 "$T/work"
  chk "read_deadline_on_temp_failure: deadline, not cannot-read" deadline "$res"
  chk_true "read_deadline_on_temp_failure: the temp-file branch decided" grep -Fq 'the overall deadline has passed' "$T/rd.err"
  chk "read_deadline_on_temp_failure: the first attempt ran" 1 "$(kcalls)"
  chk_true "read_deadline_on_temp_failure: the pause moved the deadline" test -s "$T/dl-moved"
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
    run_bounded $(($(epoch) + 600)) "$T/rb.out" "$T/rb.err" touch "$T/started"
    printf '%s %s' "$RUN_STARTED" "$RUN_RC"
  )
  chk "run_bounded_no_time: with time left, started and 0" "1 0" "$res"
  chk_true "run_bounded_no_time: with time left, the command ran" test -e "$T/started"
  # No other test lets a limit expire by itself, so this pins the duration handed to timeout: the
  # clock is frozen 0.25 s into a second, 42 s before the limit.
  new_env
  (
    # shellcheck disable=SC1090,SC1091 # the script is sourced from a path known only at run time
    . "$SCRIPT"
    unset EPOCHREALTIME
    EPOCHREALTIME=1764400000.250000
    run_bounded 1764400042 "$T/rb.out" "$T/rb.err" true
  )
  chk "run_bounded_no_time: the timeout gets the time left to the limit" \
    "timeout --foreground -k 5 41.750000 true" "$(grep '^timeout' "$STUB_LOG")"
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
  # pg-wait asks about $W: on worker-node, where the primary runs, it would poll for DBSW_PG_WAIT.
  for c in "mysql-check worker-node" "pg-check worker-node" "pg-ready worker-node" "pg-wait $W"; do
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
  hold_lock "$DBSW_LOCK_FILE" 600
  run_sw publish-metric
  chk "publish_metric_under_held_lock: the lock was held until the call returned" held "$(lock_probe "$DBSW_LOCK_FILE")"
  stop_holder
  chk "publish_metric_under_held_lock: exit 0" 0 "$RC"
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
  new_env
  export STUB_PHASE1=STALL DBSW_DEADLINE_AT=$(($(now) + 600))
  move_direct "$(dl_cut maintenance-state.sh)" mysql-move worker-node
  expect_result "ms_stalls: a stalled systemctl ends at the deadline" 10 skip deadline
  chk_true "ms_stalls: refused by check 7" grep -q ' step=dispatch-maintenance ' "$T/out"
  expect_dl_cut "ms_stalls"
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
  hold_lock "$METRIC.lock" 600
  run_sw clear-stop run-B
  chk "clear_stop_metric_lock_held: the lock was held until the call returned" held "$(lock_probe "$METRIC.lock")"
  stop_holder
  chk "clear_stop_metric_lock_held: exit 4" 4 "$RC"
  chk_true "clear_stop_metric_lock_held: marker gone" test ! -e "$MARK/run-B"
  chk_true "clear_stop_metric_lock_held: stderr names the stale metric" grep -q 'metric stale until the next publish-metric' "$T/err"
  chk_true "clear_stop_metric_lock_held: the call waited for the metric lock" grep -qxF "flock-blocked @$METRIC.lock" "$STUB_LOG"
  chk_true "clear_stop_metric_lock_held: the wait has a 10 s bound" \
    grep -qE "^flock -w 10 [0-9]+ @${METRIC//./\\.}\\.lock$" "$STUB_LOG"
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
  # The rm unlinks the marker, then dies with a signal status: the marker is gone, so it counts.
  new_env
  touch "$MARK/A"
  write_metric 1 1764400000
  rm_dies "$MARK/A"
  PATH="$T/xbin:$PATH" run_sw clear-stop A
  chk "clear_stop_removal_fails: rm killed after its unlink, exit 0" 0 "$RC"
  chk_true "clear_stop_removal_fails: rm killed after its unlink, A gone" test ! -e "$MARK/A"
  chk "clear_stop_removal_fails: rm killed after its unlink, metric republished" "0 0" "$(metric active) $(metric since_seconds)"
  chk_true "clear_stop_removal_fails: rm killed after its unlink, the log names the rm status" grep -qF "rm of $MARK/A exited non-zero" "$T/err"
  # The rm leaves the marker, and the lookup after it fails other than with ENOENT.
  new_env
  touch "$MARK/A"
  write_metric 1 1764400000
  lookup_fails_after_rm "$MARK/A"
  PATH="$T/xbin:$PATH" run_sw clear-stop A
  chk "clear_stop_removal_fails: lookup fails after the rm, exit 3, A kept, metric republished as 1" "3 yes 1 1" \
    "$RC $(if [[ -e $MARK/A ]]; then echo yes; fi) $(metric active) $(pub_attempts)"
  chk_true "clear_stop_removal_fails: lookup fails after the rm, the log says so" grep -qF "cannot remove $MARK/A, or cannot look it up" "$T/err"
  # No marker at any time: the first lookup fails, rm fails with ENOENT, the second lookup says
  # absent. Nothing shows that this call removed a marker.
  new_env
  write_metric 1 1764400000
  probe_wrapper "$MARK/A" "if [ ! -e '$T/probe-once' ]; then : >'$T/probe-once'; exit 2; fi"
  PATH="$T/xbin:$PATH" run_sw clear-stop A
  chk "clear_stop_removal_fails: first lookup fails, no marker, exit 3, metric republished as 0" "3 0 1" "$RC $(metric active) $(pub_attempts)"
  chk_true "clear_stop_removal_fails: first lookup fails, no marker, the log says so" grep -qF "cannot tell whether run A had a stop marker" "$T/err"
  # The first lookup fails, and the rm removes the marker: the removal counts.
  new_env
  touch "$MARK/A"
  write_metric 1 1764400000
  probe_wrapper "$MARK/A" "if [ ! -e '$T/probe-once' ]; then : >'$T/probe-once'; exit 2; fi"
  PATH="$T/xbin:$PATH" run_sw clear-stop A
  chk "clear_stop_removal_fails: first lookup fails, rm succeeds, exit 0, A gone, metric 0, one publication" "0 absent 0 1" \
    "$RC $(if [[ -e $MARK/A ]]; then echo kept; else echo absent; fi) $(metric active) $(pub_attempts)"
  chk_true "clear_stop_removal_fails: first lookup fails, rm succeeds, the log says removed" grep -qF "removed the stop marker of run A" "$T/err"
}

# list_wrappers MODE [GATE]: a mktemp -d wrapper puts the work directory under $T, and a find
# wrapper, after it has written the marker list, breaks it once: MODE chmod makes it unreadable,
# MODE dir replaces it with a directory, so the open succeeds and the first read fails. If GATE is
# given, the find wrapper acts only once GATE exists.
list_wrappers() {
  local act code
  mkdir -p "$T/xbin"
  # shellcheck disable=SC2016 # shell text for the wrapper
  case $1 in
  chmod) act='chmod 0 "$l"' ;;
  dir) act='rm -f "$l" && mkdir "$l"' ;;
  fifo | fifoswap) act='rm -f "$l" && mkfifo "$l" && { '"'$T/fifo-writer'"' "$l" '"$1"' & echo $! >'"'$T/fifo-writer.pid'"'; }' ;;
  tail | swap) act='printf x >>"$l"' ;;
  nowriter) act='rm -f "$l" && mkfifo "$l"' ;;
  esac
  if [[ $1 == swap ]]; then
    # A stat wrapper logs each size read; before a size read by the list's path, it replaces the
    # list with a copy one byte shorter, whose size equals the count.
    # shellcheck disable=SC2016 # Perl code
    code='open(my $i, "<", $ARGV[0]) or exit 1; local $/; my $d = <$i>; chop $d; open(my $o, ">", "$ARGV[0].new") or exit 1; print $o $d; close $o or exit 1; rename("$ARGV[0].new", $ARGV[0]) or exit 1'
    cat >"$T/xbin/stat" <<EOF
#!/bin/sh
for a; do last=\$a; done
case "\$*" in *%s*) echo "\$last" >>'$T/size-reads' ;; esac
case "\$*:\$last" in *%s*/markers) '$REAL_PERL' -e '$code' "\$last" || exit 1 ;; esac
exec '$(command -v stat)' "\$@"
EOF
    chmod +x "$T/xbin/stat"
  fi
  # The FIFO's writer opens it, marks the open, writes nothing and closes it. It has no alarm:
  # one that fired before the script's open would leave that open waiting forever. list_case
  # ends a writer that never got a reader.
  # shellcheck disable=SC2016 # Perl code
  # In mode fifoswap, it puts an empty regular file at the list's path before it closes, so the
  # path and the script's open fd disagree when the script tests the list.
  code='open(my $f, ">", $ARGV[0]) or exit 1; open(my $m, ">", $ARGV[1]) and close $m; if ($ARGV[2] eq "fifoswap") { unlink $ARGV[0]; open(my $r, ">", $ARGV[0]) and close $r }'
  # shellcheck disable=SC2016 # shell text for the writer
  printf '#!/bin/sh\nexec %s -e %s "$1" %s "$2"\n' "'$REAL_PERL'" "'$code'" "'$T/fifo-opened'" >"$T/fifo-writer"
  chmod +x "$T/fifo-writer"
  # shellcheck disable=SC2016 # shell text for the wrappers
  printf '#!/bin/sh\nif [ "$#" = 1 ] && [ "$1" = -d ]; then exec %s -d %s; fi\nexec %s "$@"\n' \
    "$(command -v mktemp)" "'$T/wd.XXXXXX'" "$(command -v mktemp)" >"$T/xbin/mktemp"
  # shellcheck disable=SC2016 # shell text for the wrappers
  printf '#!/bin/sh\n%s "$@"\nrc=$?\nif [ -e %s ] && [ ! -e %s ]; then for l in %s/wd.*/markers; do if [ -f "$l" ]; then %s && : >%s; fi; done; fi\nexit "$rc"\n' \
    "$(command -v find)" "'${2:-/}'" "'$T/list-broken'" "'$T'" "$act" "'$T/list-broken'" >"$T/xbin/find"
  chmod +x "$T/xbin/mktemp" "$T/xbin/find"
}
# The marker list cannot be opened: the drift-heal publishes the unlistable value (1 0), never the
# empty value (0 0).
t_list_open_fails() {
  local name="list_open_fails"
  new_env
  touch "$MARK/A"
  set_mtime 1764400000 "$MARK/A"
  write_metric 1 1764400000
  list_wrappers chmod
  PATH="$T/xbin:$PATH" run_sw publish-metric
  chk_true "$name: the wrapper broke the list" test -e "$T/list-broken"
  chk "$name: exit, active, since" "0 1 0" "$RC $(metric active) $(metric since_seconds)"
}
# The marker list opens, and the first read fails (EISDIR): the loop ends as at EOF. The
# regular-file test then rejects the directory; its size would not match the 0 bytes read either.
t_list_read_fails() {
  local name="list_read_fails"
  new_env
  touch "$MARK/A"
  set_mtime 1764400000 "$MARK/A"
  write_metric 1 1764400000
  list_wrappers dir
  PATH="$T/xbin:$PATH" run_sw publish-metric
  chk_true "$name: the wrapper broke the list" test -e "$T/list-broken"
  chk "$name: exit, active, since" "0 1 0" "$RC $(metric active) $(metric since_seconds)"
  # The cleanup listing fails the same way while run-B exists: no moved line.
  name="list_read_fails: cleanup"
  move_env
  touch "$MARK/run-B"
  list_wrappers dir "$T/gate"
  # shellcheck disable=SC2016 # shell text for move_direct
  PATH="$T/xbin:$PATH" move_direct "$(at_cmd move_cleanup list_markers ': >"$T/gate"')"
  chk_true "$name: the wrapper broke the cleanup list" test -e "$T/list-broken"
  expect_result "$name" 20 stop marker-not-removed
  chk "$name: run-B and this run's marker" "yes kept" "$(if [[ -e $MARK/run-B ]]; then echo yes; fi) $(own_marker)"
  # The list becomes a FIFO whose writer writes nothing: the read ends at EOF at once, and the
  # FIFO's size 0 equals the 0 bytes read, so only the regular-file test rejects the listing.
  # A directory cannot show this on APFS, ext4 or tmpfs: its size is never 0 there.
  name="list_read_fails: fifo"
  list_case fifo
  # The same FIFO, and an empty regular file at the list's path by the time the script tests it:
  # only the test of the open fd rejects the listing.
  name="list_read_fails: fifo, path replaced"
  list_case fifoswap
  # A final record without its NUL: read returns false on it, so the count stays 1 byte short.
  name="list_read_fails: short read"
  list_case tail
  # The same short list, and a stat wrapper that would replace it by path before the size read.
  name="list_read_fails: list replaced after the read"
  list_case swap
  chk "$name: one size read, through the open fd" 1 "$(grep -c '^/dev/fd/[0-9]*$' "$T/size-reads")"
  chk "$name: no size read by path" 0 "$(grep -vc '^/dev/fd/[0-9]*$' "$T/size-reads")"
}
# run_watched's bound and supervision. tests/fixtures/README.md gives each case's setup and
# expected result.
t_run_bound() {
  local name="run_bound" how reports want want_s hold drop_trap lpid args line_want hrc st HOOK_HELPER eof_read
  # shellcheck disable=SC2329 # called through run_watched
  note_hit() { reports+=("$1"); }
  # Fake timer text: read the cancel FIFO until EOF; if 60 s pass without a line, exit 13, so a
  # timeout cannot pass for the supervisor's cancel.
  # shellcheck disable=SC2016 # shell text for the fake timers
  eof_read='rc=0; while ((rc == 0)); do IFS= read -r -t 60 _; rc=$?; done; if ((rc > 128)); then exit 13; fi'
  # shellcheck disable=SC2016 # shell text for move_direct
  hold='n=0; until [ -e "$T/usr1-stop" ] || [ $n -ge 600 ]; do kill -USR1 $$; sleep 0.2; n=$((n + 1)); done;'
  # $! is the supervisor in both dropped cases: the handler waits until bash has reaped it.
  # shellcheck disable=SC2016 # shell and Perl text for the trap
  drop_trap=': >"$T/in-handler"; "$REAL_PERL" -e '\''my $n = 0; while (kill 0, $ARGV[0]) { exit 1 if ++$n > 6000; select(undef, undef, undef, 0.1) }'\'' "$!"'
  chk "$name: text, status 137" "the run passed its 7 s bound; the run ended with status 137" "$(RUN_LIMIT=7 run_hit_text bound 137)"
  chk "$name: text, status 0" "the run passed its 7 s bound; the run ended with status 0" "$(RUN_LIMIT=7 run_hit_text bound 0)"
  chk "$name: text, a failed timer" "the run's timer failed with status 3; the run ended with status 137" \
    "$(run_hit_text timer-failed:3 137)"
  # The run's PID is 11 and the timer's 22. Only these checks cover both jobs ending before
  # `wait -n`: a hook that waits there for both, with builtins, makes bash drop the ended jobs, so
  # `wait -n %1 %2` reports "no such job" (bash 5.2.21 and 5.3.20).
  for args in "11 0 11 12|pass 0 E 12" "11 0 11 137|timer-failed:137 0 E" "11 0 11 10|bound 0 E" "11 0 11 11|startup 0 E" \
    "11 5 11 3|timer-failed:3 5 E" "22 10 11 137|bound 137 E" "22 11 11 137|startup 137 E" "22 3 11 137|timer-failed:3 137 E" \
    "22 137 11 0|timer-failed:137 0 E" "22 12 11 137|timer-failed:12 137 E" "'' 127 11 127|wait-failed:127 127 E"; do
    line_want=${args#*|}
    args=${args%|*}
    eval "sup_line $args E 1"
    chk "$name: sup_line $args" "$line_want" "$SUP_LINE"
  done
  sup_line 33 0 11 137 E 0 33
  chk "$name: sup_line, the wait bound named first" "wait-bound 137 E" "$SUP_LINE"
  sup_line 33 1 11 137 E 0 33
  chk "$name: sup_line, the wait bound's sleep failed" "wait-bound-failed:1 137 E" "$SUP_LINE"
  chk "$name: text, a failed wait bound" "the sleep that bounds the supervisor's wait failed with status 1; the run ended with status 137" \
    "$(run_hit_text wait-bound-failed:1 137)"
  chk "$name: text, a timer that outlived the poll" "the run's timer had not ended 2 s after the supervisor closed its input; the run ended with status 127" \
    "$(RUN_ACK_LIMIT=1.5 run_hit_text timer-unended 127)"
  chk "$name: text, ps that kept failing" \
    "the process-group lookup failed on all 21 tries, so the supervisor sent no kill to the run's process group and did not wait for the run" \
    "$(RUN_ACK_LIMIT=2 run_hit_text group-unknown -)"
  chk "$name: text, an anchor that did not start" \
    "the run's anchor did not start in the run's own process group, or the run could not record its PID, so the run's command did not run; the run ended with status 125" \
    "$(run_hit_text anchor-failed 125)"
  chk "$name: text, a pass with no start record" \
    "the run's start record does not say started, so the supervisor cannot tell whether the run's command ran; the run ended with status 0" \
    "$(run_hit_text start-unverified 0)"
  RUN_LIMIT=0.5 RUN_START_LIMIT=08 RUN_WAIT_LIMIT='' wait_bound_secs
  chk "$name: wait_bound_secs, a fraction and a leading zero" 18 "$RUN_WAIT_LIMIT_SECS"
  RUN_LIMIT=abc RUN_START_LIMIT=x RUN_WAIT_LIMIT='' wait_bound_secs
  chk "$name: wait_bound_secs, limits that are not numbers" 3000 "$RUN_WAIT_LIMIT_SECS"
  RUN_LIMIT=7 RUN_START_LIMIT='' RUN_WAIT_LIMIT='' wait_bound_secs
  chk "$name: wait_bound_secs, an empty start limit" 1214 "$RUN_WAIT_LIMIT_SECS"
  RUN_WAIT_LIMIT=x wait_bound_secs
  chk "$name: wait_bound_secs, RUN_WAIT_LIMIT=x" x "$RUN_WAIT_LIMIT_SECS"
  RUN_LIMIT=1e4 RUN_START_LIMIT=.5 RUN_WAIT_LIMIT='' wait_bound_secs
  chk "$name: wait_bound_secs, an exponent and a leading dot, as perl reads them" 20002 "$RUN_WAIT_LIMIT_SECS"
  RUN_LIMIT=1000000000000001 RUN_START_LIMIT=999999999999999 RUN_WAIT_LIMIT='' wait_bound_secs
  chk "$name: wait_bound_secs, 16 digits past the range and 15 digits within it" 2000000000001798 "$RUN_WAIT_LIMIT_SECS"
  RUN_LIMIT=-5 RUN_START_LIMIT=2e15 RUN_WAIT_LIMIT='' wait_bound_secs
  chk "$name: wait_bound_secs, a negative and a too-large limit take the defaults" 3000 "$RUN_WAIT_LIMIT_SECS"
  chk "$name: text, the wait bound" "the supervisor's wait named its 7 s bound, not the run or its timer; the run ended with status 137" \
    "$(RUN_WAIT_LIMIT=7 run_hit_text wait-bound 137)"
  chk "$name: text, the wait bound's default" "the supervisor's wait named its 3000 s bound, not the run or its timer; the run ended with status 137" \
    "$(
      unset RUN_WAIT_LIMIT RUN_LIMIT RUN_START_LIMIT
      run_hit_text wait-bound 137
    )"
  for args in "0|timer-failed:12 0 E" "expired|ack-expired:12 0 E" "unnamed|ack-wait-failed:12 0 E" "bound-failed:1|ack-bound-failed:1 0 E"; do
    sup_line 11 0 11 12 E "${args%|*}"
    chk "$name: sup_line 11 0 11 12, ACK ${args%|*}" "${args#*|}" "$SUP_LINE"
  done
  chk "$name: text, an expired ack bound" "the wait for the timer's answer named the 7 s sleep, not the timer (status 137); the run ended with status 0" \
    "$(RUN_ACK_LIMIT=7 run_hit_text ack-expired:137 0)"
  chk "$name: text, a failed ack bound" "the sleep that bounds the timer's answer failed with status 1; the run ended with status 0" \
    "$(run_hit_text ack-bound-failed:1 0)"
  # RUN_BOUND_CASES: test only; a mutant run picks the cases that cannot hang under its mutant.
  for how in ${RUN_BOUND_CASES:-blocked delayed startup interrupted ended dropped dropped-early timer-fails timer-killed timer-killed-late timer-no-ack timer-silent ack-sleep-fails ack-term fifo-fails no-line wait-fails stamps-fifo hook-helper leftover nested nested-subshell}; do
    reports=()
    RC=sentinel RUN_HIT=sentinel RUN_WHY=sentinel RUN_TIMER_RC=sentinel
    new_env
    touch "$MARK/A"
    list_wrappers nowriter
    mkfifo "$T/hold"
    case $how in
    blocked)
      RUN_LIMIT=3 RUN_READY="$T/list-broken" RUN_STAMPS="$T/stamps" RUN_REPORT=note_hit PATH="$T/xbin:$PATH" \
        run_sw publish-metric
      want="bound run_bound: the run passed its 3 s bound"
      ;;
    delayed)
      RUN_LIMIT=1 RUN_READY="$T/list-broken" RUN_STAMPS="$T/stamps" RUN_REPORT=note_hit RUN_LABEL="the delayed run" \
        PATH="$T/xbin:$PATH" move_direct 'sleep 2' publish-metric
      want="bound the delayed run: the run passed its 1 s bound"
      ;;
    startup)
      # If the startup watchdog never gives up, a backstop writes the ready file after 1200 polls
      # of 0.1 s, so the 1 s bound ends the run and the report names the wrong reason.
      # shellcheck disable=SC2016 # Perl code
      "$REAL_PERL" -e 'my $n = 0; until (-e $ARGV[0]) { if (++$n == 1200) { open(my $f, ">", $ARGV[1]); exit } select(undef, undef, undef, 0.1) }' \
        "$T/startup-done" "$T/never" &
      HOLDER=$!
      RUN_LIMIT=1 RUN_READY="$T/never" RUN_START_LIMIT=2 RUN_REPORT=note_hit RUN_LABEL="the stalled start" \
        PATH="$T/xbin:$PATH" move_direct : publish-metric
      : >"$T/startup-done"
      reap_holder
      want="startup the stalled start: $T/never did not appear within 2 s"
      ;;
    interrupted | ended)
      # shellcheck disable=SC2016 # shell text for the trap
      trap 'if ((RUN_RETRIES > 0)); then : >"$T/usr1-stop"; fi' USR1
      # shellcheck disable=SC2016 # shell text for move_direct
      if [[ $how == interrupted ]]; then
        RUN_LIMIT=1 RUN_READY="$T/usr1-stop" RUN_STAMPS="$T/stamps" RUN_REPORT=note_hit RUN_LABEL="the interrupted run" \
          move_direct "$hold"' exec 3<"$T/hold"; exit 0' publish-metric
      else
        RUN_LIMIT=600 RUN_REPORT=note_hit RUN_LABEL="the run that ends" move_direct "$hold"' exit 0' publish-metric
      fi
      trap - USR1
      chk_true "$name: $how: the harness retried an interrupted wait ($RUN_RETRIES)" test "$RUN_RETRIES" -ge 1
      want="bound the interrupted run: the run passed its 1 s bound"
      ;;
    dropped)
      # shellcheck disable=SC2064 # drop_trap holds the handler's text; it expands nothing now
      trap "$drop_trap" USR1
      # shellcheck disable=SC2016 # shell text for move_direct
      RUN_LIMIT=600 RUN_REPORT=note_hit RUN_LABEL="the dropped run" move_direct \
        'kill -USR1 $$; n=0; until [ -e "$T/in-handler" ] || [ $n -ge 6000 ]; do sleep 0.1; n=$((n + 1)); done; kill -KILL $BASHPID' publish-metric
      trap - USR1
      chk_true "$name: $how: the trap ran" test -e "$T/in-handler"
      ;;
    dropped-early)
      # shellcheck disable=SC2064 # drop_trap holds the handler's text; it expands nothing now
      trap "$drop_trap" USR1
      # shellcheck disable=SC2016 # shell text for the hook and for move_direct
      RUN_LIMIT=600 RUN_HOOK_AT=sup-launched RUN_HOOK='kill -USR1 $$' RUN_REPORT=note_hit RUN_LABEL="the run dropped early" \
        move_direct 'n=0; until [ -e "$T/in-handler" ] || [ $n -ge 6000 ]; do sleep 0.1; n=$((n + 1)); done; kill -KILL $BASHPID' publish-metric
      trap - USR1
      chk_true "$name: $how: the trap ran" test -e "$T/in-handler"
      chk "$name: $how: no retry" 0 "$RUN_RETRIES"
      ;;
    timer-fails | timer-killed)
      # The timer exits 3 (timer-fails) or SIGKILLs itself (timer-killed) at once, before it arms,
      # so `wait -n` names it first. If the supervisor did not SIGKILL the run, a
      # backstop releases the run: from the 600th poll of 0.1 s on, it tries at each poll to open
      # $T/hold for writing without blocking, until the open finds the run's reader or fails-done
      # exists. The run then exits 0, and the status check fails instead of the call hanging.
      st=3
      printf '#!/bin/sh\nexit 3\n' >"$T/perl-fail"
      # shellcheck disable=SC2016 # shell text for the fake timer
      if [[ $how == timer-killed ]]; then st=137 && printf '#!/bin/sh\nkill -KILL $$\n' >"$T/perl-fail"; fi
      chmod +x "$T/perl-fail"
      # shellcheck disable=SC2016 # Perl code
      "$REAL_PERL" -MFcntl -e 'my $n = 0; until (-e $ARGV[0]) { if (++$n >= 600 && sysopen(my $f, $ARGV[1], O_WRONLY | O_NONBLOCK)) { close $f; exit } select(undef, undef, undef, 0.1) }' \
        "$T/fails-done" "$T/hold" &
      HOLDER=$!
      # shellcheck disable=SC2016 # shell text for move_direct
      REAL_PERL="$T/perl-fail" RUN_LIMIT=600 RUN_REPORT=note_hit RUN_LABEL="the run with a failed timer" \
        move_direct 'exec 3<"$T/hold"; exit 0' publish-metric
      : >"$T/fails-done"
      reap_holder
      want="timer-failed:$st the run with a failed timer: the run's timer failed with status $st"
      ;;
    timer-killed-late)
      # The fake timer reads its stdin, the cancel FIFO, until EOF, then SIGKILLs itself; if 60 s
      # pass without a line, it exits 13 instead. The supervisor closes the FIFO only after
      # `wait -n` has named the run, so the cancel finds a timer that the supervisor did not end.
      {
        printf '#!%s\n' "$BASH"
        printf '%s\n' "$eof_read" 'kill -KILL $$'
      } >"$T/perl-late"
      chmod +x "$T/perl-late"
      REAL_PERL="$T/perl-late" RUN_LIMIT=600 RUN_REPORT=note_hit RUN_LABEL="the run with a late-killed timer" \
        move_direct 'exit 0' publish-metric
      chk "$name: $how: the timer's status, the run's own status, a hit, one report" \
        "timer-failed:137 0 1 1 the run with a late-killed timer: the run's timer failed with status 137; the run ended with status 0" \
        "$RUN_WHY $RC $RUN_HIT ${#reports[@]} ${reports[*]}"
      continue
      ;;
    timer-no-ack)
      # The fake timer reads the cancel FIFO until EOF, as the perl timer does, then exits 12
      # without the ack file (13 if 60 s pass without a line). So `wait -n` names the run first,
      # and only the missing ack file separates this 12 from the timer's answer.
      {
        printf '#!%s\n' "$BASH"
        printf '%s\n' "$eof_read" 'exit 12'
      } >"$T/perl-noack"
      chmod +x "$T/perl-noack"
      REAL_PERL="$T/perl-noack" RUN_LIMIT=600 RUN_REPORT=note_hit RUN_LABEL="the run whose timer gives no ack" \
        move_direct 'exit 0' publish-metric
      chk "$name: $how: the timer's status, the run's own status, a hit, one report" \
        "timer-failed:12 0 1 1 the run whose timer gives no ack: the run's timer failed with status 12; the run ended with status 0" \
        "$RUN_WHY $RC $RUN_HIT ${#reports[@]} ${reports[*]}"
      continue
      ;;
    timer-silent)
      # The fake timer never reads the cancel FIFO: it sleeps 20 s, then exits 12, as a stopped
      # timer would after a late CONT. The 1 s ack bound ends first, so the supervisor SIGKILLs the
      # timer. Without the bound, the supervisor would wait 20 s and get a 12 with no ack file.
      printf '#!%s\nexec %q -e %q\n' "$BASH" "$STUB_REAL_PERL" 'select(undef, undef, undef, 20); exit 12' >"$T/perl-silent"
      chmod +x "$T/perl-silent"
      REAL_PERL="$T/perl-silent" RUN_ACK_LIMIT=1 RUN_LIMIT=600 RUN_REPORT=note_hit RUN_LABEL="the run with a silent timer" \
        move_direct 'exit 0' publish-metric
      chk "$name: $how: the expired ack bound, the run's own status, a hit, one report" \
        "ack-expired:137 0 1 1 the run with a silent timer: the wait for the timer's answer named the 1 s sleep, not the timer (status 137); the run ended with status 0" \
        "$RUN_WHY $RC $RUN_HIT ${#reports[@]} ${reports[*]}"
      continue
      ;;
    ack-sleep-fails)
      # The fake timer never answers and, for up to 3600 s, never exits while S, its parent, lives,
      # so only the sleep, which rejects the operand x and exits 1 at once (GNU and BSD sleep), can
      # end the ack wait. The cap ends a timer that read an adoptive parent because S died first.
      # shellcheck disable=SC2016 # Perl code
      printf '#!%s\nexec %q -e %q\n' "$BASH" "$STUB_REAL_PERL" 'my $p = getppid(); for (1 .. 3600) { last if getppid() != $p; select(undef, undef, undef, 1) }' >"$T/perl-mute"
      chmod +x "$T/perl-mute"
      REAL_PERL="$T/perl-mute" RUN_ACK_LIMIT=x RUN_LIMIT=600 RUN_REPORT=note_hit RUN_LABEL="the run whose ack bound fails" \
        move_direct 'exit 0' publish-metric
      chk "$name: $how: the sleep's status, the run's own status, a hit, one report" \
        "ack-bound-failed:1 0 1 1 the run whose ack bound fails: the sleep that bounds the timer's answer failed with status 1; the run ended with status 0" \
        "$RUN_WHY $RC $RUN_HIT ${#reports[@]} ${reports[*]}"
      continue
      ;;
    ack-term)
      # The TERM must reach S after the ack bound's sleep has started, or the case passes without
      # testing its kill: the fake timer matches the sleep by its last two fields, which no other
      # child of S has. A ps sighting of that child shows S alive at that moment; without one, the
      # timer exits 14 and sends no TERM. A trap that missed the sleep would wait its 120 s.
      # A supervisor that ends by TERM writes no status line, so the subshell replaces bad.
      {
        printf '#!%s\n' "$BASH"
        printf '%s\n' "$eof_read"
        # shellcheck disable=SC2016 # shell text for the fake timer
        printf 'n=0\nuntil ps -A -o ppid=,command= | awk -v p="$PPID" %q || ((n >= 600)); do %q 0.1; n=$((n + 1)); done\n' \
          '$1 == p && $(NF - 1) ~ /sleep$/ && $NF == "120" { f = 1 } END { exit !f }' "$STUB_REAL_SLEEP"
        # shellcheck disable=SC2016 # shell text for the fake timer
        printf 'if ((n >= 600)); then exit 14; fi\n: >%q\nkill -TERM "$PPID"\n' "$T/saw-sleep"
        printf 'exec %q -e %q\n' "$STUB_REAL_PERL" 'select(undef, undef, undef, 600)'
      } >"$T/perl-term"
      chmod +x "$T/perl-term"
      (
        # shellcheck disable=SC2329 # called by run_watched
        bad() { printf '%s\n' "$*" >>"$T/bads"; }
        t0=$SECONDS
        REAL_PERL="$T/perl-term" RUN_ACK_LIMIT=120 RUN_LIMIT=600 RUN_LABEL="the run whose ack wait gets TERM" \
          move_direct 'exit 0' publish-metric
        echo "$((SECONDS - t0))" >"$T/term-secs"
      )
      chk "$name: $how: the timer saw the ack bound start" yes "$(if [[ -e $T/saw-sleep ]]; then echo yes; else echo no; fi)"
      chk "$name: $how: one bad, status 143, no status line" \
        "the run whose ack wait gets TERM: the run's supervisor ended with status 143 and wrote no status line" "$(cat "$T/bads" 2>/dev/null)"
      chk_true "$name: $how: the supervisor ended within 60 s ($(cat "$T/term-secs" 2>/dev/null) s)" \
        test "$(cat "$T/term-secs" 2>/dev/null || echo 999)" -lt 60
      continue
      ;;
    fifo-fails)
      # A read-only $ROOT/sup makes mkfifo fail. The case runs in a subshell that replaces bad, so
      # the expected report does not fail the test.
      chmod a-w "$ROOT/sup"
      (
        bad() { printf '%s\n' "$*" >>"$T/bads"; }
        RUN_LABEL="the run with no cancel FIFO" run_watched touch "$T/ran"
        echo "$? $RUN_HIT ${RC:-none}" >"$T/fifo-rc"
      )
      chmod u+w "$ROOT/sup"
      chk "$name: $how: status 1, a hit, no RC, and the run never started" "1 1 none absent" \
        "$(cat "$T/fifo-rc" 2>/dev/null) $(if [[ -e $T/ran ]]; then echo ran; else echo absent; fi)"
      chk_true "$name: $how: one bad that names the run and the FIFO ($(cat "$T/bads" 2>/dev/null))" \
        grep -qx "the run with no cancel FIFO: the harness cannot make the supervisor's FIFOs, so nothing ran: .*" "$T/bads"
      chk "$name: $how: one bad" 1 "$(wc -l <"$T/bads" | tr -d ' ')"
      continue
      ;;
    no-line)
      # The hook replaces printf in the supervisor, so its status line is an empty file, which the
      # harness cannot read. The case runs in a subshell that replaces bad, as in fifo-fails.
      (
        # shellcheck disable=SC2329 # called by run_watched
        bad() { printf '%s\n' "$*" >>"$T/bads"; }
        RUN_LIMIT=600 RUN_HOOK_AT=before-wait RUN_HOOK='printf() { :; }' RUN_LABEL="the run with no status line" \
          move_direct 'exit 0' publish-metric
        echo "$RUN_HIT ${RC:-none} $(sup_left)" >"$T/noline-rc"
      )
      chk "$name: $how: a hit, no RC, no file left in \$ROOT/sup" "1 none 0" "$(cat "$T/noline-rc" 2>/dev/null)"
      chk "$name: $how: one bad that names the run" \
        "the run with no status line: the run's supervisor ended with status 0 and wrote no status line" "$(cat "$T/bads" 2>/dev/null)"
      continue
      ;;
    wait-fails)
      # The hook waits for the run, the timer and the 1 s wait bound by job spec, so the
      # supervisor's `wait -n` names no job and returns 127. A plain `wait` would not do: `wait -n`
      # still names the last job, the bound, after it (bash 5.2.21 and 5.3.20). A wait on the run's
      # PID then still gives its status, 0.
      RUN_LIMIT=1 RUN_WAIT_LIMIT=1 RUN_HOOK_AT=before-wait RUN_HOOK='wait %1 %2 %3' RUN_REPORT=note_hit RUN_LABEL="the run whose wait fails" \
        move_direct 'exit 0' publish-metric
      chk "$name: $how: the reason, the run's status, a hit, one report" \
        "wait-failed:127 0 1 1 the run whose wait fails: the run's supervisor gave the reason 'wait-failed:127'; the run ended with status 0" \
        "$RUN_WHY $RC $RUN_HIT ${#reports[@]} ${reports[*]}"
      continue
      ;;
    stamps-fifo)
      # No process reads the stamps FIFO. If the timer's open blocked there, a backstop releases
      # the run as in timer-fails, then 0.5 s later opens the stamps FIFO for reading and holds it
      # until fifo-done exists. So `wait -n` names the run first, the supervisor's cancel cannot
      # reach a timer blocked in its open, and the released timer exits 10: the line says
      # `bound 0`, and the reason check fails instead of the call hanging.
      mkfifo "$T/stamps-fifo"
      # shellcheck disable=SC2016 # Perl code
      "$REAL_PERL" -MFcntl -e '
        my ($done, $hold, $stamps) = @ARGV;
        my $n = 0;
        until (-e $done) {
          if (++$n >= 600 && sysopen(my $f, $hold, O_WRONLY | O_NONBLOCK)) {
            close $f;
            select(undef, undef, undef, 0.5);
            sysopen(my $g, $stamps, O_RDONLY | O_NONBLOCK);
            select(undef, undef, undef, 0.1) until -e $done;
            exit;
          }
          select(undef, undef, undef, 0.1);
        }
      ' "$T/fifo-done" "$T/hold" "$T/stamps-fifo" &
      HOLDER=$!
      # shellcheck disable=SC2016 # shell text for move_direct
      RUN_LIMIT=1 RUN_STAMPS="$T/stamps-fifo" RUN_REPORT=note_hit RUN_LABEL="the run with an unread stamps FIFO" \
        move_direct 'exec 3<"$T/hold"; exit 0' publish-metric
      : >"$T/fifo-done"
      reap_holder
      want="bound the run with an unread stamps FIFO: the run passed its 1 s bound"
      ;;
    hook-helper)
      # The sup-launched hook starts a helper job, so $! names the helper when the hook returns.
      # shellcheck disable=SC2016 # shell text for the hook and for move_direct
      RUN_LIMIT=600 RUN_HOOK_AT=sup-launched RUN_HOOK='(exit 7) & HOOK_HELPER=$!' RUN_REPORT=note_hit \
        RUN_LABEL="the run whose hook starts a helper" move_direct 'sleep 1; exit 0' publish-metric
      wait "$HOOK_HELPER" 2>/dev/null
      hrc=$?
      chk "$name: $how: the supervisor is registered, a pass, no report; the helper ends 7" "pass 0 12 0 0 7" \
        "$RUN_WHY $RC $RUN_TIMER_RC $RUN_HIT ${#reports[@]} $hrc"
      continue
      ;;
    leftover)
      # The subshell's own bad records the report, so the expected report fails no test. ps runs
      # in the subshell, the leftover's parent, because a zombie that outlives its parent is
      # reaped by init. If run_watched left the leftover running, the subshell ends it.
      (
        # shellcheck disable=SC2329 # called by run_watched
        bad() { printf '%s\n' "$1" >>"$T/leftover"; }
        # run_watched reaches reap_child only after its own CONT, so a stopped leftover there means
        # the CONT is missing; a slow run that pauses before it is elsewhere in the stack.
        # shellcheck disable=SC2329 # called by the USR1 trap
        release() {
          if [[ " ${FUNCNAME[*]} " == *" reap_child "* && $(ps -o stat= -p "$lpid") == T* ]] && kill_job CONT "$lpid"; then
            : >"$T/leftover-released"
          fi
        }
        sleep 600 >/dev/null 2>&1 &
        RUN_SUP=$!
        lpid=$RUN_SUP
        printf '%s\n' "$lpid" >"$T/leftover-pid"
        # The test subshell stops the leftover, so run_watched must send CONT after its TERM: on
        # Linux a stopped job holds the TERM, and the reap would block. The check requires a poll
        # to have seen it stopped.
        if stop_job "$lpid"; then : >"$T/leftover-stopped"; fi
        # The leftover has no status file. The run starts in a directory that holds .tmp and .fifo,
        # the names that a removal with an empty RUN_SF would reach.
        RUN_SF=''
        mkdir "$T/cwd"
        : >"$T/cwd/.tmp"
        : >"$T/cwd/.fifo"
        cd "$T/cwd" || exit 1
        # If the reap blocks, the helper's USR1, every 30 s, makes the trap send CONT through the job
        # spec, and the reap's wait resumes. The helper signals the subshell's PID, passed in, only
        # while it is still its parent, and the subshell kills and reaps the helper after the run. A
        # gap stays between that parent check and the kill.
        trap release USR1
        owner=$BASHPID
        # shellcheck disable=SC2016 # Perl code
        "$STUB_REAL_PERL" -e 'my $p = shift; while (1) { select(undef, undef, undef, 30); last if getppid() != $p; kill "USR1", $p }' "$owner" &
        hp=$!
        RUN_LIMIT=600 RUN_REPORT=note_hit move_direct 'exit 0'
        if kill_job KILL "$hp"; then reap_child "$hp"; fi
        trap - USR1
        printf '%s %s %s\n' "$RUN_WHY" "$RC" "$RUN_HIT" >"$T/leftover-rc"
        ps -o stat= -p "$lpid" >"$T/leftover-ps" 2>/dev/null
        if kill_job KILL "$lpid"; then wait "$lpid" 2>/dev/null; fi
      )
      read -r lpid <"$T/leftover-pid"
      chk "$name: $how: one report that names the leftover supervisor" \
        "run_watched: an earlier run left its supervisor $lpid registered; the harness ends it" "$(cat "$T/leftover")"
      chk "$name: $how: run_watched ended the stopped leftover without the helper's CONT" absent \
        "$(if [[ -e $T/leftover-released ]]; then echo released; else echo absent; fi)"
      chk "$name: $how: the leftover was stopped before the run" yes "$(if [[ -e $T/leftover-stopped ]]; then echo yes; else echo no; fi)"
      chk "$name: $how: the leftover is reaped, no zombie" "" "$(tr -d ' \n' <"$T/leftover-ps")"
      chk "$name: $how: the new run passes with its own status" "pass 0 0" "$(cat "$T/leftover-rc")"
      chk "$name: $how: the working directory keeps .tmp and .fifo" ".tmp .fifo " \
        "$(for f in .tmp .fifo; do if [[ -e $T/cwd/$f ]]; then printf '%s ' "$f"; fi; done)"
      continue
      ;;
    nested | nested-subshell)
      # The hook runs in the supervisor, a subshell of the harness. It clears RUN_HOOK_AT for the
      # nested call, so a missing guard cannot recurse. The nested-subshell hook forks in the
      # supervisor before its wait, against the builtins-only rule. That is safe only because the
      # run exits 0: bash 5.2 drops a job during a foreground child only if a signal ends the job.
      want='RUN_HOOK_AT="" run_watched : >/dev/null'
      if [[ $how == nested-subshell ]]; then want='(RUN_HOOK_AT="" run_watched true) >/dev/null'; fi
      (
        # shellcheck disable=SC2329 # called by run_watched
        bad() { printf '%s\n' "$1" >>"$T/nested"; }
        # shellcheck disable=SC2016 # shell text for the hook
        RUN_LIMIT=600 RUN_HOOK_AT=before-wait RUN_HOOK="$want"'; printf "%s\n" "$?" >"$T/nested-rc"' \
          RUN_REPORT=note_hit move_direct 'exit 0'
        printf '%s %s %s\n' "$RUN_WHY" "$RC" "$RUN_HIT" >"$T/nested-out"
      )
      chk "$name: $how: one report, status 1, the outer run passes with its own status" \
        "run_watched: a nested call from RUN_HOOK or RUN_REPORT runs nothing|1|pass 0 0" \
        "$(cat "$T/nested")|$(cat "$T/nested-rc")|$(cat "$T/nested-out")"
      continue
      ;;
    esac
    # A writer's open that does not block fails with ENXIO if no process has the FIFO open for
    # reading; if one has, the open releases it.
    if [[ $how == interrupted || $how == timer-fails || $how == timer-killed || $how == stamps-fifo ]]; then
      # shellcheck disable=SC2016 # Perl code
      chk_true "$name: $how: no run waits at \$T/hold" "$REAL_PERL" -MFcntl -e \
        'sysopen(my $f, $ARGV[0], O_WRONLY | O_NONBLOCK) ? exit 1 : $!{ENXIO} ? exit 0 : exit 1' "$T/hold"
    fi
    case $how in blocked | delayed) chk_true "$name: $how: the wrapper broke the list" test -e "$T/list-broken" ;; esac
    case $how in blocked) want_s=3 ;; delayed | interrupted) want_s=1 ;; *) want_s='' ;; esac
    if [[ -n $want_s ]]; then
      # shellcheck disable=SC2016 # Perl code
      chk_true "$name: $how: the timer counted at least $want_s s ($(cat "$T/stamps" 2>/dev/null))" "$REAL_PERL" -e \
        'open(my $f, "<", $ARGV[0]) or exit 1; my ($a, $b) = split " ", <$f> // ""; exit !(defined $b && $b - $a >= $ARGV[1] - 0.001)' \
        "$T/stamps" "$want_s"
    fi
    case $how in
    ended | dropped | dropped-early)
      chk "$name: $how: a pass with the run's own status, the timer cancelled, no report" \
        "pass $(if [[ $how == dropped* ]]; then echo 137; else echo 0; fi) 12 0 0" "$RUN_WHY $RC $RUN_TIMER_RC $RUN_HIT ${#reports[@]}"
      continue
      ;;
    esac
    chk "$name: $how: the reason, the run SIGKILLed, a hit" "${want%% *} 137 1" "$RUN_WHY $RC $RUN_HIT"
    chk "$name: $how: one report that names the run and the reason" "1 ${want#* }; the run ended with status 137" \
      "${#reports[@]} ${reports[*]}"
  done
  chk "$name: no status file, cancel FIFO, anchor FIFO or ack file is left" "" "$(ls -A "$ROOT/sup")"
}
# exit_fixture: not a test. t_harness_exit_kills_run runs it in a second harness, with EXIT_DIR set
# to its own test directory and EXIT_HOOK_AT to a run_watched hook stage or empty. The run ignores
# SIGTERM, writes run.ready, then waits at the FIFO EXIT_DIR/hold, which no process opens for
# writing. RUN_READY names a file that never appears, and RUN_START_LIMIT is 1200 s, twice the perl
# parent's limit, so only the harness exit ends the timer before that limit fires. If EXIT_RO is
# set, the fixture makes the harness's temp root read-only before the run, so cleanup cannot store a
# job listing there; the chmod does not reach $ROOT/sup, so the supervisor still starts. If
# EXIT_STOPPED is set, the fixture first starts a job, stops it through its job spec, waits until ps
# shows it stopped, and writes its PID to EXIT_DIR/stopped-pid. At the hook stage, the hook writes
# the PIDs launched so far to EXIT_DIR/hook-pids and sends SIGTERM to its own harness. A hook in the
# supervisor then holds it, with builtins only, in a read of up to 600 s that the supervisor's TERM
# trap ends. If EXIT_HOLD is set, the hook sends no SIGTERM, so the harness waits until the perl
# parent kills it.
exit_fixture() {
  local hook stopped n seen
  new_env
  mkfifo "$EXIT_DIR/hook-hold"
  # shellcheck disable=SC2016 # shell text for the hook
  hook='printf "%s %s %s\n" "$BASHPID" "$c" "${s:-}" >"$EXIT_DIR/hook-pids"; if [[ -z ${EXIT_HOLD:-} ]]; then kill -TERM $$; fi; exec {h}<>"$EXIT_DIR/hook-hold"; read -r -t 600 -u "$h" _'
  # shellcheck disable=SC2016 # shell text for the hook
  if [[ ${EXIT_HOOK_AT:-} == sup-launched ]]; then hook='printf "%s\n" "$!" >"$EXIT_DIR/hook-pids"; kill -TERM $$; :'; fi
  if [[ -n ${EXIT_RO:-} ]]; then chmod a-w "$ROOT"; fi
  if [[ -n ${EXIT_STOPPED:-} ]]; then
    "$REAL_PERL" -e 'select(undef, undef, undef, 1200)' &
    stopped=$!
    # Stopped from outside: on Darwin, a process that sent itself SIGSTOP dies on a later TERM
    # without CONT, and one stopped from outside does not (probe on macOS, bash 5.3.20; on Linux,
    # bash 5.2.21, both stay stopped).
    # The test fails unless a poll saw the job stopped, so a TERM to a running job cannot pass it.
    seen='not stopped'
    if stop_job "$stopped"; then seen=stopped; fi
    printf '%s\n' "$seen" >"$EXIT_DIR/stopped-seen"
    printf '%s\n' "$stopped" >"$EXIT_DIR/stopped-pid"
    # The hook holds the PID itself, because cleanup runs after this function's locals are gone.
    # After cleanup's kills, it polls ps for up to 10 s until the job is a zombie or gone. The
    # check runs before cleanup's wait, not after the harness exits: the harness's process group
    # is then orphaned, and the kernel sends a stopped member HUP and CONT. On macOS (bash 5.3.20)
    # inside this harness, TERM alone ended the stopped job; the cause is not found, and six
    # reductions outside the harness kept it stopped. So this case shows a missing CONT only on
    # Linux; run_parallel's stopped-job case shows it on both.
    # shellcheck disable=SC2016 # shell text for cleanup
    CLEANUP_HOOK="p=$stopped"'
      n=0
      st=$(ps -o stat= -p "$p")
      while [[ -n $st && $st != Z* ]] && ((n < 100)); do sleep 0.1; n=$((n + 1)); st=$(ps -o stat= -p "$p"); done
      if [[ -z $st || $st == Z* ]]; then w=gone; elif [[ $st == T* ]]; then w=stopped; else w=running; fi
      printf "%s %s\n" "$w" "${st:-none}" >"$EXIT_DIR/cleanup-state"'
  fi
  # shellcheck disable=SC2016 # shell text for move_direct
  RUN_LIMIT=3600 RUN_READY="$EXIT_DIR/never" RUN_START_LIMIT=1200 RUN_PIDS="$EXIT_DIR/pids" \
    RUN_HOOK_AT=${EXIT_HOOK_AT:-} RUN_HOOK=$hook RUN_LABEL="the run the harness exit ends" \
    move_direct 'trap "" TERM; : >"$EXIT_DIR/run.ready"; exec 3<"$EXIT_DIR/hold"; exit 0' publish-metric
}
# A harness that exits while it supervises a run (wait, by SIGTERM or SIGHUP; wait-ro, by SIGTERM
# with a read-only temp root; wait-stopped, by SIGTERM with a stopped job), after it starts the
# supervisor and before it registers it (sup-launched), or while the supervisor starts the run (run-
# started) or the timer (timer-started). SIGINT has no case: it takes the EXIT trap's path as
# SIGTERM and SIGHUP do, and a case costs another second harness.
# A perl parent starts the second harness in a process group of its own, which its children join,
# except the run and its anchor, and resets SIGHUP for it, because a harness started under nohup
# would inherit an ignored SIGHUP. The parent forwards TERM and HUP to the harness and exits with
# the harness's status. If the harness still runs after 600 s, or the parent gets USR1 (the limit
# case), the parent SIGKILLs the run's group and the harness's group before it reaps the harness,
# and exits 124, or 122 after USR1, so a USR1 that the parent ignored cannot pass on the alarm. It
# kills the run's group only if ps shows the anchor in it: the process that pids.anchor names,
# with a command that ends with the FIFO path that the file also names. COLUMNS=80 makes procps
# cut that command unless ps gets -ww. The second harness's TMPDIR is "$T/tmp dir": under $T, so
# the limit's SIGKILL, which skips its EXIT trap, leaves its temp root where the cleanup removes
# it, and with a space, so the anchor's FIFO path has one. In the limit case, the supervisor's
# hook holds it at run-started, before it writes pids, and sends the harness no TERM.
# The parent blocks TERM, HUP, ALRM and USR1 before the fork and unblocks them only after it sets
# its handlers, so a TERM in between waits for the handler instead of ending the parent; the
# child restores the mask before exec. The handlers only set flags. The main loop alone reaps and
# signals: it polls `waitpid(WNOHANG)`, then sends TERM, HUP and the limit's group SIGKILL for the
# flags set, then sleeps 0.05 s. Only that loop reaps, so between its poll and its kill the harness
# is at worst a zombie, and its PID and group ID cannot be reused. A blocking waitpid does not
# serve: perl resumes it after a handler runs (perl 5.34.1 macOS, 5.38.2 Linux), so the flags
# would wait for the harness to exit. The test signals only the perl parent, through its job spec.
t_harness_exit_kills_run() {
  local name at h p pids sig want n
  # HARNESS_EXIT_CASES: test only; a mutant run picks the cases its mutant affects.
  for at in ${HARNESS_EXIT_CASES:-wait wait-hup wait-ro wait-stopped sup-launched run-started timer-started limit}; do
    name="harness_exit_kills_run: $at"
    sig=TERM want=143
    if [[ $at == wait-hup ]]; then sig=HUP want=129; fi
    if [[ $at == limit ]]; then sig=USR1 want=122; fi
    new_env
    mkfifo "$T/hold"
    mkdir "$T/tmp dir"
    # shellcheck disable=SC2016 # Perl code
    COLUMNS=80 "$REAL_PERL" -MPOSIX=:signal_h,:sys_wait_h -e '
      my $lim = shift;
      my $pids = shift;
      my $set = POSIX::SigSet->new(SIGTERM, SIGHUP, SIGALRM, SIGUSR1);
      my $old = POSIX::SigSet->new;
      sigprocmask(SIG_BLOCK, $set, $old) or exit 127;
      my $pid = fork() // exit 127;
      if ($pid == 0) {
        $SIG{HUP} = "DEFAULT";
        setpgrp(0, 0) or exit 127;
        sigprocmask(SIG_SETMASK, $old) or exit 127;
        exec { $ARGV[0] } @ARGV or exit 127;
      }
      my ($term, $hup, $alrm, $usr1, $fired, $st) = (0, 0, 0, 0, 0, 0);
      $SIG{TERM} = sub { $term = 1 };
      $SIG{HUP} = sub { $hup = 1 };
      $SIG{ALRM} = sub { $alrm = 1 };
      $SIG{USR1} = sub { $usr1 = 1 };
      alarm $lim;
      sigprocmask(SIG_SETMASK, $old) or exit 127;
      while (1) {
        my $r = waitpid($pid, WNOHANG);
        if ($r == $pid) { $st = $?; last }
        exit 125 if $r != 0;
        if ($term) { $term = 0; kill "TERM", $pid }
        if ($hup) { $hup = 0; kill "HUP", $pid }
        if (($alrm || $usr1) && !$fired) {
          $fired = $usr1 ? 2 : 1;
          if (open(my $p, "<", "$pids.anchor")) {
            my ($a, $g) = (<$p> // "") =~ /^([1-9][0-9]*) (.+)$/;
            if (defined $g) {
              my $l = `ps -ww -o pgid=,command= -p $a 2>/dev/null` // "";
              kill "KILL", -$1 if $? == 0 && $l =~ /^\s*([1-9][0-9]*)\s.*\s\Q$g\E\s*$/s && $1 != getpgrp();
            }
          }
          kill "KILL", -$pid;
        }
        select(undef, undef, undef, 0.05);
      }
      exit 122 if $fired == 2;
      exit 124 if $fired;
      exit(($st & 127) ? 128 + ($st & 127) : $st >> 8);
    ' 600 "$T/pids" env -i PATH="$HARNESS_PATH" HOME="$HOME" TMPDIR="$T/tmp dir" EXIT_DIR="$T" \
      EXIT_HOOK_AT="$(if [[ $at == limit ]]; then echo run-started; elif [[ $at != wait* ]]; then echo "$at"; fi)" \
      EXIT_HOLD="$(if [[ $at == limit ]]; then echo 1; fi)" EXIT_RO="$(if [[ $at == wait-ro ]]; then echo 1; fi)" \
      EXIT_STOPPED="$(if [[ $at == wait-stopped ]]; then echo 1; fi)" \
      "$BASH" "$HERE/test-db-switchover.sh" exit_fixture >"$T/inner.out" 2>&1 </dev/null &
    h=$!
    if [[ $at == wait* || $at == limit ]]; then
      p=$T/pids
      if [[ $at == limit ]]; then p=$T/hook-pids; fi
      # shellcheck disable=SC2016 # Perl code
      if ! "$REAL_PERL" -e 'my $n = 0; until (-s $ARGV[0] && -e $ARGV[1]) { exit 1 if ++$n > 6000; select(undef, undef, undef, 0.1) }' \
        "$p" "$T/run.ready"; then
        bad "$name: the second harness did not start the run within 600 s"
      fi
      kill_job "$sig" "$h"
    fi
    reap_child "$h"
    if [[ $at == limit ]]; then
      chk "$name: the parent's limit ended the second harness" "$want" "$REAP_RC"
    else
      chk "$name: the second harness ended by SIG$sig, before its parent's limit" "$want" "$REAP_RC"
    fi
    pids=$(cat "$T/pids" "$T/hook-pids" "$T/stopped-pid" 2>/dev/null | tr ' ' '\n' | grep -E '^[0-9]+$' | sort -u | tr '\n' ' ')
    n=$(wc -w <<<"$pids" | tr -d ' ')
    case $at in
    sup-launched) chk_true "$name: the hook recorded the supervisor ($pids)" test -s "$T/hook-pids" ;;
    run-started | limit) chk "$name: the supervisor and the run ($pids)" 2 "$n" ;;
    wait-stopped)
      chk "$name: the stopped job, the supervisor, the run and the timer ($pids)" 4 "$n"
      chk "$name: the fixture saw the job stopped" stopped "$(cat "$T/stopped-seen" 2>/dev/null)"
      chk "$name: cleanup's kills ended the stopped job before its wait ($(cat "$T/cleanup-state" 2>/dev/null))" gone \
        "$(cut -d ' ' -f 1 "$T/cleanup-state" 2>/dev/null)"
      ;;
    *) chk "$name: the supervisor, the run and the timer ($pids)" 3 "$n" ;;
    esac
    for p in $pids; do chk_true "$name: $p is gone" gone_pid "$p"; done
    case $at in
    timer-started | wait*)
      p=$(cat "$T/pids.wait" 2>/dev/null)
      chk_true "$name: the supervisor's wait bound (${p:-none}) is gone" gone_pid "${p:-none}"
      ;;
    esac
    case $at in
    wait* | limit)
      p=''
      { read -r p _ <"$T/pids.anchor"; } 2>/dev/null
      chk_true "$name: the run's anchor (${p:-none}) is gone" wait_for 5 gone_pid "${p:-none}"
      ;;
    esac
    # shellcheck disable=SC2016 # Perl code
    chk_true "$name: no run waits at the FIFO" "$REAL_PERL" -MFcntl -e \
      'sysopen(my $f, $ARGV[0], O_WRONLY | O_NONBLOCK) ? exit 1 : $!{ENXIO} ? exit 0 : exit 1' "$T/hold"
  done
}
# sup_left: prints the number of entries under $ROOT/sup, or find-failed if find cannot list it,
# because an unreadable directory would otherwise count as empty. One x per entry, not one line:
# a newline in a path would count twice.
sup_left() {
  local l
  l=$(find "$ROOT/sup" -mindepth 1 -exec printf x \;) || {
    echo find-failed
    return 0
  }
  echo "${#l}"
}
# Cases:
# - wait-bound: the fake timer stops itself and exits 13 if it ever runs on, so a lost STOP ends
#   the first wait with timer-failed:13. The run hangs, so only the wait bound can end that wait.
#   The bound's sleep exits once ps shows the timer stopped, and timer-state records it, so in a
#   passing case the stop came first. If ps shows no timer, the sleep writes gone and exits, and
#   the case fails.
# - disowned: the hook disowns the run and the timer, so `wait -n` names no job. The fake timer
#   moves its ack file into place 2 s after perl exits, so a supervisor that wrote its line first
#   would leave the file in $ROOT/sup.
# - disowned-timer: as disowned, but the hook disowns the timer alone, so the wait bound ends the
#   wait, and only the failed `kill %2` tells S to poll.
# - unended: as disowned, but the fake timer stops itself, so the poll ends with it alive.
# - ack-zero: with no ack time, the run_group retry still makes its one try.
# - group: S's kill reaches the run's child.
# - anchorless: once the run has killed its anchor, run_group finds the run itself.
# - no-group: run_group finds neither the reaped run nor its killed anchor. The poll makes one
#   check, which finds the reaped timer gone.
# - ps-fails, ps-recovers, term-ps-fails: a ps function stands in for a failed listing. S must not
#   read the failure as "no group", in its own check (ps-fails) or in its TERM trap
#   (term-ps-fails), and it retries a ps that fails for a while (ps-recovers). The run holds a
#   FIFO open, so a write that finds a reader shows that S neither killed it nor waited for it.
#   The run creates `opened` once it holds the FIFO. The timer of ps-fails starts only after that.
#   If the hook of term-ps-fails finds `opened`, it creates `saw` and stops polling. It sends the
#   TERM after the loop in either case, and the case requires `saw`.
#   In anchorless, no-group and the ps cases, a kill function logs each kill that S sends.
# - term-forked: the run-forked hook records $! and sends S TERM, so sup_term runs with c empty
#   and job control on. The trap must still find the run's group and kill it. A kill function
#   logs each kill before it is sent; the timer and both sleeps do not exist yet, so three of the
#   four logged kills fail. The run waits on its FIFO for up to 600 s and creates `returned` if
#   the wait ends, so only a kill passes the case, whatever the machine's speed.
# - anchor-fails, anchor-group, anchor-publish: a perl wrapper makes the anchor exit at once, or
#   starts it in a group of its own, or $RUN_PIDS.anchor is a directory, so the run's command
#   must not run.
# - start-unread: the run's command empties the start record and returns 0, so the line must say
#   start-unverified, not pass.
# - groups: the run reads the process groups from outside S.
t_sup_bounds() {
  local name="sup_bounds" how reports c s p g a pg n st l kills
  # shellcheck disable=SC2329 # called through run_watched
  note_hit() { reports+=("$1"); }
  # shellcheck disable=SC2329 # called through run_watched
  sup_hang() { "$STUB_REAL_SLEEP" 60; }
  # shellcheck disable=SC2329 # called through run_watched
  sup_hold() {
    local x r
    exec {r}<>"$T/release" || return 1
    : >"$T/opened"
    read -r -t 30 -u "$r" x
  }
  # shellcheck disable=SC2329 # called through run_watched
  sup_hold_long() {
    local x r
    exec {r}<>"$T/release" || return 1
    read -r -t 600 -u "$r" x
    : >"$T/returned"
  }
  # sup_release: succeeds only if a process still holds the run's FIFO open. A failed mkfifo
  # would let `<>` create a regular file, which takes a write with no reader.
  # shellcheck disable=SC2329 # called through chk_true
  sup_release() {
    [[ -p $T/release ]] || return 1
    # shellcheck disable=SC2016 # Perl code
    "$STUB_REAL_PERL" -MFcntl -e \
      'sysopen(my $f, $ARGV[0], O_WRONLY | O_NONBLOCK) or exit 1; exit(syswrite($f, "x\n") == 2 ? 0 : 1)' "$T/release"
  }
  # Both cases that call this run the anchor through perl-hold, which leaves a writer of $sf.grp
  # open in the anchor itself, so the anchor never reads EOF and cannot exit by itself. Only a
  # signal ends it: this kill, or a kill of the run's group, which ends this run too. So the PID
  # is still the anchor's at this kill, even if S has closed the FIFO, for example after a TERM.
  # shellcheck disable=SC2329 # called through run_watched
  sup_drop_anchor() {
    local a=''
    read -r a _ <"$T/pids.anchor" || return 1
    builtin kill -KILL "${a:-none}" || return 1
    wait_for 10 gone_pid "${a:-none}" || return 1
    if [[ $1 == hang ]]; then
      : >"$T/dropped"
      "$STUB_REAL_SLEEP" 60
    fi
  }
  # shellcheck disable=SC2329 # called through run_watched
  sup_mark() { : >"$T/ran"; }
  # sf is run_sup's local; the run is a subshell of run_sup, so it sees it.
  # Perl's truncate, not `: >`: if cleanup already removed the record, `>` would create a new one.
  # shellcheck disable=SC2329 # called through run_watched
  sup_unstart() {
    : >"$T/ran"
    # shellcheck disable=SC2016 # Perl code
    "$STUB_REAL_PERL" -e 'truncate($ARGV[0], 0) or exit 1' "$sf.start"
  }
  # shellcheck disable=SC2329 # called through run_watched
  sup_parent() {
    "$STUB_REAL_SLEEP" 30 </dev/null >/dev/null 2>&1 &
    printf '%s\n' "$!" >"$T/gc.tmp" && mv "$T/gc.tmp" "$T/gc"
    wait
  }
  # shellcheck disable=SC2329 # called through run_watched
  sup_groups() {
    local n x y z q
    for ((n = 0; n < 600; n++)); do
      if [[ -s $T/pids && -s $T/pids.anchor ]]; then break; fi
      "$STUB_REAL_SLEEP" 0.1
    done
    read -r x y z <"$T/pids"
    q=$(<"$T/pids.wait")
    read -r n _ <"$T/pids.anchor"
    for n in "$x" "$z" "$q" "$n" "$y"; do
      printf '%s ' "$(ps -o pgid= -p "$n" | tr -d ' ')"
    done >"$T/pg"
  }
  # shellcheck disable=SC2016 # shell text for the fake timer
  printf '#!%s\nkill -STOP $$\nexit 13\n' "$BASH" >"$ROOT/perl-stop"
  chmod +x "$ROOT/perl-stop"
  # shellcheck disable=SC2016 # shell text for the fake timer
  {
    printf '#!%s\n' "$BASH"
    printf 'ack=${!#}\n'
    printf '%q "${@:1:$#-1}" "$ack.late"\n' "$STUB_REAL_PERL"
    printf 'rc=$?\n'
    printf '%q 2\n' "$STUB_REAL_SLEEP"
    printf 'if [[ -e $ack.late ]]; then mv "$ack.late" "$ack"; fi\n'
    printf 'exit "$rc"\n'
  } >"$ROOT/perl-late"
  chmod +x "$ROOT/perl-late"
  # shellcheck disable=SC2016 # shell text for the wrapper
  {
    printf '#!%s\n' "$BASH"
    printf 'if [[ ${4:-} == *.grp ]]; then exit 1; fi\n'
    printf 'exec %q "$@"\n' "$STUB_REAL_PERL"
  } >"$ROOT/perl-noanchor"
  # shellcheck disable=SC2016 # shell text for the wrapper
  {
    printf '#!%s\n' "$BASH"
    printf 'if [[ ${4:-} == *.grp ]]; then exec %q -e %q %q "$@"; fi\n' "$STUB_REAL_PERL" 'setpgrp(0, 0) or exit 3; open(my $m, ">", $ENV{OWNPG_MARK}) or exit 4; print $m getpgrp(), "\n"; close $m or exit 4; exec { $ARGV[0] } @ARGV; unlink $ENV{OWNPG_MARK}; exit 5' "$STUB_REAL_PERL"
    printf 'exec %q "$@"\n' "$STUB_REAL_PERL"
  } >"$ROOT/perl-ownpg"
  # perl-hold: the anchor's perl inherits a read-write descriptor of its own FIFO, so the anchor
  # holds a writer. The open has no O_CREAT: bash's `<>` would create a regular file if cleanup
  # had removed the FIFO, and the anchor would read EOF at once. The wrapper clears close-on-exec
  # on the descriptor itself, because $^F covers only descriptors up to its value.
  # shellcheck disable=SC2016 # shell text for the wrapper
  {
    printf '#!%s\n' "$BASH"
    printf 'if [[ ${4:-} == *.grp ]]; then exec %q -e %q %q "$@"; fi\n' "$STUB_REAL_PERL" 'use Fcntl; sysopen(my $h, $ARGV[4], O_RDWR) or exit 9; -p $h or exit 9; my $fl = fcntl($h, F_GETFD, 0) or exit 9; fcntl($h, F_SETFD, $fl & ~FD_CLOEXEC) or exit 9; exec { $ARGV[0] } @ARGV; exit 9' "$STUB_REAL_PERL"
    printf 'exec %q "$@"\n' "$STUB_REAL_PERL"
  } >"$ROOT/perl-hold"
  chmod +x "$ROOT/perl-noanchor" "$ROOT/perl-ownpg" "$ROOT/perl-hold"
  # Without the held writer, a reader of a FIFO that no other process opened reads EOF at once.
  chk_true "$name: perl-hold: the probe FIFO" mkfifo "$ROOT/hold.grp"
  # shellcheck disable=SC2016 # Perl code
  chk "$name: perl-hold: its perl holds a writer, so its reader sees no EOF for 1 s" 1 "$(
    "$ROOT/perl-hold" -e 'use Fcntl; sysopen(my $f, $ARGV[1], O_RDONLY | O_NONBLOCK) or exit 2; for (1 .. 10) { my $n = sysread($f, my $b, 1); exit 0 if defined $n && $n == 0; select(undef, undef, undef, 0.1) } exit 1' \
      x "$ROOT/hold.grp" </dev/null >/dev/null 2>&1
    echo "$?"
  )"
  rm -f "$ROOT/hold.grp"
  chk "$name: perl-hold: a missing FIFO path fails, and the wrapper creates nothing" "9 absent" "$(
    "$ROOT/perl-hold" -e 'exit 0' x "$ROOT/gone.grp" </dev/null >/dev/null 2>&1
    printf '%s ' "$?"
    if [[ -e $ROOT/gone.grp ]]; then echo present; else echo absent; fi
  )"
  : >"$ROOT/plain.grp"
  chk "$name: perl-hold: a regular file in the FIFO's place fails" "file 9" "$(
    if [[ -f $ROOT/plain.grp ]]; then printf 'file '; fi
    "$ROOT/perl-hold" -e 'exit 0' x "$ROOT/plain.grp" </dev/null >/dev/null 2>&1
    echo "$?"
  )"
  rm -f "$ROOT/plain.grp"
  : >"$ROOT/sup/left"
  chk "$name: sup_left counts one entry" 1 "$(sup_left)"
  chmod u-r "$ROOT/sup"
  chk "$name: sup_left reports a directory that find cannot list" find-failed "$(sup_left 2>/dev/null)"
  chmod u+r "$ROOT/sup"
  rm -f "$ROOT/sup/left"
  for how in wait-bound wait-bound-fails disowned disowned-timer unended ack-zero group anchorless no-group \
    ps-fails ps-recovers term-ps-fails term-forked anchor-fails anchor-group anchor-publish start-unread groups; do
    new_env
    reports=()
    RC=sentinel RUN_HIT=sentinel RUN_WHY=sentinel
    case $how in
    wait-bound)
      # shellcheck disable=SC2016 # shell text for the fake sleep
      {
        printf '#!%s\n' "$BASH"
        printf 'if [[ $1 == 5 ]]; then\n'
        printf '  for ((n = 0; n < 6000; n++)); do\n'
        printf '    if read -r _ _ s 2>/dev/null <%q && [[ -n $s ]]; then\n' "$T/pids"
        printf '      st=$(ps -o stat= -p "$s" | tr -d " ")\n'
        printf '      case $st in\n'
        printf '      T*) echo stopped >%q; exit 0 ;;\n' "$T/timer-state"
        printf '      "") echo gone >%q; exit 0 ;;\n' "$T/timer-state"
        printf '      esac\n'
        printf '    fi\n'
        printf '    %q 0.1\n' "$STUB_REAL_SLEEP"
        printf '  done\n'
        printf '  exit 0\n'
        printf 'fi\n'
        printf 'exec %q "$@"\n' "$STUB_REAL_SLEEP"
      } >"$T/sleep-after-stop"
      chmod +x "$T/sleep-after-stop"
      STUB_REAL_SLEEP="$T/sleep-after-stop" REAL_PERL="$ROOT/perl-stop" RUN_PIDS="$T/pids" RUN_WAIT_LIMIT=5 RUN_ACK_LIMIT=1 \
        RUN_REPORT=note_hit RUN_LABEL="the run with a stopped timer" run_watched sup_hang
      chk "$name: $how: the wait bound, the killed run, a hit, one report" \
        "wait-bound 137 1 1 the run with a stopped timer: the supervisor's wait named its 5 s bound, not the run or its timer; the run ended with status 137" \
        "$RUN_WHY $RC $RUN_HIT ${#reports[@]} ${reports[*]}"
      chk "$name: $how: the timer had stopped when the bound ended" stopped "$(cat "$T/timer-state" 2>/dev/null)"
      read -r _ c s <"$T/pids"
      g=$(cat "$T/pids.wait" 2>/dev/null)
      chk_true "$name: $how: the run is gone" wait_for 5 gone_pid "${c:-none}"
      chk_true "$name: $how: the timer is gone" wait_for 5 gone_pid "${s:-none}"
      chk_true "$name: $how: the wait bound is gone" wait_for 5 gone_pid "${g:-none}"
      ;;
    wait-bound-fails)
      RUN_WAIT_LIMIT=x RUN_LIMIT=600 RUN_REPORT=note_hit RUN_LABEL="the run whose wait bound fails" run_watched sup_hang
      chk "$name: $how: the failed sleep, the killed run, a hit, one report" \
        "wait-bound-failed:1 137 1 1 the run whose wait bound fails: the sleep that bounds the supervisor's wait failed with status 1; the run ended with status 137" \
        "$RUN_WHY $RC $RUN_HIT ${#reports[@]} ${reports[*]}"
      ;;
    disowned)
      REAL_PERL="$ROOT/perl-late" RUN_PIDS="$T/pids" RUN_ACK_LIMIT=10 RUN_WAIT_LIMIT=1 RUN_LIMIT=600 RUN_HOOK_AT=before-wait \
        RUN_HOOK='wait %3; disown -a' RUN_REPORT=note_hit RUN_LABEL="the run whose jobs a hook disowned" run_watched true
      chk "$name: $how: no job named, a hit, one report" "wait-failed:127 127 1 1" "$RUN_WHY $RC $RUN_HIT ${#reports[@]}"
      read -r _ c s <"$T/pids"
      g=$(cat "$T/pids.wait" 2>/dev/null)
      chk_true "$name: $how: the timer has ended when the call returns" gone_pid "${s:-none}"
      chk_true "$name: $how: the wait bound has ended when the call returns" gone_pid "${g:-none}"
      chk_true "$name: $how: the run is gone" wait_for 5 gone_pid "${c:-none}"
      wait_for 10 gone_pid "${s:-none}"
      chk "$name: $how: no file left in \$ROOT/sup" 0 "$(sup_left)"
      ;;
    disowned-timer)
      REAL_PERL="$ROOT/perl-late" RUN_PIDS="$T/pids" RUN_ACK_LIMIT=10 RUN_WAIT_LIMIT=1 RUN_LIMIT=600 RUN_HOOK_AT=before-wait \
        RUN_HOOK='disown %2' RUN_REPORT=note_hit RUN_LABEL="the run whose timer a hook disowned" run_watched sup_hang
      chk "$name: $how: the wait bound, the killed run, a hit, one report" "wait-bound 137 1 1" "$RUN_WHY $RC $RUN_HIT ${#reports[@]}"
      read -r _ c s <"$T/pids"
      chk_true "$name: $how: the timer has ended when the call returns" gone_pid "${s:-none}"
      chk_true "$name: $how: the run is gone" wait_for 5 gone_pid "${c:-none}"
      wait_for 10 gone_pid "${s:-none}"
      chk "$name: $how: no file left in \$ROOT/sup" 0 "$(sup_left)"
      ;;
    unended)
      REAL_PERL="$ROOT/perl-stop" RUN_PIDS="$T/pids" RUN_ACK_LIMIT=1 RUN_WAIT_LIMIT=1 RUN_LIMIT=600 RUN_HOOK_AT=before-wait \
        RUN_HOOK='wait %3; disown -a' RUN_REPORT=note_hit RUN_LABEL="the run with an unended timer" run_watched true
      chk "$name: $how: the unended timer, a hit, one report" \
        "timer-unended 127 1 1 the run with an unended timer: the run's timer had not ended 1 s after the supervisor closed its input; the run ended with status 127" \
        "$RUN_WHY $RC $RUN_HIT ${#reports[@]} ${reports[*]}"
      read -r _ _ s <"$T/pids"
      # The disowned timer stops itself, and once it has, only this kill can end it, so its PID
      # cannot be freed before the kill. A failed ps is not "gone", and the command must still be
      # the fake timer's. If the poll ends with neither, the check below fails.
      st=''
      for ((n = 0; n < 600 && ${#s} > 0; n++)); do
        if gone_pid "$s"; then
          st=gone
          break
        fi
        if l=$(ps -ww -o stat=,command= -p "$s" 2>/dev/null) &&
          [[ ${l#"${l%%[![:space:]]*}"} == T* && $l == *"$ROOT/perl-stop"* ]]; then
          st=stopped
          break
        fi
        "$STUB_REAL_SLEEP" 0.1
      done
      if [[ $st == stopped ]]; then kill -KILL "$s"; fi
      chk_true "$name: $how: the timer is gone after its kill" wait_for 5 gone_pid "${s:-none}"
      ;;
    ack-zero)
      RUN_LIMIT=1 RUN_ACK_LIMIT=0 RUN_REPORT=note_hit RUN_LABEL="the run with no ack time" run_watched sup_hang
      chk "$name: $how: the bound, the killed run, a hit, one report" "bound 137 1 1" "$RUN_WHY $RC $RUN_HIT ${#reports[@]}"
      ;;
    anchorless | no-group | ps-fails | ps-recovers | term-ps-fails)
      rm -f "$T/kills"
      chk_true "$name: $how: the harness makes the run's FIFOs" mkfifo "$T/release" "$T/nap"
      # shellcheck disable=SC2329 # replaces the builtin in the supervisor
      kill() {
        printf '%s\n' "$*" >>"$T/kills"
        builtin kill "$@"
      }
      case $how in
      anchorless)
        STUB_REAL_PERL=$ROOT/perl-hold RUN_PIDS="$T/pids" RUN_READY="$T/dropped" RUN_LIMIT=1 RUN_REPORT=note_hit \
          RUN_LABEL="the run with no anchor" run_watched sup_drop_anchor hang
        ;;
      no-group)
        STUB_REAL_PERL=$ROOT/perl-hold RUN_PIDS="$T/pids" RUN_LIMIT=1 RUN_WAIT_LIMIT=1 RUN_ACK_LIMIT=0 RUN_HOOK_AT=before-wait RUN_HOOK='wait %1 %2 %3' RUN_REPORT=note_hit \
          RUN_LABEL="the run with no group left" run_watched sup_drop_anchor exit
        ;;
      ps-fails)
        # shellcheck disable=SC2329 # replaces ps in the supervisor
        ps() {
          command ps "$@"
          return 1
        }
        RUN_PIDS="$T/pids" RUN_READY="$T/opened" RUN_LIMIT=1 RUN_ACK_LIMIT=1 RUN_REPORT=note_hit RUN_LABEL="the run with no ps" run_watched sup_hold
        ;;
      ps-recovers)
        # shellcheck disable=SC2329 # replaces ps in the supervisor
        ps() {
          local k=0
          if [[ -s $T/ps.n ]]; then read -r k <"$T/ps.n"; fi
          printf '%s\n' "$((k + 1))" >"$T/ps.n"
          if ((k < 2)); then return 1; fi
          command ps "$@"
        }
        RUN_PIDS="$T/pids" RUN_LIMIT=1 RUN_ACK_LIMIT=10 RUN_REPORT=note_hit RUN_LABEL="the run whose ps recovers" run_watched sup_hold
        ;;
      term-ps-fails)
        # shellcheck disable=SC2329 # replaces ps in the supervisor
        ps() { return 1; }
        (
          # shellcheck disable=SC2329 # replaces bad for this run only
          bad() { printf '%s\n' "$*" >>"$T/bad"; }
          # shellcheck disable=SC2016 # the hook expands $BASHPID in the supervisor
          RUN_PIDS="$T/pids" RUN_LIMIT=600 RUN_HOOK_AT=before-wait \
            RUN_HOOK='for ((i = 0; i < 300; i++)); do if [[ -e $T/opened ]]; then : >"$T/saw"; break; fi; read -r -t 0.1 _ <>"$T/nap"; done; builtin kill -TERM "$BASHPID"' \
            RUN_REPORT=note_hit run_watched sup_hold
        )
        ;;
      esac
      unset -f kill ps
      c=''
      read -r _ c _ <"$T/pids"
      kills=$(paste -s -d '|' "$T/kills" 2>/dev/null)
      case $how in
      anchorless)
        chk "$name: $how: the bound, the killed run, a hit, one report" "bound 137 1 1" "$RUN_WHY $RC $RUN_HIT ${#reports[@]}"
        chk "$name: $how: the kills: the run's group, the timer, the wait bound" \
          "-KILL -- -${c:-x}|-KILL %2|-KILL %?RUN_WAIT_LIMIT" "$kills"
        ;;
      no-group)
        chk "$name: $how: no job named, the run's status, a hit, one report" "wait-failed:127 0 1 1" "$RUN_WHY $RC $RUN_HIT ${#reports[@]}"
        chk "$name: $how: the kills: the timer and the wait bound, no group" "-KILL %2|-KILL %?RUN_WAIT_LIMIT" "$kills"
        ;;
      ps-fails)
        chk "$name: $how: no group found, a hit, one report" \
          "group-unknown - 1 1 the run with no ps: the process-group lookup failed on all 11 tries, so the supervisor sent no kill to the run's process group and did not wait for the run" \
          "$RUN_WHY $RC $RUN_HIT ${#reports[@]} ${reports[*]}"
        chk "$name: $how: the kills: the timer and the wait bound, no group" "-KILL %2|-KILL %?RUN_WAIT_LIMIT" "$kills"
        ;;
      ps-recovers)
        chk "$name: $how: the bound, the killed run, a hit, one report" "bound 137 1 1" "$RUN_WHY $RC $RUN_HIT ${#reports[@]}"
        chk "$name: $how: the kills: the run's group, the timer, the wait bound" \
          "-KILL -- -${c:-x}|-KILL %2|-KILL %?RUN_WAIT_LIMIT" "$kills"
        chk "$name: $how: ps ran 3 times: 2 failures, then the listing" 3 "$(cat "$T/ps.n" 2>/dev/null)"
        ;;
      term-ps-fails)
        chk "$name: $how: the supervisor ended by TERM and wrote no line, the only failure" \
          "a run: the run's supervisor ended with status 143 and wrote no status line" "$(cat "$T/bad" 2>/dev/null)"
        chk "$name: $how: the trap's kills: the timer and both sleeps, no group" \
          "-KILL %2|-KILL %?RUN_WAIT_LIMIT|-KILL %?RUN_ACK_LIMIT" "$kills"
        chk_true "$name: $how: the hook saw the run's FIFO open before the TERM" test -e "$T/saw"
        ;;
      esac
      if [[ $how == ps-fails || $how == term-ps-fails ]]; then
        chk_true "$name: $how: the run opened its FIFO" test -e "$T/opened"
        chk_true "$name: $how: the run still held its FIFO when the call returned" sup_release
      fi
      chk_true "$name: $how: the run is gone" wait_for 5 gone_pid "${c:-none}"
      ;;
    term-forked)
      rm -f "$T/kills"
      chk_true "$name: $how: the harness makes the run's FIFO" mkfifo "$T/release"
      # shellcheck disable=SC2329 # replaces the builtin in the supervisor
      kill() {
        printf '%s\n' "$*" >>"$T/kills"
        builtin kill "$@"
      }
      (
        # shellcheck disable=SC2329 # replaces bad for this run only
        bad() { printf '%s\n' "$*" >>"$T/bad"; }
        # shellcheck disable=SC2016 # the hook expands $! and $BASHPID in the supervisor
        RUN_LIMIT=600 RUN_HOOK_AT=run-forked RUN_HOOK='printf "%s\n" "$!" >"$T/forked"; builtin kill -TERM "$BASHPID"' \
          RUN_REPORT=note_hit run_watched sup_hold_long
      )
      unset -f kill
      chk_true "$name: $how: the run never came back from its wait" test ! -e "$T/returned"
      c=''
      read -r c <"$T/forked"
      kills=$(paste -s -d '|' "$T/kills" 2>/dev/null)
      chk "$name: $how: the supervisor ended by TERM and wrote no line, the only failure" \
        "a run: the run's supervisor ended with status 143 and wrote no status line" "$(cat "$T/bad" 2>/dev/null)"
      chk "$name: $how: the trap's kills: the run's group, the timer and both sleeps" \
        "-KILL -- -${c:-x}|-KILL %2|-KILL %?RUN_WAIT_LIMIT|-KILL %?RUN_ACK_LIMIT" "$kills"
      chk_true "$name: $how: the run is gone" wait_for 5 gone_pid "${c:-none}"
      ;;
    anchor-fails | anchor-group | anchor-publish)
      l=$ROOT/perl-noanchor p=''
      if [[ $how == anchor-group ]]; then l=$ROOT/perl-ownpg; fi
      if [[ $how == anchor-publish ]]; then
        l=$STUB_REAL_PERL p=$T/pids
        chk_true "$name: $how: \$RUN_PIDS.anchor is a directory" mkdir "$T/pids.anchor"
      fi
      OWNPG_MARK="$T/ownpg" STUB_REAL_PERL=$l RUN_PIDS=$p RUN_LIMIT=600 RUN_REPORT=note_hit RUN_LABEL="the run with no anchor" run_watched sup_mark
      if [[ $how == anchor-group ]]; then
        chk_true "$name: $how: the wrapper moved the anchor's perl to a group of its own" test -s "$T/ownpg"
      fi
      chk "$name: $how: no pass, a hit, one report" \
        "anchor-failed 125 1 1 the run with no anchor: the run's anchor did not start in the run's own process group, or the run could not record its PID, so the run's command did not run; the run ended with status 125" \
        "$RUN_WHY $RC $RUN_HIT ${#reports[@]} ${reports[*]}"
      chk_true "$name: $how: the run's command did not run" test ! -e "$T/ran"
      chk "$name: $how: no file left in \$ROOT/sup" 0 "$(sup_left)"
      ;;
    start-unread)
      RUN_LIMIT=600 RUN_REPORT=note_hit RUN_LABEL="the run with an empty start record" run_watched sup_unstart
      chk "$name: $how: no pass, a hit, one report" \
        "start-unverified 0 1 1 the run with an empty start record: the run's start record does not say started, so the supervisor cannot tell whether the run's command ran; the run ended with status 0" \
        "$RUN_WHY $RC $RUN_HIT ${#reports[@]} ${reports[*]}"
      chk_true "$name: $how: the run's command ran" test -e "$T/ran"
      chk "$name: $how: no file left in \$ROOT/sup" 0 "$(sup_left)"
      ;;
    group)
      RUN_READY="$T/gc" RUN_LIMIT=1 RUN_REPORT=note_hit RUN_LABEL="the run with a child" run_watched sup_parent
      chk "$name: $how: the bound, the killed run, a hit, one report" "bound 137 1 1" "$RUN_WHY $RC $RUN_HIT ${#reports[@]}"
      p=$(cat "$T/gc" 2>/dev/null)
      chk_true "$name: $how: the run's child (${p:-none}) is gone" wait_for 5 gone_pid "${p:-none}"
      ;;
    groups)
      RUN_PIDS="$T/pids" RUN_LIMIT=600 RUN_REPORT=note_hit run_watched sup_groups
      chk "$name: $how: a pass, no hit, no report" "pass 0 0 0" "$RUN_WHY $RC $RUN_HIT ${#reports[@]}"
      read -r _ c _ <"$T/pids"
      read -ra pg <"$T/pg"
      chk "$name: $how: the timer and the wait bound are in the supervisor's group" "${pg[0]:-x} ${pg[0]:-x}" "${pg[1]:-} ${pg[2]:-}"
      chk "$name: $how: the anchor and the run are in the run's group, which the run leads" "${c:-x} ${c:-x}" "${pg[3]:-} ${pg[4]:-}"
      chk_true "$name: $how: the run's group is not the supervisor's" test "${pg[0]:-x}" != "${pg[4]:-x}"
      g=$(cat "$T/pids.wait" 2>/dev/null)
      a=''
      { read -r a _ <"$T/pids.anchor"; } 2>/dev/null
      chk_true "$name: $how: the wait bound (${g:-none}) is gone when the call returns" gone_pid "${g:-none}"
      chk_true "$name: $how: the anchor (${a:-none}) is gone after the pass" wait_for 5 gone_pid "${a:-none}"
      ;;
    esac
  done
}
# run_group, with this shell as the supervisor and with the sleep job as another supervisor. Each
# perl process creates its ready file after exec, so ps shows its command once the file exists.
# The sleep and each perl parent wait 600 s, and the third parent's child lives as long as its
# parent, so a slow harness still finds them.
t_run_group() {
  local name="run_group" me=$BASHPID hpg p q r o k=''
  new_env
  hpg=$(ps -o pgid= -p "$me" | tr -d ' ')
  set -m
  "$STUB_REAL_SLEEP" 600 </dev/null >/dev/null 2>&1 &
  p=$!
  # shellcheck disable=SC2016 # Perl code
  "$STUB_REAL_PERL" -e 'open(my $f, ">", $ARGV[0]) and close $f; sleep 600' "$T/q.ready" "$T/own.grp" </dev/null >/dev/null 2>&1 &
  q=$!
  set +m
  # shellcheck disable=SC2016 # Perl code
  "$STUB_REAL_PERL" -e 'open(my $f, ">", $ARGV[0]) and close $f; sleep 600' "$T/r.ready" "$T/mine.grp" </dev/null >/dev/null 2>&1 &
  r=$!
  # The check with no RUN needs a supervisor with exactly one child that leads its own group;
  # this shell has two. The child ends itself once its parent is gone, so the harness never
  # signals it, and a harness that exits early leaves no child behind.
  # shellcheck disable=SC2016 # Perl code
  "$STUB_REAL_PERL" -e 'my $pp = $$; my $k = fork() // exit 1; if (!$k) { setpgrp(0, 0) or exit 1; open(my $f, ">", "$ARGV[0].tmp") or exit 1; print $f "$$\n"; close $f; rename("$ARGV[0].tmp", $ARGV[0]); select(undef, undef, undef, 0.1) while getppid() == $pp; exit 0 } sleep 600' \
    "$T/o.ready" </dev/null >/dev/null 2>&1 &
  o=$!
  chk_true "$name: the perl processes are ready" wait_for 60 test -e "$T/q.ready" -a -e "$T/r.ready" -a -e "$T/o.ready"
  read -r k <"$T/o.ready"
  chk "$name: a child that leads its own group" "$p" "$(run_group "$me" "$p" "$T/none.grp")"
  chk "$name: a group that another run leads" "" "$(run_group "$me" 1 "$T/none.grp")"
  chk "$name: no RUN, and two children that lead their own groups" "" "$(run_group "$me" "" "$T/none.grp")"
  chk "$name: no RUN, and one child that leads its own group" "${k:-x}" "$(run_group "$o" "" "$T/none.grp")"
  chk "$name: a supervisor that ps does not list fails the call" 2 "$(
    run_group 2000000000 "$p" "$T/none.grp" >/dev/null
    echo "$?"
  )"
  chk "$name: a process that is not the supervisor's child, found by its FIFO path" "$q" "$(run_group "$p" "$q" "$T/own.grp")"
  chk "$name: the same, with COLUMNS=80" "$q" "$(COLUMNS=80 run_group "$p" "$q" "$T/own.grp")"
  chk "$name: the same process, with another FIFO path" "" "$(run_group "$p" "$q" "$T/other.grp")"
  chk "$name: the same process, with no RUN" "" "$(run_group "$p" "" "$T/own.grp")"
  chk "$name: a process in the supervisor's own group" "" "$(run_group "$me" "${hpg:-x}" "$T/mine.grp")"
  # shellcheck disable=SC2329 # replaces ps in the subshell
  chk "$name: a ps that fails after its listing fails the call" 1 "$(
    ps() {
      command ps "$@"
      return 1
    }
    run_group "$me" "$p" "$T/none.grp" >/dev/null
    echo "$?"
  )"
  # bash prints a notice for each job a signal ended when it reaps the job; the redirect keeps
  # the notices for these kills out of the log.
  {
    kill_job KILL "$p"
    kill_job KILL "$q"
    kill_job KILL "$r"
    kill_job KILL "$o"
    reap_child "$p"
    reap_child "$q"
    reap_child "$r"
    reap_child "$o"
  } 2>/dev/null
  # gone_pid only probes: a reused PID can fail this check, but no signal reaches it.
  chk_true "$name: the third supervisor's child ended after its parent" wait_for 5 gone_pid "${k:-none}"
}
# Cases: a child that ends first gets no signal, and the bound's sleep is reaped. A child that
# hangs gets SIGKILL when the bound ends. A child that a signal ended during a foreground command
# is collected at once, without the bound: bash 5.2.21 and 5.3.20 drop such a child from their
# job table; if a version keeps it, `wait -n` names it, so the test accepts either. A kill
# function that logs its arguments shows that every signal went to a job spec.
t_wait_or_kill() {
  local name="wait_or_kill"
  new_env
  (
    # shellcheck disable=SC2329 # replaces the builtin for kill_job
    kill() {
      printf '%s\n' "$*" >>"$T/kills"
      builtin kill "$@"
    }
    local p r
    (
      "$STUB_REAL_SLEEP" 1
      exit 3
    ) &
    wait_or_kill "$!" 30
    r="$WOK_RC $WOK_FIRED $WOK_NAMED"
    if gone_pid "$WOK_BOUND"; then r+=" gone"; fi
    printf '%s\n' "$r" >"$T/wok"
    "$STUB_REAL_SLEEP" 30 </dev/null >/dev/null 2>&1 &
    wait_or_kill "$!" 1
    r="$WOK_RC $WOK_FIRED $WOK_NAMED"
    if gone_pid "$WOK_BOUND"; then r+=" gone"; fi
    printf '%s\n' "$r" >>"$T/wok"
    "$STUB_REAL_SLEEP" 30 </dev/null >/dev/null 2>&1 &
    p=$!
    kill_job KILL "$p"
    # The redirect keeps bash's notice of the killed job out of the log. It covers both commands:
    # bash 5.3.20 prints the notice at the wait, and bash 5.2.21 after the sleep.
    {
      "$STUB_REAL_SLEEP" 0.5
      wait_or_kill "$p" 30
    } 2>/dev/null
    printf '%s %s %s\n' "$WOK_RC" "$WOK_FIRED" "$WOK_NAMED" >>"$T/wok"
  )
  local -a r=()
  mapfile -t r <"$T/wok"
  chk "$name: a child that ends first: its status, no kill, the bound reaped" "3 0 child gone" "${r[0]:-}"
  chk "$name: a child that hangs: SIGKILL after the bound" "137 1 bound gone" "${r[1]:-}"
  chk_true "$name: a child that a signal ended: status 137, no kill, not the bound (${r[2]:-})" \
    test "${r[2]:-}" = "137 0 unlisted" -o "${r[2]:-}" = "137 0 child"
  # Kills: the first case's bound, the second case's child (`wait -n` has already reaped its
  # bound), the third case's child, and the third case's bound only if `jobs -l` still listed
  # that child.
  local want=3
  if [[ ${r[2]:-} == *child ]]; then want=4; fi
  chk "$name: the kills that were logged" "$want" "$(wc -l <"$T/kills" | tr -d ' ')"
  chk "$name: every kill is -s SIG %N" "" "$(grep -vE '^-s [A-Z]+ %[0-9]+$' "$T/kills" 2>/dev/null)"
}
# list_case MODE: one marker A, a find wrapper in MODE, and publish-metric must publish the
# unlistable value. Uses $name.
list_case() {
  local wpid cmd
  new_env
  touch "$MARK/A"
  set_mtime 1764400000 "$MARK/A"
  write_metric 1 1764400000
  list_wrappers "$1"
  PATH="$T/xbin:$PATH" run_sw publish-metric
  # The writer marks its open. If it has not opened, the script never opened the list, and the
  # writer still waits.
  if [[ -f $T/fifo-writer.pid && ! -e $T/fifo-opened ]]; then
    wpid=$(<"$T/fifo-writer.pid")
    cmd=$(ps -o command= -p "$wpid" 2>/dev/null)
    if [[ $cmd == *"$T/"* ]]; then kill "$wpid"; fi
    bad "$name: the FIFO's writer never got a reader"
  fi
  chk_true "$name: the wrapper broke the list" test -e "$T/list-broken"
  chk "$name: exit, active, since" "0 1 0" "$RC $(metric active) $(metric since_seconds)"
}
# A marker name with a two-byte character, under a UTF-8 locale and with LC_ALL unset: the
# listing's byte count still equals the list's size, so publish-metric publishes the older mtime,
# not the unlistable value (1 0).
t_marker_name_utf8() {
  local name="marker_name_utf8" loc locs LANG LC_ALL LC_CTYPE nonascii=$'run-\xc3\xa9'
  unset LC_ALL LC_CTYPE
  locs=$(locale -a 2>/dev/null)
  # Any installed UTF-8 locale; a C one first, because it is the same everywhere it exists.
  loc=$(grep -m 1 -iE '^c\.utf-?8$' <<<"$locs")
  if [[ -z $loc ]]; then loc=$(grep -m 1 -iE '\.utf-?8$' <<<"$locs"); fi
  if [[ -z $loc ]]; then
    bad "$name: locale -a lists no UTF-8 locale"
    return 0
  fi
  export LANG=$loc
  # shellcheck disable=SC2016 # shell text for bash -c
  chk "$name: $loc counts the name in characters" 5 "$("$BASH" -c 'n=$1; echo "${#n}"' _ "$nonascii")"
  new_env
  touch "$MARK/A" "$MARK/$nonascii"
  set_mtime 1764400000 "$MARK/A"
  set_mtime 1764300000 "$MARK/$nonascii"
  write_metric 0 0
  run_sw publish-metric
  chk "$name: exit, active, since" "0 1 1764300000" "$RC $(metric active) $(metric since_seconds)"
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
  # Each holder keeps the lock until its call has returned; 600 s is only a watchdog.
  hold_lock "$METRIC.lock" 600
  run_sw mysql-move worker-node
  chk "metric_lock_held_at_start: marker case, the lock held until the call returned" held "$(lock_probe "$METRIC.lock")"
  stop_holder
  expect_result "metric_lock_held_at_start: same-run marker" 20 stop marker-present
  chk_true "metric_lock_held_at_start: marker case logs the failed publication" grep -q 'metric publication failed' "$T/err"
  rm "$MARK/run-A"
  : >"$T/err"
  export DBSW_DEADLINE_AT=$(($(now) - 1))
  hold_lock "$METRIC.lock" 600
  run_sw mysql-move worker-node
  chk "metric_lock_held_at_start: deadline case, the lock held until the call returned" held "$(lock_probe "$METRIC.lock")"
  stop_holder
  expect_result "metric_lock_held_at_start: expired deadline" 10 skip deadline
  chk_true "metric_lock_held_at_start: deadline case logs the failed publication" grep -q 'metric publication failed' "$T/log/runs/run-A.log"
  # Neither: check 3, step 5.6 and the rollback each wait 10 s for the lock. The holder keeps it
  # until the call has returned; 600 s is only a watchdog.
  new_env
  export DBSW_LOCK_HELD=1
  hold_lock "$METRIC.lock" 600
  run_sw mysql-move "$W"
  : >"$T/release-lock"
  expect_result "metric_lock_held_at_start: neither" 10 skip metric-unpublished
  chk "metric_lock_held_at_start: neither, step 5.6, 0 takeover calls" "move-metric 0" "$(field step) $(takeover_calls)"
  chk_true "metric_lock_held_at_start: neither logs the failed check-3 publication" \
    grep -q 'metric publication failed' "$T/log/runs/run-A.log"
  chk_true "metric_lock_held_at_start: neither, the marker is removed" test ! -e "$MARK/run-A"
  reap_holder
}

t_publish_serialized() {
  new_env
  write_metric 0 0
  export STUB_MLOCK_NOEXPIRE=1
  # The holder takes the lock before the publisher starts. Once the publisher's flock has failed
  # once, it writes active 0 and releases the lock. The marker exists for the whole call.
  hold_lock "$METRIC.lock" 0 "$(after_metric_blocked "printf 'node_maintenance_db_switchover_stop_active 0\nnode_maintenance_db_switchover_stop_since_seconds 0\n' >'$METRIC'")"
  touch "$MARK/A"
  set_mtime 1764400000 "$MARK/A"
  run_sw publish-metric
  reap_holder
  chk "publish_serialized: exit 0" 0 "$RC"
  chk_true "publish_serialized: the holder saw the second publisher wait" test ! -e "$T/sync-failed"
  chk "publish_serialized: the later observation wins" "1 1764400000" "$(metric active) $(metric since_seconds)"
}

# after_metric_flock SH: shell text for hold_lock. It waits up to 60 s for the metric lock call
# in the stub log, then runs SH. If the call never comes, it writes $T/sync-failed instead.
after_metric_flock() {
  printf '%s' "i=0; while ! grep -q '^flock -w 10 ' '$STUB_LOG'; do i=\$((i + 1)); if [ \$i -ge 600 ]; then touch '$T/sync-failed'; exit 0; fi; sleep 0.1; done; $1"
}

# after_metric_blocked SH: shell text for hold_lock. It waits up to 60 s for the stub to log that
# the metric lock call failed once (the publisher waits), then runs SH. If that never happens, it
# writes $T/sync-failed instead.
after_metric_blocked() {
  printf '%s' "i=0; while ! grep -qxF 'flock-blocked @$METRIC.lock' '$STUB_LOG'; do i=\$((i + 1)); if [ \$i -ge 600 ]; then touch '$T/sync-failed'; exit 0; fi; sleep 0.1; done; $1"
}

# If the marker appears after the waiting publisher reached flock, only the listing under the
# metric lock can see it.
t_marker_appears_during_publication() {
  new_env
  export STUB_MLOCK_NOEXPIRE=1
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
  export STUB_MLOCK_NOEXPIRE=1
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

# A full move publishes at check 3, at step 5.6 and after the cleanup; a standalone call also
# publishes at check 3 under the lock.
t_standalone_publication_count() {
  new_env
  export DBSW_LOCK_HELD=1
  run_sw mysql-move "$W"
  expect_moved "standalone_publication_count: DBSW_LOCK_HELD"
  chk "standalone_publication_count: DBSW_LOCK_HELD, check 3 once, step 5.6, cleanup" 3 "$(metric_lock_calls)"
  new_env
  run_sw mysql-move "$W"
  expect_moved "standalone_publication_count: standalone"
  chk "standalone_publication_count: standalone, check 3 before and under the lock, step 5.6, cleanup" 4 "$(metric_lock_calls)"
  new_env
  trace_on
  metric_fails_once_marked
  run_sw mysql-move "$W"
  chmod 0700 "$T/metric"
  expect_result "standalone_publication_count: the rollback case" 10 skip metric-unpublished
  chk "standalone_publication_count: 4 attempts: check 3 before and under the lock, step 5.6, rollback" \
    "P[,absent,absent] L[,absent,0] P[,absent,0] P[run-A,0,0] P[,0,0]" "$(trace_events)"
}

# ---------------------------------------------------------------- move steps 5.4-5.14

t_move_ok() {
  local ord
  move_env
  trace_on
  run_sw mysql-move "$W"
  expect_moved "move_ok"
  ord="P[,absent,absent] P[run-A,0,0] T[run-A,0,1] D[run-A,0,1] D[run-A,0,1] P[,1,1]"
  chk "move_ok: check 3, results opened, marker, metric 1, takeover, 2 deletes, result line, marker removed, metric 0" "$ord" "$(trace_events)"
  chk "move_ok: the takeover through the snapshot's orc pod, -i the old writer" \
    "$(qline -n databases exec main-mysql-orc-1 -c orchestrator -- bash -c "$H_ORC_WRAP" orc -c graceful-master-takeover-auto -i main-mysql-mysql-0.main-mysql-mysql.databases:3306)" \
    "$(grep 'graceful-master-takeover-auto' "$T/k/kubectl.argv")"
  chk "move_ok: each delete bound to the UID read before it, in name order" \
    "main-mysql-haproxy-0 4862b755-0a2f-4438-a0cc-d6f1adabf763 4862b755-0a2f-4438-a0cc-d6f1adabf763 ok|main-mysql-haproxy-1 77c4b33b-9f2e-452d-81fc-6e1e3270a278 77c4b33b-9f2e-452d-81fc-6e1e3270a278 ok|" \
    "$(tr '\n' '|' <"$T/k/deletes.log" 2>/dev/null)"
  chk "move_ok: each delete names its pod and a DeleteOptions file" 2 "$(count '^delete --raw /api/v1/namespaces/databases/pods/main-mysql-haproxy-[01] -f /[^ ]+ $' "$T/k/kubectl.argv")"
  chk_true "move_ok: the endpoint bound is logged" grep -q 'note="endpoint bound_at=[0-9]*"' "$T/log/runs/run-A.log"
  chk_true "move_ok: the HAProxy bound is logged" grep -q 'note="haproxy bound_at=[0-9]*"' "$T/log/runs/run-A.log"
  chk_true "move_ok: the state after the move is logged" grep -q 'step=move-after note="state: mysql primary endpoints=main-mysql-mysql-1=10.42.1.172/ready=true"' "$T/log/runs/run-A.log"
  chk "move_ok: no pause in a healthy move" 0 "$(count 'decision=wait' "$T/log/runs/run-A.log")"
  chk "move_ok: every log line is a step or note line" 0 "$(grep -cvE "$STEP_RE" "$T/log/runs/run-A.log")"
}

# A move from main-mysql-mysql-1 back to main-mysql-mysql-0: the takeover names the writer of the
# snapshot, not the instance which-cluster-master asks through.
t_move_back() {
  move_env
  use_refreshed ""
  stage_move back
  run_sw mysql-move worker-node
  expect_moved "move_back" main-mysql-mysql-1 main-mysql-mysql-0
  chk "move_back: -i names main-mysql-mysql-1" 1 "$(count ' -c graceful-master-takeover-auto -i main-mysql-mysql-1\.main-mysql-mysql\.databases:3306 $' "$T/k/kubectl.argv")"
  chk "move_back: each delete bound to the UID read before it" \
    "main-mysql-haproxy-0 4e233412-cca3-468b-a78f-d3d0c90ec0b3 4e233412-cca3-468b-a78f-d3d0c90ec0b3 ok|main-mysql-haproxy-1 c668abf3-b4c5-47cc-a2f3-1472a7fa6480 c668abf3-b4c5-47cc-a2f3-1472a7fa6480 ok|" \
    "$(tr '\n' '|' <"$T/k/deletes.log" 2>/dev/null)"
}

# gtid_fx N SET STAGE...: the caller names the stages, so a set can grow between two polls.
gtid_fx() {
  local f
  for f in "${@:3}"; do
    f="$T/k/$f/sql$1.out"
    awk -F '\t' -v OFS='\t' -v g="$2" '{ $6 = g; print }' "$f" >"$T/k/gtid.tmp" && mv "$T/k/gtid.tmp" "$f"
  done
}
GTID_A=aab958e1-dacd-11f0-8e57-269c53001087:1-47040120:mysqlsh:1-4
GTID_OLDER=aab958e1-dacd-11f0-8e57-269c53001087:1-47040119:mysqlsh:1-4
GTID_B=aab958e1-dacd-11f0-8e57-269c53001087:1-47040120,9347c6d8-dacd-11f0-8104-c213a6123a07:1-9
# argv_line TEXT: the line numbers in kubectl.argv of the calls that hold TEXT.
argv_line() { grep -nF -- "$1" "$T/k/kubectl.argv" | cut -d: -f1 | tr '\n' ' ' | sed 's/ $//'; }

# The move downtimes the old primary directly before the takeover, and compares the old primary's
# GTID set in the new one after every other state read. The two servers hold different sets, so a
# swapped set or pod fails. The old primary gains a transaction after the last HAProxy delete, so
# the test catches code that reuses an earlier set.
t_move_downtime_and_compare() {
  local dir name old new w o at last
  for dir in forward back; do
    name="move_downtime_and_compare: $dir"
    move_env
    old=0 new=1 w=$W o=1
    if [[ $dir == back ]]; then
      use_refreshed ""
      stage_move back
      old=1 new=0 w=worker-node o=0
    fi
    gtid_fx $old "$GTID_OLDER" taken del1
    gtid_fx $old "$GTID_A" del2
    gtid_fx $new "$GTID_B" taken del1 del2
    run_sw mysql-move "$w"
    expect_moved "$name" main-mysql-mysql-$old main-mysql-mysql-$new
    chk "$name: the downtime of the old primary, through the takeover's orc pod" \
      "$(qline -n databases exec main-mysql-orc-$o -c orchestrator -- bash -c "$H_ORC_WRAP" orc -c begin-downtime \
        -i main-mysql-mysql-$old.main-mysql-mysql.databases:3306 -o db-switchover -r graceful-switchover -u 240s)" \
      "$(grep -F ' -c begin-downtime ' "$T/k/kubectl.argv")"
    at=$(argv_line ' -c begin-downtime ')
    chk "$name: the takeover is the next call" "$((at + 1))" "$(argv_line ' -c graceful-master-takeover-auto ')"
    chk "$name: the new primary compares the old primary's set" \
      "$(qline -n databases exec main-mysql-mysql-$new -c mysql -- bash -c "$H_IN_POD" in-pod \
        /etc/mysql/mysql-users-secret/root -uroot -N -B -e "$H_LOST_SQL_A$GTID_A$H_LOST_SQL_B")" \
      "$(grep -F GTID_SUBTRACT "$T/k/kubectl.argv")"
    last=$(argv_line 'SELECT\ @@read_only')
    chk_true "$name: the comparison comes after the last state read" test "$(argv_line GTID_SUBTRACT)" -gt "${last##* }"
    chk_true "$name: the log says that postcondition 7 holds" \
      grep -q "step=final-check note=\"postcondition 7 holds: main-mysql-mysql-$new has every transaction of main-mysql-mysql-$old\"" "$T/log/runs/run-A.log"
  done
  move_env
  export DBSW_TAKEOVER_WAIT=100
  run_sw mysql-move "$W"
  expect_moved "move_downtime_and_compare: a longer takeover bound"
  chk "move_downtime_and_compare: the downtime outlasts a longer takeover bound" 1 "$(count ' -u 280s $' "$T/k/kubectl.argv")"
}

# If orchestrator does not confirm the downtime, the takeover does not start, and the one request
# is not repeated.
t_downtime_fails() {
  local name body bound at
  while IFS='|' read -r name body; do
    move_env
    trace_on
    printf '%b' "$body" >"$T/k/orc-downtime.out"
    run_sw mysql-move "$W"
    expect_post_stop "downtime_fails: $name" takeover main-mysql-mysql-0 "" 0 0
    chk "downtime_fails: $name, one request" 1 "$(downtime_calls)"
    chk_true "downtime_fails: $name, the reason" grep -q 'the downtime reply does not name main-mysql-mysql-0' "$T/out"
  done <<'CASES'
an empty reply|
the replica|main-mysql-mysql-1.main-mysql-mysql.databases:3306\n
trailing text|main-mysql-mysql-0.main-mysql-mysql.databases:3306 done\n
a second line|main-mysql-mysql-0.main-mysql-mysql.databases:3306\ndone\n
port 3307|main-mysql-mysql-0.main-mysql-mysql.databases:3307\n
a NUL byte|main-mysql-mysql-0.main-mysql-mysql.databases:3306\0done\n
a NUL byte for the newline|main-mysql-mysql-0.main-mysql-mysql.databases:3306\0
no newline|main-mysql-mysql-0.main-mysql-mysql.databases:3306
a carriage return|main-mysql-mysql-0.main-mysql-mysql.databases:3306\r\n
a blank second line|main-mysql-mysql-0.main-mysql-mysql.databases:3306\n\n
CASES
  move_env
  trace_on
  printf 'auth orchestrator:%s\n' "$ORC_PW" >"$T/k/orc-downtime.err"
  printf '1\n' >"$T/k/orc-downtime.rc"
  run_sw mysql-move "$W"
  expect_post_stop "downtime_fails: exit 1 after its reply" takeover main-mysql-mysql-0 "" 0 0
  chk "downtime_fails: exit 1, one request" 1 "$(downtime_calls)"
  chk_true "downtime_fails: exit 1, the reason names the status" \
    grep -q 'cannot downtime main-mysql-mysql-0 in orchestrator: status 1; the takeover did not start"$' "$T/out"
  chk "downtime_fails: exit 1, no password in the output or the log" 0 \
    "$(cat "$T/out" "$T/err" "$T/log/runs/run-A.log" | grep -cF -- "$ORC_PW")"
  # The takeover's own bound cuts a stalled request.
  move_env
  trace_on
  export DBSW_TAKEOVER_WAIT=1
  touch "$T/k/orc-downtime.stall"
  # shellcheck disable=SC2016 # shell text for move_direct
  move_direct "$CUT_RUN"'
    run_bounded() {
      if [[ " $* " == *" begin-downtime "* ]]; then
        printf "%s\n" "$1" >"$T/cut-in"
        cut_run "$@"
      else
        real_run_bounded "$@"
      fi
    }'
  expect_post_stop "downtime_fails: a stalled request" takeover main-mysql-mysql-0 "" 0 0
  bound=$(step_bound takeover)
  chk "downtime_fails: a stalled request got the takeover bound" "${bound:-none}" "$(cat "$T/cut-in" 2>/dev/null)"
  chk_true "downtime_fails: the request stalled" test -e "$T/k/stall.ready"
  chk_true "downtime_fails: the watcher ended the request" test -e "$T/cut-fired"
  chk_true "downtime_fails: a stalled request, the reason names status 124" grep -q ' in orchestrator: status 124; ' "$T/out"
  release_stalls
  # With the default bound, the request gets 15 s of it.
  move_env
  # shellcheck disable=SC2016 # shell text for move_direct
  move_direct 'eval "real_$(declare -f run_bounded)"
    run_bounded() {
      if [[ " $* " == *" begin-downtime "* ]]; then printf "%s %s\n" "$1" "$(epoch)" >"$T/dt-bound"; fi
      real_run_bounded "$@"
    }'
  expect_moved "downtime_fails: the default bound"
  { read -r bound at <"$T/dt-bound"; } 2>/dev/null || true
  chk_true "downtime_fails: the request's bound is at most 15 s ahead (${bound:-none}, at ${at:-none})" \
    test "$((${bound:-0} - ${at:-0}))" -le 15
  chk_true "downtime_fails: and at least 10 s" test "$((${bound:-0} - ${at:-0}))" -ge 10
  # The time runs out at the request, or between the request and the takeover.
  for name in begin-downtime graceful-master-takeover-auto; do
    move_env
    trace_on
    # shellcheck disable=SC2016 # shell text for move_direct
    move_direct 'eval "real_$(declare -f run_bounded)"
      run_bounded() {
        if [[ " $* " == *" '"$name"' "* ]]; then real_run_bounded 1 "${@:2}"; else real_run_bounded "$@"; fi
      }'
    expect_result "downtime_fails: no time left at $name" 20 stop postcondition
    chk "downtime_fails: no time left at $name, no takeover" 0 "$(takeover_calls)"
    chk_true "downtime_fails: no time left at $name, the reason" grep -q 'no time left to start the takeover"$' "$T/out"
  done
}

# Someone else's downtime on the primary would be overwritten, so the move does not start.
t_writer_downtimed() {
  local name prog fq0=main-mysql-mysql-0.main-mysql-mysql.databases
  move_env
  orc_inst "" "$fq0" '.IsDowntimed = true | .DowntimeReason = "maintenance"'
  run_sw mysql-move "$W"
  expect_skip "writer_downtimed" bad-start-state
  chk_true "writer_downtimed: the reason" grep -q 'the writer main-mysql-mysql-0 is downtimed in orchestrator' "$T/out"
  chk "writer_downtimed: no wait" 1 "$(snapshots)"
  move_env
  use_refreshed ""
  stage_move back
  orc_inst "" "$FQ1" '.IsDowntimed = true'
  run_sw mysql-move worker-node
  expect_skip "writer_downtimed: main-mysql-mysql-1 is the writer" bad-start-state
  move_env
  orc_inst "" "$fq0" '.IsDowntimed = true'
  run_sw mysql-move worker-node
  expect_result "writer_downtimed: a no-op does not read it" 0 no-op no-op
  move_env
  orc_inst "" "$fq0" '.IsDowntimed = true'
  run_sw mysql-check "$W"
  expect_result "writer_downtimed: mysql-check does not read it" 10 skip primary-on-worker
  while IFS='|' read -r name prog; do
    move_env
    jq --arg h "$fq0" "$prog" "$FIX/orc-cluster.json" >"$(fx orc-cluster).out"
    run_sw mysql-move "$W"
    expect_skip "writer_downtimed: $name" cannot-read
    chk_true "writer_downtimed: $name, the reason" grep -q "records for the writer $fq0:3306, want 1" "$T/out"
  done <<'CASES'
no record|map(select(.Key.Hostname != $h))
two records|. + map(select(.Key.Hostname == $h))
CASES
}

# A transaction that only the old primary holds, or an answer that cannot rule one out, stops the
# move before the worker reboots.
t_lost_transactions() {
  local name body want lost
  for lost in aab958e1-dacd-11f0-8e57-269c53001087:51813526 \
    9347c6d8-dacd-11f0-8104-c213a6123a07:7-9,aab958e1-dacd-11f0-8e57-269c53001087:51813526; do
    move_env
    trace_on
    printf '%s\n' "$lost" >"$T/k/lost1.out"
    run_sw mysql-move "$W"
    expect_post_stop "lost_transactions: $lost" final-check main-mysql-mysql-0 main-mysql-mysql-1 1 2
    chk_true "lost_transactions: $lost, the reason names them" \
      grep -q "postcondition 7: main-mysql-mysql-0 holds transactions that main-mysql-mysql-1 lacks: $lost; do not restart main-mysql-mysql-0 " "$T/out"
  done
  while IFS='|' read -r name body; do
    move_env
    trace_on
    printf '%b' "$body" >"$T/k/lost1.out"
    run_sw mysql-move "$W"
    expect_post_stop "lost_transactions: $name" final-check main-mysql-mysql-0 main-mysql-mysql-1 1 2
    chk_true "lost_transactions: $name, the reason" \
      grep -q 'postcondition 7 not checked: cannot read the transactions that main-mysql-mysql-1 lacks"$' "$T/out"
  done <<'CASES'
an empty reply|
a blank line|\n
NULL|NULL\n
an error text|ERROR 1772\n
CASES
  move_env
  trace_on
  printf '1\n' >"$T/k/lost1.rc"
  run_sw mysql-move "$W"
  expect_post_stop "lost_transactions: the query fails" final-check main-mysql-mysql-0 main-mysql-mysql-1 1 2
  # The old primary's set goes into SQL text, so an unusable one is never sent.
  for want in - "x') OR ('1"; do
    move_env
    trace_on
    gtid_fx 0 "$want" taken del1 del2
    run_sw mysql-move "$W"
    expect_post_stop "lost_transactions: the old set $want" final-check main-mysql-mysql-0 main-mysql-mysql-1 1 2
    chk_true "lost_transactions: the old set $want, the reason" \
      grep -q 'postcondition 7 not checked: cannot read the GTID set of main-mysql-mysql-0"$' "$T/out"
    chk "lost_transactions: the old set $want is not sent" 0 "$(count GTID_SUBTRACT "$T/k/kubectl.argv")"
  done
}

# A reverse move that the guard ends after the takeover: an exit 3 before step 5.8 (MV_STEP=endpoint).
# The line must carry from= the old writer, main-mysql-mysql-1, and to= the pod the takeover reply
# names, main-mysql-mysql-0, so a guard that takes either from the forward fixture fails.
t_guard_reverse_fields() {
  local name="guard_reverse_fields"
  move_env
  use_refreshed ""
  stage_move back
  move_direct "$(at_cmd cmd_mysql_move 'MV_STEP=endpoint' 'exit 3')" mysql-move worker-node
  chk_true "$name: the hook ran" test -e "$T/at-cmd"
  expect_result "$name" 20 stop unplanned-exit
  expect_last_record "$name"
  chk "$name: takeover calls" 1 "$(takeover_calls)"
  chk_true "$name: the from= and to= fields" grep -q ' from=main-mysql-mysql-1 to=main-mysql-mysql-0 step=' "$T/out"
}
# A takeover that times out at DBSW_TAKEOVER_WAIT, and one that exits 1: the takeover did not
# return success, so to= stays empty.
t_takeover_times_out() {
  local b s got='' dl=''
  move_env
  trace_on
  export DBSW_TAKEOVER_WAIT=1
  touch "$T/k/orc-takeover.stall"
  # The takeover runs with cut_run, whose watcher ends it once it has stalled and the clock has
  # reached the limit the script chooses. The wrapper records that limit. It changes only the bound of
  # the downtime request: if the machine is busy, that request can use up the 1 s.
  # shellcheck disable=SC2016 # shell text for move_direct
  move_direct "$START_TRACE$CUT_RUN"'
    run_bounded() {
      if [[ " $* " == *" graceful-master-takeover-auto "* ]]; then
        printf "%s %s\n" "$1" "$DBSW_DEADLINE_AT" >"$T/cut-in"
        cut_run "$@"
        printf "%s\n" "$RUN_RC" >"$T/cut-rc"
        return 0
      fi
      if [[ " $* " == *" begin-downtime "* ]]; then set -- "$DBSW_DEADLINE_AT" "${@:2}"; fi
      real_run_bounded "$@"
    }'
  expect_post_stop "takeover_times_out" takeover main-mysql-mysql-0 "" 1 0
  b=$(step_bound takeover)
  s=$(cat "$T/started-move_takeover" 2>/dev/null)
  chk "takeover_times_out: the takeover bound_at is the start ${s:-none} plus DBSW_TAKEOVER_WAIT" "$((${s:-0} + 1))" "${b:-none}"
  { read -r got dl <"$T/cut-in"; } 2>/dev/null || true
  chk "takeover_times_out: run_bounded received the logged takeover bound" "${b:-none}" "${got:-missing}"
  chk_true "takeover_times_out: the bound ${b:-none} comes before the deadline ${dl:-none}" test "${b:-0}" -lt "${dl:-0}"
  chk_true "takeover_times_out: the takeover stalled" test -e "$T/k/stall.ready"
  chk_true "takeover_times_out: the watcher ended the takeover" test -e "$T/cut-fired"
  chk "takeover_times_out: the timeout ended the takeover (124)" 124 "$(cat "$T/cut-rc" 2>/dev/null)"
  chk_true "takeover_times_out: ended at or after the takeover bound" test "$END_US" -ge $((${b:-0} * 1000000))
  chk_true "takeover_times_out: the result names status 124" grep -q 'the takeover failed or timed out: status 124"$' "$T/out"
  release_stalls
  move_env
  trace_on
  printf '1\n' >"$T/k/orc-takeover.rc"
  run_sw mysql-move "$W"
  expect_post_stop "takeover_times_out: the takeover exits 1" takeover main-mysql-mysql-0 "" 1 0
  chk_true "takeover_times_out: the takeover exits 1, the result names status 1" grep -q 'the takeover failed or timed out: status 1"$' "$T/out"
}

t_takeover_reports_old_writer() {
  move_env
  trace_on
  printf 'main-mysql-mysql-0.main-mysql-mysql.databases:3306\n' >"$T/k/orc-takeover.out"
  run_sw mysql-move "$W"
  expect_post_stop "takeover_reports_old_writer" takeover main-mysql-mysql-0 main-mysql-mysql-0 1 0
  chk "takeover_reports_old_writer: the results file is empty" 0 "$(wc -c <"$(results_file)" | tr -d ' ')"
}

t_takeover_reply_malformed() {
  local name body
  while IFS='|' read -r name body; do
    move_env
    trace_on
    printf '%b' "$body" >"$T/k/orc-takeover.out"
    run_sw mysql-move "$W"
    expect_post_stop "takeover_reply_malformed: $name" takeover main-mysql-mysql-0 "" 1 0
  done <<'CASES'
ok|ok\n
port 3307|main-mysql-mysql-1.main-mysql-mysql.databases:3307\n
the line twice|main-mysql-mysql-1.main-mysql-mysql.databases:3306\nmain-mysql-mysql-1.main-mysql-mysql.databases:3306\n
trailing text on the line|main-mysql-mysql-1.main-mysql-mysql.databases:3306 done\n
a trailing line|main-mysql-mysql-1.main-mysql-mysql.databases:3306\ndone\n
a blank second line|main-mysql-mysql-1.main-mysql-mysql.databases:3306\n\n
a NUL byte|main-mysql-mysql-1.main-mysql-mysql.databases:3306\0\n
an empty reply|
CASES
  move_env
  printf 'main-mysql-mysql-1.main-mysql-mysql.databases:3306' >"$T/k/orc-takeover.out"
  run_sw mysql-move "$W"
  expect_moved "takeover_reply_malformed: the line without a newline is valid"
}

# The authenticated client can echo the password in its reply and on stderr.
t_takeover_hides_reply() {
  local f hits=0
  move_env
  printf 'auth orchestrator:%s ok\n' "$ORC_PW" >"$T/k/orc-takeover.out"
  printf 'auth orchestrator:%s\n' "$ORC_PW" >"$T/k/orc-takeover.err"
  run_sw mysql-move "$W"
  expect_result "takeover_hides_reply: a stop" 20 stop postcondition
  for f in "$T/out" "$T/err" "$T"/log/runs/* "$T"/log/results/* "$MARK"/*; do
    if [[ -f $f ]] && grep -qF -- "$ORC_PW" "$f"; then hits=$((hits + 1)); fi
  done
  chk "takeover_hides_reply: no password in stdout, stderr, the logs or the marker" 0 "$hits"
  chk_true "takeover_hides_reply: the log has the takeover's status" \
    grep -q 'note="the takeover through main-mysql-orc-1 exited with status 0 after [0-9]*s"' "$T/log/runs/run-A.log"
}

t_results_unwritable_before_move() {
  local how
  for how in dir-mode directory; do
    move_env
    if [[ $how == dir-mode ]]; then chmod 0500 "$T/log/results"; else mkdir "$T/log/results/run-A.log"; fi
    run_sw mysql-move "$W"
    chmod 0700 "$T/log/results"
    expect_skip "results_unwritable_before_move ($how)" record-unwritable
    chk "results_unwritable_before_move ($how): step 5.4, from= the writer" \
      "move-record-check main-mysql-mysql-0" "$(field step) $(field from)"
    chk_true "results_unwritable_before_move ($how): no marker" test ! -e "$MARK/run-A"
    chk "results_unwritable_before_move ($how): 0 takeover calls" 0 "$(takeover_calls)"
    chk "results_unwritable_before_move ($how): metric 0" 0 "$(metric active)"
  done
}

t_marker_write_fails() {
  move_env
  chmod 0500 "$MARK"
  run_sw mysql-move "$W"
  chmod 0700 "$MARK"
  expect_result "marker_write_fails" 21 stop marker-unpersisted
  chk "marker_write_fails: step, from= and to=" "move-marker main-mysql-mysql-0 " "$(field step) $(field from) $(field to)"
  chk "marker_write_fails: 0 takeover calls, 0 deletes" "0 0" "$(takeover_calls) $(delete_calls)"
  chk "marker_write_fails: no marker" 0 "$(find "$MARK" -mindepth 1 | wc -l | tr -d ' ')"
  chk "marker_write_fails: metric 0, from check 3" 0 "$(metric active)"
}

# metric_fails_once_marked [SH]: the metric directory turns read-only at the first metric-lock
# call that finds this run's marker, so step 5.6 and every later publication fail. SH runs then
# too.
metric_fails_once_marked() {
  export STUB_MLOCK_PRE="if [ -e '$MARK/run-A' ]; then chmod 0500 '$T/metric'; ${1:-:}; fi"
}

t_move_metric_publish_fails() {
  local name how want
  move_env
  write_metric 0 0
  metric_fails_once_marked
  run_sw mysql-move "$W"
  chmod 0700 "$T/metric"
  expect_result "move_metric_publish_fails" 10 skip metric-unpublished
  chk "move_metric_publish_fails: step and from=" "move-metric main-mysql-mysql-0" "$(field step) $(field from)"
  chk_true "move_metric_publish_fails: own marker removed" test ! -e "$MARK/run-A"
  chk "move_metric_publish_fails: 0 takeover calls" 0 "$(takeover_calls)"
  chk "move_metric_publish_fails: the metric file still says 0" 0 "$(metric active)"
  move_env
  write_metric 0 0
  metric_fails_once_marked "chmod 0500 '$MARK'"
  run_sw mysql-move "$W"
  chmod 0700 "$T/metric" "$MARK"
  expect_result "move_metric_publish_fails: the removal fails too" 20 stop marker-present
  chk_true "move_metric_publish_fails: the removal fails, the marker stays" test -f "$MARK/run-A"
  chk "move_metric_publish_fails: the removal fails, 0 takeover calls" 0 "$(takeover_calls)"
  # The same-run marker appears after check 3 and before step 5.5, so the call did not write it.
  move_env
  printf 'run=run-A\n' >"$T/k/nodes.post.text"
  printf "cp '%s' '%s'\n" "$T/k/nodes.post.text" "$MARK/run-A" >"$T/k/nodes.post"
  metric_fails_once_marked
  run_sw mysql-move "$W"
  chmod 0700 "$T/metric"
  expect_result "move_metric_publish_fails: a marker this call did not write" 20 stop marker-present
  chk "move_metric_publish_fails: a marker this call did not write stays as it was" "run=run-A" "$(cat "$MARK/run-A" 2>/dev/null)"
  chk "move_metric_publish_fails: a marker this call did not write, 0 takeover calls" 0 "$(takeover_calls)"
  chk "move_metric_publish_fails: a marker this call did not write, the reason" \
    "cannot publish the stop metric, and the stop marker $MARK/run-A stays" "$(field_reason)"
  # The same marker. At the step-5.6 lock call, the lock file becomes a directory, so the final
  # publication fails before it lists; the metric directory turns read-only, so the step-5.6
  # publication fails after its listing. omitted: the marker goes before that listing, which is
  # newer than write_marker's check. unlisted: the marker directory turns unreadable, so
  # write_marker's check, which found the marker, decides.
  for how in omitted unlisted; do
    name="move_metric_publish_fails: a marker this call did not write, $how"
    move_env
    printf 'run=run-A\n' >"$T/k/nodes.post.text"
    printf "cp '%s' '%s'\n" "$T/k/nodes.post.text" "$MARK/run-A" >"$T/k/nodes.post"
    if [[ $how == omitted ]]; then
      export STUB_MLOCK_PRE="if [ -e '$MARK/run-A' ]; then rm -f '$MARK/run-A' '$METRIC.lock' && mkdir '$METRIC.lock' && chmod 0500 '$T/metric'; fi"
      want="cannot publish the stop metric, and cannot confirm that the stop marker $MARK/run-A is gone: this call did not write it, and the listing of the failed publication does not show it"
    else
      export STUB_MLOCK_PRE="if [ -e '$MARK/run-A' ]; then rm -f '$METRIC.lock' && mkdir '$METRIC.lock' && chmod 0 '$MARK' && chmod 0500 '$T/metric'; fi"
      want="cannot publish the stop metric, and the stop marker $MARK/run-A stays"
    fi
    run_sw mysql-move "$W"
    unset STUB_MLOCK_PRE
    chmod 0700 "$T/metric" "$MARK"
    expect_result "$name" 20 stop marker-present
    chk "$name: the lock file is a directory, 0 takeover calls" "yes 0" "$(if [[ -d $METRIC.lock ]]; then echo yes; fi) $(takeover_calls)"
    chk "$name: marker" "$(if [[ $how == omitted ]]; then echo absent; else echo kept; fi)" "$(own_marker)"
    chk "$name: the reason" "$want" "$(field_reason)"
  done
}

t_move_metric_publish_fails_keeps_other_marker() {
  move_env
  touch "$MARK/run-B"
  set_mtime 1764400000 "$MARK/run-B"
  metric_fails_once_marked
  run_sw mysql-move "$W"
  chmod 0700 "$T/metric"
  expect_result "move_metric_publish_fails_keeps_other_marker" 10 skip metric-unpublished
  chk_true "move_metric_publish_fails_keeps_other_marker: run-B stays" test -e "$MARK/run-B"
  chk_true "move_metric_publish_fails_keeps_other_marker: run-A removed" test ! -e "$MARK/run-A"
  unset STUB_MLOCK_PRE
  run_sw publish-metric
  chk "move_metric_publish_fails_keeps_other_marker: publish-metric then writes 1 with run-B's mtime" \
    "0 1 1764400000" "$RC $(metric active) $(metric since_seconds)"
}

t_rollback_publication_count() {
  move_env
  trace_on
  metric_fails_once_marked
  run_sw mysql-move "$W"
  chmod 0700 "$T/metric"
  expect_result "rollback_publication_count" 10 skip metric-unpublished
  chk "rollback_publication_count: 3 attempts: check 3, step 5.6, after the rollback" \
    "P[,absent,absent] P[run-A,0,0] P[,0,0]" "$(trace_events)"
}

# hold_metric_once: STUB_TRACE text. The first stub call that finds this run's marker starts a
# process that takes the metric lock and holds it until $T/k/release exists. The call returns
# once the lock is held. The stub flock runs STUB_TRACE before it locks, so the step-5.6
# publication finds the lock held.
hold_metric_once() {
  cat >"$T/hold.sh" <<EOT
if [ -e '$MARK/run-A' ] && [ ! -e '$T/mstarted' ]; then
  : >'$T/mstarted'
  '$REAL_PERL' -MFcntl=:flock -e 'open(my \$f, ">>", \$ARGV[0]) or die; flock(\$f, LOCK_EX) or die;
    open(my \$r, ">", \$ARGV[1]) or die; close \$r;
    for (1 .. 1200) { last if -e \$ARGV[2]; select(undef, undef, undef, 0.1) }' \\
    '$METRIC.lock' '$T/mheld' '$T/k/release' </dev/null >/dev/null 2>&1 &
  echo "mholder \$!" >>'$T/k/stall.pids'
  i=0
  while [ ! -e '$T/mheld' ] && [ \$i -lt 600 ]; do sleep 0.1; i=\$((i + 1)); done
fi
EOT
  export STUB_TRACE="sh '$T/hold.sh'"
}

t_metric_lock_held_before_takeover() {
  move_env
  hold_metric_once
  run_sw mysql-move "$W"
  chk_true "metric_lock_held_before_takeover: the holder took the lock" test -e "$T/mheld"
  expect_result "metric_lock_held_before_takeover" 10 skip metric-unpublished
  chk "metric_lock_held_before_takeover: 0 takeover calls" 0 "$(takeover_calls)"
  chk_true "metric_lock_held_before_takeover: check 3 published" \
    grep -q 'step=metric note="published stop_active=0 since=0"' "$T/log/runs/run-A.log"
  chk "metric_lock_held_before_takeover: step 5.6 and the rollback each wait for the lock" 2 \
    "$(count 'note="no metric lock within 10s"' "$T/log/runs/run-A.log")"
  chk_true "metric_lock_held_before_takeover: marker removed" test ! -e "$MARK/run-A"
  release_stalls
}

t_results_append_fails() {
  move_env
  trace_on
  stage_post del2 endpointslices "chmod 0400 '$T/log/results/run-A.log'"
  run_sw mysql-move "$W"
  expect_result "results_append_fails" 20 stop record-failed
  chk "results_append_fails: step, from= and to=" "move-record main-mysql-mysql-0 main-mysql-mysql-1" \
    "$(field step) $(field from) $(field to)"
  chk "results_append_fails: 1 takeover, 2 deletes" "1 2" "$(takeover_calls) $(delete_calls)"
  chk_true "results_append_fails: marker kept" test -f "$MARK/run-A"
  chk "results_append_fails: the marker is unchanged since the downtime call" "$(marker_sum_at_downtime)" "$(marker_sum)"
  chk "results_append_fails: no moved line" 0 "$(count '^result=moved ' "$(results_file)")"
  chk "results_append_fails: metric 1" 1 "$(metric active)"
}

# expect_two_records NAME: the results file holds the moved line, then the stdout stop line.
expect_two_records() {
  local -a lines
  local re="^result=moved run=$NM_RUN_ID db=mysql worker=$W from=main-mysql-mysql-0 to=main-mysql-mysql-1 step=move reason_code=moved reason=\"moved the MySQL primary from main-mysql-mysql-0 to main-mysql-mysql-1 in [0-9]+s\"$"
  mapfile -t lines <"$(results_file)"
  chk "$1: the results file holds 2 lines" 2 "${#lines[@]}"
  if [[ ${lines[0]:-} =~ $re ]]; then ok "$1: line 1 is the moved line"; else bad "$1: line 1 is the moved line (got=[${lines[0]:-}])"; fi
  chk_true "$1: the file is line 1, then the stdout bytes" cmp -s "$(results_file)" <(head -n 1 "$(results_file)" && cat "$T/out")
}

t_marker_removal_fails() {
  move_env
  stage_post del2 endpointslices "chmod 0500 '$MARK'"
  run_sw mysql-move "$W"
  chmod 0700 "$MARK"
  expect_result "marker_removal_fails" 20 stop marker-not-removed
  chk "marker_removal_fails: step, from= and to=" "cleanup main-mysql-mysql-0 main-mysql-mysql-1" \
    "$(field step) $(field from) $(field to)"
  expect_two_records "marker_removal_fails"
  chk_true "marker_removal_fails: marker kept" test -f "$MARK/run-A"
  chk "marker_removal_fails: metric 1" 1 "$(metric active)"
  chk "marker_removal_fails: 1 takeover, 2 deletes" "1 2" "$(takeover_calls) $(delete_calls)"
}

# This run's marker comes back after the cleanup's rm and before the final listing.
t_marker_back_in_final_listing() {
  local name=marker_back_in_final_listing
  move_env
  # shellcheck disable=SC2016 # shell text for move_direct
  move_direct "$(at_cmd move_cleanup 'publish_metric after' ': >"$MARK/run-A"')"
  chk_true "$name: the hook ran" test -e "$T/at-cmd"
  expect_result "$name" 20 stop marker-not-removed
  chk "$name: step" cleanup "$(field step)"
  expect_two_records "$name"
  chk "$name: marker, metric" "kept 1" "$(own_marker) $(metric active)"
  chk_true "$name: the log names the returned marker" \
    grep -qF "the stop marker of run run-A is back in the final listing" "$T/log/runs/run-A.log"
}

# rev_find: a find on $T/xbin returns the marker listing (the script's only `find -H`) in reverse
# C order, so the listing order always differs from the order the removal needs. It appends each
# listing it returned to $T/listing as a line "c|b|a|": check 3, step 5.6, the cleanup, then the
# publication after it.
rev_find() {
  mkdir -p "$T/xbin"
  # shellcheck disable=SC2016 # shell and Perl text for the wrapper
  printf '#!/bin/sh\nif [ "$1" != -H ]; then exec %s "$@"; fi\n%s "$@" >%s || exit $?\n%s -0 -e %s <%s\n' \
    "$(command -v find)" "$(command -v find)" "'$T/find.out'" "$REAL_PERL" \
    "'my @n = reverse sort <STDIN>; print @n; open(my \$f, \">>\", \$ENV{LISTING}) or exit 1; print \$f map({ my \$x = \$_; chop \$x; \$x =~ s{.*/}{}; \"\$x|\" } @n), \"\\n\";'" \
    "'$T/find.out'" >"$T/xbin/find"
  chmod +x "$T/xbin/find"
  export LISTING="$T/listing"
}

# A directory marker stands in for a marker that rm without -r cannot remove.
t_partial_cleanup_keeps_own_marker() {
  move_env
  mkdir "$MARK/run-B"
  run_sw mysql-move "$W"
  expect_result "partial_cleanup_keeps_own_marker" 20 stop marker-not-removed
  expect_two_records "partial_cleanup_keeps_own_marker"
  chk_true "partial_cleanup_keeps_own_marker: this run's marker stays" test -f "$MARK/run-A"
  chk_true "partial_cleanup_keeps_own_marker: run-B stays" test -d "$MARK/run-B"
  chk "partial_cleanup_keeps_own_marker: metric 1" 1 "$(metric active)"
  : >"$STUB_LOG"
  run_sw mysql-move "$W"
  expect_result "partial_cleanup_keeps_own_marker: the next same-run call" 20 stop marker-present
  chk "partial_cleanup_keeps_own_marker: the next call, 0 kubectl" 0 "$(kcalls)"
  # The marker that cannot be removed sorts before this run's.
  move_env
  export NM_RUN_ID=run-M
  mkdir "$MARK/run-B"
  run_sw mysql-move "$W"
  expect_result "partial_cleanup_keeps_own_marker: run-B sorts first" 20 stop marker-not-removed
  expect_two_records "partial_cleanup_keeps_own_marker: run-B sorts first"
  chk_true "partial_cleanup_keeps_own_marker: run-B sorts first, run-M stays" test -f "$MARK/run-M"
  chk_true "partial_cleanup_keeps_own_marker: run-B sorts first, run-B stays" test -d "$MARK/run-B"
  # run-B can be removed and sorts first; the listing names the directory marker run-C before it.
  move_env
  touch "$MARK/run-B"
  mkdir "$MARK/run-C"
  rev_find
  PATH="$T/xbin:$PATH" run_sw mysql-move "$W"
  expect_result "partial_cleanup_keeps_own_marker: sorted order" 20 stop marker-not-removed
  chk "partial_cleanup_keeps_own_marker: sorted order, the cleanup listing" "run-C|run-B|run-A|" "$(sed -n 3p "$T/listing" 2>/dev/null)"
  chk_true "partial_cleanup_keeps_own_marker: sorted order, run-B removed" test ! -e "$MARK/run-B"
  chk_true "partial_cleanup_keeps_own_marker: sorted order, run-C stays" test -d "$MARK/run-C"
  chk_true "partial_cleanup_keeps_own_marker: sorted order, run-A stays" test -f "$MARK/run-A"
  chk "partial_cleanup_keeps_own_marker: sorted order, the cleanup log" \
    "removed the stop marker of run run-B|cannot remove the stop marker of run run-C: the lookup after its rm shows it|the cleanup listing showed this run's marker, so this run's marker stays|" \
    "$(sed -En 's/.* step=cleanup note="((removed|cannot remove|the cleanup listing showed) [^"]*)"$/\1/p' "$T/log/runs/run-A.log" | tr '\n' '|')"
}

t_final_metric_publish_fails() {
  move_env
  export STUB_MLOCK_PRE="if [ ! -e '$MARK/run-A' ] && [ -s '$T/log/results/run-A.log' ]; then chmod 0500 '$T/metric'; fi"
  run_sw mysql-move "$W"
  chmod 0700 "$T/metric"
  expect_result "final_metric_publish_fails" 0 moved moved
  chk "final_metric_publish_fails: from= and to=" "main-mysql-mysql-0 main-mysql-mysql-1" "$(field from) $(field to)"
  chk_true "final_metric_publish_fails: a log line names the failure" \
    grep -q 'step=cleanup note="the metric publication after the cleanup failed' "$T/log/runs/run-A.log"
  chk "final_metric_publish_fails: the metric file is stale" 1 "$(metric active)"
  chk_true "final_metric_publish_fails: marker removed" test ! -e "$MARK/run-A"
  chk_true "final_metric_publish_fails: the results file holds the stdout bytes" cmp -s "$T/out" "$(results_file)"
}

# at_back COMMAND ACTION [FUNC]: shell text for move_direct. A DEBUG trap in FUNC (default
# move_cleanup) creates this run's marker again before `publish_metric after`, once, and runs
# ACTION before the first command whose text is COMMAND after that. Before the next command of the
# call's own shell, it writes SIG_PENDING to $T/sig-seen.
at_back() {
  # shellcheck disable=SC2016 # shell text for move_direct
  printf 'set -o functrace\nAT_CMD=%q AT_FN=%q AT_TOP=$BASHPID\n%s' "$1" "${3:-move_cleanup}" \
    'trap '"'"'if [[ $BASHPID == "$AT_TOP" && -e $T/at-cmd && ! -e $T/sig-seen ]]; then
      printf "%s\n" "${SIG_PENDING:-none}" >"$T/sig-seen"
    elif [[ $BASHPID == "$AT_TOP" && ${FUNCNAME[0]:-} == "$AT_FN" ]]; then
      if [[ $BASH_COMMAND == "publish_metric after" && ! -e $T/back ]]; then
        : >"$MARK/$NM_RUN_ID"
        : >"$T/back"
      elif [[ $BASH_COMMAND == "$AT_CMD" && -e $T/back && ! -e $T/at-cmd ]]; then
        : >"$T/at-cmd"
        '"$2"'
      fi
    fi'"'"' DEBUG'
}
# The two commands of the returned-marker branch, each with an abort (exit 3) and a SIGTERM before
# it. Phase cleaned with the marker present: an abort gives 20 unplanned-exit. No checkpoint
# follows, so a signal is consumed by finish_recorded's planned row-5 line.
t_marker_back_aborts() {
  local name cmd act
  # shellcheck disable=SC2016 # the commands' text, not expansions
  for cmd in 'log_note cleanup "the stop marker of run $NM_RUN_ID is back $MB_HOW"' 'seen=1'; do
    for act in 'exit 3' 'kill -TERM $BASHPID'; do
      name="marker_back_aborts: ${act%% *} before ${cmd%% *}"
      move_env
      move_direct "$(at_back "$cmd" "$act")"
      chk_true "$name: the marker came back and the hook ran" test -e "$T/back" -a -e "$T/at-cmd"
      if [[ $act == exit* ]]; then
        expect_result "$name" 20 stop unplanned-exit
      else
        expect_result "$name" 20 stop marker-not-removed
        chk "$name: the call recorded the SIGTERM" TERM "$(cat "$T/sig-seen" 2>/dev/null)"
      fi
      chk "$name: step, marker" "cleanup kept" "$(field step) $(own_marker)"
      expect_two_records "$name"
    done
  done
}
# stat_fails NAME: a stat wrapper in $T/xbin fails for a path whose last component is NAME, so a
# listing that meets that entry is incomplete.
stat_fails() {
  mkdir -p "$T/xbin"
  cat >"$T/xbin/stat" <<EOF
#!/bin/sh
for a; do last=\$a; done
case \$last in */$1) exit 1 ;; esac
exec '$(command -v stat)' "\$@"
EOF
  chmod +x "$T/xbin/stat"
}
# The item-14 publication gives no complete listing. If this run's marker came back, or the probe
# that then decides cannot look it up, the call stops on row 5; a probe that confirms the marker
# absent keeps row 6. Fixtures, set by a hook before `publish_metric after`:
#   open     the marker comes back; the lock file becomes a directory, so the open fails
#   wait     the marker comes back; hold_lock holds the lock until the call returns
#   stat     the marker comes back with run-Z, whose stat fails, so the listing is incomplete. A
#            find wrapper (sw_sorted_find) lists run-A first, so the failure is on a later entry
#   absent   run-Z alone: the listing is incomplete and the marker stays gone
#   unknown  the lock file becomes a directory, and the probe's lstat of the marker exits 2
t_marker_back_unlisted() {
  local name how act
  # shellcheck disable=SC2016 # shell text for move_direct
  for how in open wait stat absent unknown; do
    name="marker_back_unlisted: $how"
    move_env
    case $how in
    open) act=': >"$MARK/run-A"; rm -f "$METRIC.lock" && mkdir "$METRIC.lock"' ;;
    wait) act=': >"$MARK/run-A"; hold_lock "$METRIC.lock" release' ;;
    stat) act=': >"$MARK/run-A"; : >"$MARK/run-Z"' ;;
    absent) act=': >"$MARK/run-Z"' ;;
    unknown) act=': >"$T/gate"; rm -f "$METRIC.lock" && mkdir "$METRIC.lock"' ;;
    esac
    case $how in
    stat | absent) stat_fails run-Z ;;
    unknown) probe_wrapper "$MARK/run-A" "if [ -e '$T/gate' ]; then exit 2; fi" ;;
    esac
    sw_sorted_find
    PATH="$T/swfind:$T/xbin:$PATH" move_direct "$(at_cmd move_cleanup 'publish_metric after' "$act")"
    : >"$T/release-lock"
    chk_true "$name: the hook ran" test -e "$T/at-cmd"
    if [[ $how == stat ]]; then
      chk "$name: the final listing names run-A, then run-Z" "run-A|run-Z|" "$(tail -n 1 "$T/swfind/listing" 2>/dev/null)"
    fi
    if [[ $how == absent ]]; then
      expect_result "$name" 0 moved moved
      chk "$name: one record, marker" "1 absent" "$(wc -l <"$(results_file)" | tr -d ' ') $(own_marker)"
      chk_true "$name: no back line" not grep -q 'is back after' "$T/log/runs/run-A.log"
      continue
    fi
    expect_result "$name" 20 stop marker-not-removed
    chk "$name: step" cleanup "$(field step)"
    expect_two_records "$name"
    chk "$name: marker" "$(if [[ $how == unknown ]]; then echo absent; else echo kept; fi)" "$(own_marker)"
    if [[ $how == unknown ]]; then
      chk_true "$name: the log says the removal is unconfirmed" grep -qF \
        "cannot confirm that the stop marker of run run-A is gone: the final publication gave no complete listing, and the lookup failed" \
        "$T/log/runs/run-A.log"
      chk_true "$name: the log does not say the marker is back" not grep -qF "the stop marker of run run-A is back" "$T/log/runs/run-A.log"
      chk "$name: the reason names the failed check" \
        "moved and recorded, but cannot confirm that the stop markers in $MARK are gone: the final publication gave no complete listing, and the lookup failed" \
        "$(field_reason)"
    else
      chk_true "$name: the log names the probe's answer" grep -qF \
        "is back after the final publication, which gave no complete listing (lookup: present)" "$T/log/runs/run-A.log"
    fi
  done
}
# The rollback's returned-marker branch: the step-5.6 publication fails once, the marker comes
# back before the rollback's `publish_metric after`, which lists it, and an exit 3 or a SIGTERM
# comes before the branch's log_note or its seen=1. Phase rollback with the marker present: an
# abort gives 20 unplanned-exit, appended. No checkpoint follows, so finish consumes a signal and
# the call ends 20 marker-present, with no record.
t_rollback_back_aborts() {
  local name cmd act
  # shellcheck disable=SC2016 # the commands' text, not expansions
  for cmd in 'log_note move-metric "the stop marker $marker is back $MB_HOW"' 'seen=1'; do
    for act in 'exit 3' 'kill -TERM $BASHPID'; do
      name="rollback_back_aborts: ${act%% *} before ${cmd%% *}"
      move_env
      export STUB_MLOCK_PRE="if [ -e '$MARK/run-A' ] && [ ! -e '$T/failed-once' ]; then chmod 0500 '$T/metric'; : >'$T/failed-once'; fi"
      move_direct "$(at_back "$cmd" "$act" move_publish)"
      unset STUB_MLOCK_PRE
      chmod 0700 "$T/metric"
      chk_true "$name: the marker came back and the hook ran" test -e "$T/back" -a -e "$T/at-cmd"
      if [[ $act == exit* ]]; then
        expect_result "$name" 20 stop unplanned-exit
        expect_last_record "$name"
      else
        expect_result "$name" 20 stop marker-present
        chk "$name: no record" 0 "$(cat "$(results_file)" 2>/dev/null | wc -l | tr -d ' ')"
        chk "$name: the call recorded the SIGTERM" TERM "$(cat "$T/sig-seen" 2>/dev/null)"
      fi
      chk "$name: step, marker, takeover calls" "move-metric kept 0" "$(field step) $(own_marker) $(takeover_calls)"
    done
  done
}
# The step-5.6 publication fails once and the rollback removes the marker; a hook before the
# rollback's `publish_metric after` acts. If the marker comes back and that publication lists it
# (listed), or fails before it lists (open, the lock file becomes a directory), the call ends 20
# marker-present and keeps the marker. If the publication fails before it lists and the marker
# stays gone (absent), the probe confirms the absence and the call ends 10.
# rollback_publication_count covers a publication that fails after it lists: it ends 10 too.
t_rollback_marker_back() {
  local name how act
  # shellcheck disable=SC2016 # shell text for move_direct
  for how in listed open absent; do
    name="rollback_marker_back: $how"
    move_env
    export STUB_MLOCK_PRE="if [ -e '$MARK/run-A' ] && [ ! -e '$T/failed-once' ]; then chmod 0500 '$T/metric'; : >'$T/failed-once'; fi"
    act='chmod 0700 "$T/metric"'
    if [[ $how != absent ]]; then act+='; : >"$MARK/run-A"'; fi
    if [[ $how != listed ]]; then act+='; rm -f "$METRIC.lock" && mkdir "$METRIC.lock"'; fi
    move_direct "$(at_cmd move_publish 'publish_metric after' "$act")"
    unset STUB_MLOCK_PRE
    chmod 0700 "$T/metric"
    chk_true "$name: the hook ran" test -e "$T/at-cmd"
    if [[ $how == absent ]]; then
      expect_result "$name" 10 skip metric-unpublished
      chk "$name: marker, takeover calls" "absent 0" "$(own_marker) $(takeover_calls)"
      continue
    fi
    expect_result "$name" 20 stop marker-present
    # A step-5.6 stop through finish writes no record.
    chk "$name: one stdout line, step, marker, takeover calls, records" "1 move-metric kept 0 0" \
      "$(wc -l <"$T/out" | tr -d ' ') $(field step) $(own_marker) $(takeover_calls) $(cat "$(results_file)" 2>/dev/null | wc -l | tr -d ' ')"
    if [[ $how == listed ]]; then
      chk "$name: the second publication published the marker" 1 "$(metric active)"
      chk_true "$name: the log names the listing" grep -qF "is back in the final listing" "$T/log/runs/run-A.log"
    fi
  done
}
# The cleanup publication fails before it lists: the lock file cannot be opened, or the lock wait
# times out. PUB_LISTED stays 0, so marker_back asks the probe instead of the stale PUB_OWN, and
# the probe's absent keeps the call on row 6.
t_final_publication_unlisted() {
  local name how
  for how in open wait; do
    name="final_publication_unlisted: $how"
    move_env
    # shellcheck disable=SC2016 # shell text for move_direct
    case $how in
    open) move_direct "$(at_cmd move_cleanup 'publish_metric after' 'rm -f "$METRIC.lock" && mkdir "$METRIC.lock"')" ;;
    wait) move_direct "$(at_cmd move_cleanup 'publish_metric after' 'hold_lock "$METRIC.lock" release')" ;;
    esac
    : >"$T/release-lock"
    chk_true "$name: the hook ran" test -e "$T/at-cmd"
    expect_result "$name" 0 moved moved
    chk "$name: one record, marker, stale metric" "1 absent 1" \
      "$(wc -l <"$(results_file)" | tr -d ' ') $(own_marker) $(metric active)"
    chk_true "$name: a log line names the failure" \
      grep -q 'step=cleanup note="the metric publication after the cleanup failed' "$T/log/runs/run-A.log"
    chk_true "$name: the publication failed before its listing" \
      grep -qE "step=metric note=\"($(if [[ $how == open ]]; then echo 'cannot open'; else echo 'no metric lock within 10s'; fi))" "$T/log/runs/run-A.log"
  done
}

t_cleanup_publication_count() {
  move_env
  trace_on
  touch "$MARK/run-B"
  run_sw mysql-move "$W"
  expect_moved "cleanup_publication_count"
  chk "cleanup_publication_count: one publication after the takeover, after both removals" \
    "P[run-B,absent,absent] P[run-A,run-B,0,1] T[run-A,run-B,0,1] D[run-A,run-B,0,1] D[run-A,run-B,0,1] P[,1,1]" \
    "$(trace_events)"
}

t_marker_other_run_move_removes() {
  move_env
  touch "$MARK/run-B"
  run_sw mysql-move "$W"
  expect_moved "marker_other_run_move_removes"
  chk "marker_other_run_move_removes: both markers gone" 0 "$(find "$MARK" -mindepth 1 | wc -l | tr -d ' ')"
  chk_true "marker_other_run_move_removes: the removal is logged" \
    grep -q 'step=cleanup note="removed the stop marker of run run-B"' "$T/log/runs/run-A.log"
  # Two other-run markers listed in reverse name order: removed in name order, then run-A.
  move_env
  touch "$MARK/run-B" "$MARK/run-C"
  rev_find
  PATH="$T/xbin:$PATH" run_sw mysql-move "$W"
  expect_moved "marker_other_run_move_removes: two markers"
  chk "marker_other_run_move_removes: the cleanup listing" "run-C|run-B|run-A|" "$(sed -n 3p "$T/listing" 2>/dev/null)"
  chk "marker_other_run_move_removes: removed in name order" "run-B|run-C|run-A|" \
    "$(sed -n 's/.* step=cleanup note="removed the stop marker of run \([^"]*\)"$/\1/p' "$T/log/runs/run-A.log" | tr '\n' '|')"
}

# The stub logs accumulate across calls, so each run starts them empty.
t_run_ids_do_not_collide() {
  local id
  move_env
  for id in A results-A; do
    export NM_RUN_ID=$id
    reset_stage
    : >"$STUB_LOG"
    rm -f "$T/k/kubectl.argv" "$T/k/pod-argv" "$T/k/deletes.log"
    run_sw mysql-move "$W"
    expect_moved "run_ids_do_not_collide: run $id"
  done
  chk "run_ids_do_not_collide: four files" 4 "$(find "$T/log" -type f | wc -l | tr -d ' ')"
  chk "run_ids_do_not_collide: results/A.log holds only run A" "1 1" \
    "$(wc -l <"$T/log/results/A.log" | tr -d ' ') $(count ' run=A ' "$T/log/results/A.log")"
  chk "run_ids_do_not_collide: results/results-A.log holds only run results-A" "1 1" \
    "$(wc -l <"$T/log/results/results-A.log" | tr -d ' ') $(count ' run=results-A ' "$T/log/results/results-A.log")"
  chk "run_ids_do_not_collide: runs/A.log holds no line of the other run" 0 "$(count ' run=results-A ' "$T/log/runs/A.log")"
  chk "run_ids_do_not_collide: runs/results-A.log holds no line of the other run" 0 "$(count ' run=A ' "$T/log/runs/results-A.log")"
}

# ---------------------------------------------------------------- move steps 5.8-5.10: failure paths

# st_fx STAGE KEY [CALL]: the answer prefix of KEY in STAGE, for its CALLth call in that stage or
# for every call.
st_fx() { if [[ -n ${3:-} ]]; then printf '%s' "$T/k/$1/$2.$3"; else printf '%s' "$T/k/$1/$2"; fi; }
# st_src STAGE KEY: the answer KEY has in STAGE before a test edits it.
st_src() { if [[ -e $T/k/$1/$2.out ]]; then printf '%s' "$T/k/$1/$2.out"; else printf '%s' "$T/k/$2.out"; fi; }
# st_jq STAGE KEY CALL PROG [JQ-ARGS...]: KEY's answer in STAGE, edited by PROG.
st_jq() {
  local st=$1 key=$2 call=$3 prog=$4
  shift 4
  jq "$@" "$prog" "$(st_src "$st" "$key")" >"$T/k/jq.tmp" && mv "$T/k/jq.tmp" "$(st_fx "$st" "$key" "$call").out"
}
# shellcheck disable=SC2016 # a jq program, not shell
st_pod() { st_jq "$1" pods "$2" '(.items[] | select(.metadata.name == $p)) |= ('"$4"')' --arg p "$3"; }
st_cp() { cp "$FIX/$4" "$(st_fx "$1" "$2" "$3").out"; }
# st_sql STAGE N CALL FIELD=VALUE...: pod N's SQL row in STAGE, from the stage's row. Fields as in
# sql_fx.
st_sql() {
  local st=$1 n=$2 call=$3 kv f
  local -a row
  shift 3
  IFS=$'\t' read -r -a row <"$(st_src "$st" "sql$n")"
  for kv in "$@"; do
    case ${kv%%=*} in
    ro) f=0 ;;
    sro) f=1 ;;
    src) f=2 ;;
    io) f=3 ;;
    sql) f=4 ;;
    esac
    row[f]=${kv#*=}
  done
  (
    IFS=$'\t'
    printf '%s\n' "${row[*]}"
  ) >"$T/k/sql.tmp"
  mv "$T/k/sql.tmp" "$(st_fx "$st" "sql$n" "$call").out"
}
# count_post PATTERN: stub log lines after the takeover that match the extended regex.
count_post() {
  awk 'f { print } /graceful-master-takeover-auto/ { f = 1 }' "$STUB_LOG" | grep -cE -- "$1" || true
}
waits() { count " step=$1 decision=wait reason=\"${2:-}" "$T/log/runs/run-A.log"; }
step_bound() { sed -n "s/.*note=\"$1 bound_at=\\([0-9]*\\)\"$/\\1/p" "$T/log/runs/run-A.log" | head -n 1; }

# move_direct SH [ARGS...]: main ARGS (default mysql-move "$W") in a subshell that sourced the
# script and ran SH, so SH can wrap the script's functions. Sets RC and END_US, as run_sw does.
move_direct() {
  FS_BEFORE=$(fs_state)
  run_watched move_direct_child "$@"
  END_US=$RUN_END_US
}
move_direct_child() {
  # shellcheck disable=SC1090,SC1091 # the script is sourced from a path known only at run time
  . "$SCRIPT"
  eval "$1"
  if (($# > 1)); then main "${@:2}"; else main mysql-move "$W"; fi
}
# direct_bg SH ARGS...: move_direct's subshell as a background job; BG_PID is its PID.
direct_bg() {
  (
    # shellcheck disable=SC1090,SC1091 # the script is sourced from a path known only at run time
    . "$SCRIPT"
    eval "$1"
    main "${@:2}"
  ) >"$T/out" 2>"$T/err" &
  BG_PID=$!
}
# ended_after_step NAME STEP: the call ended at or after the bound STEP logged.
ended_after_step() {
  local b
  b=$(step_bound "$2")
  chk_true "$1: the $2 bound is logged (${b:-none})" test -n "$b"
  chk_true "$1: ended at or after the $2 bound" test "$END_US" -ge $((${b:-0} * 1000000))
}
# step_says STEP TEXT: the number of wait and stop lines of STEP whose reason holds TEXT.
step_says() { grep -E " step=$1 decision=(wait|stop) reason=" "$T/log/runs/run-A.log" | grep -cF -- "$2" || true; }
# START_TRACE: shell text for move_direct. The first second that move_endpoint_wait,
# move_haproxy or move_takeover reads from epoch goes to $T/started-<function>. It changes no
# value.
# shellcheck disable=SC2016 # shell text that runs in the sourced script
START_TRACE='
  eval "real_$(declare -f epoch)"
  epoch() {
    local v
    v=$(real_epoch)
    case ${FUNCNAME[1]} in
    move_endpoint_wait | move_haproxy | move_takeover)
      if [[ ! -e $T/started-${FUNCNAME[1]} ]]; then printf "%s\n" "$v" >"$T/started-${FUNCNAME[1]}"; fi
      ;;
    esac
    printf "%s" "$v"
  }'
# BOUND_NOW: shell text for move_direct, with START_TRACE. After the first poll of step 5.8 that
# did not find postconditions 1-4 holding has returned, the wrapper writes "<the bound that poll
# used> <deadline>" to $T/cut-in. In step 5.9 it appends the limit each read of move_haproxy
# receives to $T/hap-read-limits, and when the first poll that did not finish ends, it writes the
# bound that poll passes to hap_poll_end to $T/hap-poll-arg and "<the last read's limit>
# <deadline>" to $T/cut-in. Only then does it move the step's bound to the current
# second ($T/bound): it sets the "bound" of move_endpoint_wait or move_haproxy, which bash's
# dynamic scope makes visible here. So the poll the test needs always runs under the logged bound,
# and the bound has passed when the step next looks at the clock.
# shellcheck disable=SC2016 # shell text that runs in the sourced script
BOUND_NOW=$START_TRACE'
  eval "real_$(declare -f post_reads)"
  post_reads() {
    real_post_reads "$@"
    if [[ ${FUNCNAME[1]} == move_endpoint_wait && $P_STATUS != ok && ! -e $T/bound ]]; then
      printf "%s %s\n" "$1" "$DBSW_DEADLINE_AT" >"$T/cut-in"
      bound=$(epoch)
      printf "%s\n" "$bound" >"$T/bound"
    fi
  }
  eval "real_$(declare -f read_cmd)"
  read_cmd() {
    if [[ ${FUNCNAME[2]:-} == move_haproxy && ! -e $T/bound ]]; then printf "%s\n" "$1" >>"$T/hap-read-limits"; fi
    real_read_cmd "$@"
  }
  eval "real_$(declare -f hap_poll_end)"
  hap_poll_end() {
    if [[ ! -e $T/bound ]]; then
      printf "%s\n" "$1" >"$T/hap-poll-arg"
      printf "%s %s\n" "$(tail -n 1 "$T/hap-read-limits" 2>/dev/null)" "$DBSW_DEADLINE_AT" >"$T/cut-in"
      bound=$(epoch)
      printf "%s\n" "$bound" >"$T/bound"
      set -- "$bound" "${@:2}"
    fi
    real_hap_poll_end "$@"
  }'
# move_cut PATTERN STAGE: shell text for move_direct, with START_TRACE and CUT_RUN. When the first
# run_bounded call whose arguments hold PATTERN starts in STAGE, the wrapper writes "<the limit it
# received> <deadline>" to $T/cut-in. Only then does it move the step's bound and the limit of
# read_attempts 1 s ahead ($T/bound), through bash's dynamic scope, and run the command with
# cut_run: a 60 s real timeout, and a watcher that sends SIGALRM to the stub's timeout process
# once the command has stalled and the clock has reached the new limit. The command's status goes
# to $T/cut-rc.
move_cut() {
  # shellcheck disable=SC2016 # shell text that runs in the sourced script
  printf '%s' "$START_TRACE$CUT_RUN"'
  run_bounded() {
    if [[ ! -e $T/cut-in && " ${*:4} " == *" '"$1"' "* && $(cat "$T/k/stage" 2>/dev/null) == '"$2"' ]]; then
      printf "%s %s\n" "$1" "$DBSW_DEADLINE_AT" >"$T/cut-in"
      limit=$(($(epoch) + 1))
      bound=$limit
      printf "%s\n" "$limit" >"$T/bound"
      cut_run "$limit" "${@:2}"
      printf "%s\n" "$RUN_RC" >"$T/cut-rc"
      return 0
    fi
    real_run_bounded "$@"
  }'
}

# run_past_bound STEP: mysql-move "$W" through move_direct "$BOUND_NOW", with a 300 s budget for
# STEP (endpoint or haproxy).
run_past_bound() {
  case $1 in
  endpoint) export DBSW_ENDPOINT_WAIT=300 ;;
  haproxy) export DBSW_HAPROXY_WAIT=300 ;;
  esac
  move_direct "$BOUND_NOW"
}
# moved_bound_checks NAME STEP FUNCTION BUDGET: the logged STEP bound is FUNCTION's start plus
# BUDGET; the poll or read the wrapper measured got that bound, and it comes before the deadline;
# the call ended at or after the bound the wrapper set.
moved_bound_checks() {
  local b s got='' dl='' nb
  b=$(step_bound "$2")
  s=$(cat "$T/started-$3" 2>/dev/null)
  chk "$1: the $2 bound_at is the start ${s:-none} plus $4" "$((${s:-0} + $4))" "${b:-none}"
  { read -r got dl <"$T/cut-in"; } 2>/dev/null || true
  chk "$1: the measured poll or read got the logged $2 bound" "${b:-none}" "${got:-missing}"
  chk_true "$1: the bound ${b:-none} comes before the deadline ${dl:-none}" test "${b:-0}" -lt "${dl:-0}"
  nb=$(cat "$T/bound" 2>/dev/null)
  chk_true "$1: ended at or after the bound ${nb:-none} the wrapper set" test -n "$nb" -a "$END_US" -ge $((${nb:-0} * 1000000))
}
# expect_endpoint_stop NAME POSTCONDITION: one poll of step 5.8 failed on POSTCONDITION, then the
# bound ended.
expect_endpoint_stop() {
  expect_post_stop "$1" endpoint main-mysql-mysql-0 main-mysql-mysql-1 1 0
  chk "$1: one wait, on postcondition $2" "1 1" "$(waits endpoint) $(waits endpoint "poll 1: postcondition $2: ")"
  chk_true "$1: the stop names the bound and postcondition $2" grep -qF "the endpoint bound ended; last poll: postcondition $2: " "$T/out"
  moved_bound_checks "$1" endpoint move_endpoint_wait 300
}

t_post_old_disconnected() {
  move_env
  trace_on
  st_sql taken 0 "" io=CONNECTING
  run_past_bound endpoint
  expect_endpoint_stop "post_old_disconnected" 3
}

t_post_old_wrong_source() {
  move_env
  trace_on
  st_sql taken 0 "" src=main-mysql-mysql-2.main-mysql-mysql.databases
  run_past_bound endpoint
  expect_endpoint_stop "post_old_wrong_source" 3
}

t_new_master_read_only() {
  move_env
  trace_on
  st_sql taken 1 "" ro=1 sro=1
  run_past_bound endpoint
  expect_endpoint_stop "new_master_read_only" 2
}

t_takeover_lands_wrong() {
  move_env
  trace_on
  st_cp taken orc-master "" orc-master.txt
  run_past_bound endpoint
  expect_endpoint_stop "takeover_lands_wrong" 1
}

t_post_two_writers() {
  move_env
  trace_on
  st_sql taken 0 "" ro=0 sro=0
  run_sw mysql-move "$W"
  expect_post_stop "post_two_writers" endpoint main-mysql-mysql-0 main-mysql-mysql-1 1 0
  chk_true "post_two_writers: the reason names both writers" grep -q 'poll 1: both MySQL servers are writable"$' "$T/out"
  chk "post_two_writers: one poll: two SQL reads after the takeover" 2 "$(count_post '^kubectl -n databases exec main-mysql-mysql-[01] ')"
  chk "post_two_writers: no other read after the takeover" 0 "$(count_post '^kubectl .*(which-cluster-master|endpointslices|get pods)')"
  chk "post_two_writers: no wait" 0 "$(waits endpoint)"
}

t_primary_service_lags() {
  move_env
  st_cp taken endpointslices 1 endpointslices.json
  st_cp taken endpointslices 2 endpointslices.json
  run_sw mysql-move "$W"
  expect_moved "primary_service_lags"
  chk "primary_service_lags: two waits on postcondition 4" 2 "$(waits endpoint 'poll [12]: postcondition 4: ')"
  chk "primary_service_lags: three polls, then the final check" 4 "$(count_post '^kubectl -n databases get endpointslices ')"
  move_env
  trace_on
  st_cp taken endpointslices "" endpointslices.json
  run_past_bound endpoint
  expect_endpoint_stop "primary_service_lags: past the bound" 4
}

t_state_changes_during_second_replacement() {
  move_env
  trace_on
  st_sql del2 0 "" ro=0 sro=0
  run_sw mysql-move "$W"
  expect_post_stop "state_changes_during_second_replacement" final-check main-mysql-mysql-0 main-mysql-mysql-1 1 2
  chk_true "state_changes_during_second_replacement: the reason names both writers" grep -q 'reason="both MySQL servers are writable"$' "$T/out"
  chk "state_changes_during_second_replacement: the results file is empty" 0 "$(wc -c <"$(results_file)" | tr -d ' ')"
}

t_read_fails_during_endpoint_poll() {
  local i
  move_env
  for i in 1 2 3; do printf '1\n' >"$(st_fx taken orc-master "$i").rc"; done
  run_sw mysql-move "$W"
  expect_moved "read_fails_during_endpoint_poll"
  chk "read_fails_during_endpoint_poll: three failed attempts" 3 \
    "$(count 'note="attempt [123] of the orchestrator master from main-mysql-orc-1 started_at=[0-9]+ failed: status 1"' "$T/log/runs/run-A.log")"
  chk "read_fails_during_endpoint_poll: poll 1 waits on the failed read" 1 "$(waits endpoint 'poll 1: cannot read the orchestrator master from main-mysql-orc-1;')"
  chk "read_fails_during_endpoint_poll: poll 1 stops at the failed read; poll 2 and the final check read the EndpointSlices" 2 "$(count_post '^kubectl -n databases get endpointslices ')"
}

# dl_wrap: shell text for move_direct, with CUT_RUN. Each limit of a pod-list attempt in stage
# del1 goes to $T/dl-limit, each limit move_pause computes the time left to goes to $T/mp-limit,
# and a "READ-DEADLINE" line goes to the stub log when a read returns deadline. At the fourth
# pod-list attempt in del1, which stalls, the wrapper records its limit first. Only then does it
# move the overall deadline and that attempt's limit 1 s ahead ($T/dl-moved) and run the attempt
# with cut_run, whose watcher ends it once it has stalled and the clock has reached the deadline.
dl_wrap() {
  # shellcheck disable=SC2016 # shell text that runs in the sourced script
  printf '%s' "$CUT_RUN"'
  eval "real_$(declare -f read_cmd)"
  eval "real_$(declare -f usec_left)"
  usec_left() {
    if [[ ${FUNCNAME[1]} == move_pause ]]; then printf "%s\n" "$1" >>"$T/mp-limit"; fi
    real_usec_left "$1"
  }
  run_bounded() {
    if [[ " $* " != *" get pods "* || $(cat "$T/k/stage" 2>/dev/null) != del1 ]]; then
      real_run_bounded "$@"
      return 0
    fi
    printf "%s\n" "$1" >>"$T/dl-limit"
    DL_N=$((${DL_N:-0} + 1))
    if ((DL_N == 4)); then
      DBSW_DEADLINE_AT=$(($(epoch) + 1))
      limit=$DBSW_DEADLINE_AT
      printf "%s\n" "$DBSW_DEADLINE_AT" >"$T/dl-moved"
      cut_run "$limit" "${@:2}"
      return 0
    fi
    real_run_bounded "$@"
  }
  read_cmd() {
    real_read_cmd "$@"
    if [[ $READ_RESULT == deadline ]]; then printf "READ-DEADLINE %s\n" "${*:4}" >>"$STUB_LOG"; fi
  }'
}

# The deadline comes well before the HAProxy bound. Poll 1 of step 9.3 fails
# all three attempts; the pause before poll 2 runs to the deadline, not the bound; the read of
# poll 2 stalls until the deadline, which the wrapper moves to 1 s ahead once that read starts.
t_deadline_during_haproxy_wait() {
  local dl hb dm i
  move_env
  trace_on
  dl=$(($(now) + 1000))
  export DBSW_DEADLINE_AT=$dl DBSW_MOVE_HEADROOM=200 DBSW_HAPROXY_WAIT=3000
  for i in 1 2 3; do printf '1\n' >"$(st_fx del1 pods "$i").rc"; done
  : >"$(st_fx del1 pods 4).stall"
  move_direct "$(dl_wrap)"
  hb=$(step_bound haproxy)
  dm=$(cat "$T/dl-moved" 2>/dev/null)
  expect_post_stop "deadline_during_haproxy_wait" haproxy main-mysql-mysql-0 main-mysql-mysql-1 1 1
  chk_true "deadline_during_haproxy_wait: the reason names the deadline" grep -q 'the overall deadline passed"$' "$T/out"
  chk_true "deadline_during_haproxy_wait: the bound ${hb:-none} is at least 100 s after the moved deadline ${dm:-none}" \
    test -n "$hb" -a -n "$dm" -a $((${hb:-0} - ${dm:-0})) -ge 100
  chk "deadline_during_haproxy_wait: four pod-list attempts, each limited by the deadline, not the bound" "$dl|$dl|$dl|$dl|" "$(tr '\n' '|' <"$T/dl-limit" 2>/dev/null)"
  chk "deadline_during_haproxy_wait: poll 1 failed on the read" 1 "$(waits haproxy 'poll 1 after the delete of main-mysql-haproxy-0: cannot read the pod list;')"
  chk "deadline_during_haproxy_wait: the pause before poll 2 runs to the deadline" "$dl|" "$(tr '\n' '|' <"$T/mp-limit" 2>/dev/null)"
  chk_true "deadline_during_haproxy_wait: the stalled read started" test -e "$T/k/stall.ready"
  chk_true "deadline_during_haproxy_wait: the watcher ended the stalled read" test -e "$T/cut-fired"
  chk "deadline_during_haproxy_wait: the pod-list read returned deadline, then no kubectl call" \
    "kubectl -n databases get pods -o json|READ-DEADLINE -n databases get pods -o json|" \
    "$(grep -E '^(kubectl|READ-DEADLINE)' "$STUB_LOG" | tail -n 2 | tr '\n' '|')"
  chk_true "deadline_during_haproxy_wait: ended at or after the moved deadline" test -n "$dm" -a "$END_US" -ge $((${dm:-0} * 1000000))
  release_stalls
}

t_final_check_orc_invalid() {
  move_env
  trace_on
  printf '{"Code":"ERROR","Message":"unknown cluster"}\n' >"$(st_fx del2 orc-master).out"
  run_sw mysql-move "$W"
  expect_post_stop "final_check_orc_invalid" final-check main-mysql-mysql-0 main-mysql-mysql-1 1 2
  chk_true "final_check_orc_invalid: the reason names the read" grep -q 'reason="cannot read the orchestrator master from main-mysql-orc-1"$' "$T/out"
  chk "final_check_orc_invalid: three attempts in the final check" 3 "$(count 'note="attempt [123] of the orchestrator master from main-mysql-orc-1 started_at=[0-9]+ failed: status 0: invalid reply"' "$T/log/runs/run-A.log")"
}

# expect_haproxy_stop NAME DELETES "WHERE: WHY": one poll of step 5.9 did not finish WHERE, because
# of WHY, then the bound ended.
expect_haproxy_stop() {
  local where=${3%%: *} why=${3#*: }
  expect_post_stop "$1" haproxy main-mysql-mysql-0 main-mysql-mysql-1 1 "$2"
  chk "$1: one wait, poll 1 $where" "1 1" "$(waits haproxy) $(grep -cF " step=haproxy decision=wait reason=\"poll 1 $where: $why" "$T/log/runs/run-A.log")"
  chk_true "$1: the stop names the bound and: $why" grep -qF "the HAProxy bound ended; last poll: $why" "$T/out"
  moved_bound_checks "$1" haproxy move_haproxy 300
  chk "$1: every HAProxy read before the move got the logged bound" "$(step_bound haproxy)" "$(sort -u "$T/hap-read-limits" 2>/dev/null)"
  chk "$1: the wait handler got the logged bound" "$(step_bound haproxy)" "$(cat "$T/hap-poll-arg" 2>/dev/null)"
}

t_haproxy_other_not_ready() {
  move_env
  trace_on
  st_pod taken "" main-mysql-haproxy-1 '(.status.conditions[] | select(.type == "Ready") | .status) = "False"'
  run_past_bound haproxy
  expect_haproxy_stop "haproxy_other_not_ready" 0 \
    "before the delete of main-mysql-haproxy-0: the other HAProxy pod main-mysql-haproxy-1 is not-ready and live"
}

t_haproxy_other_terminating() {
  move_env
  trace_on
  st_pod taken "" main-mysql-haproxy-1 '.metadata.deletionTimestamp = "2026-12-03T10:00:00Z"'
  run_past_bound haproxy
  expect_haproxy_stop "haproxy_other_terminating" 0 \
    "before the delete of main-mysql-haproxy-0: the other HAProxy pod main-mysql-haproxy-1 is ready and deleting"
}

t_haproxy_other_ready_later() {
  move_env
  st_pod taken 1 main-mysql-haproxy-1 '(.status.conditions[] | select(.type == "Ready") | .status) = "False"'
  st_pod taken 2 main-mysql-haproxy-1 '(.status.conditions[] | select(.type == "Ready") | .status) = "False"'
  run_sw mysql-move "$W"
  expect_moved "haproxy_other_ready_later"
  chk "haproxy_other_ready_later: two waits before the first delete" 2 \
    "$(waits haproxy 'poll [12] before the delete of main-mysql-haproxy-0: the other HAProxy pod main-mysql-haproxy-1 is not-ready')"
}

# The pod list of step 9.1 still shows the UID of the snapshot; the API server has a newer one.
t_haproxy_replaced_before_delete() {
  move_env
  trace_on
  st_cp taken pods 1 pods.json
  cp "$DERIVED/pods-del1.json" "$(st_fx taken pods).out"
  run_sw mysql-move "$W"
  expect_post_stop "haproxy_replaced_before_delete" haproxy main-mysql-mysql-0 main-mysql-mysql-1 1 1
  chk "haproxy_replaced_before_delete: the API server refused the delete" \
    "main-mysql-haproxy-0 4862b755-0a2f-4438-a0cc-d6f1adabf763 4e233412-cca3-468b-a78f-d3d0c90ec0b3 conflict" "$(cat "$T/k/deletes.log" 2>/dev/null)"
  chk_true "haproxy_replaced_before_delete: the reason names the delete" \
    grep -q 'reason="the delete of main-mysql-haproxy-0 uid=4862b755-0a2f-4438-a0cc-d6f1adabf763 failed with status 1: ' "$T/out"
}

t_haproxy_new_terminating() {
  move_env
  trace_on
  st_pod del1 "" main-mysql-haproxy-0 '.metadata.deletionTimestamp = "2026-12-03T10:00:00Z"'
  run_past_bound haproxy
  expect_haproxy_stop "haproxy_new_terminating" 1 \
    "after the delete of main-mysql-haproxy-0: the new main-mysql-haproxy-0 uid=4e233412-cca3-468b-a78f-d3d0c90ec0b3 is ready and deleting"
}

t_haproxy_not_ready() {
  move_env
  trace_on
  st_pod del1 "" main-mysql-haproxy-0 '(.status.conditions[] | select(.type == "Ready") | .status) = "False"'
  run_past_bound haproxy
  expect_haproxy_stop "haproxy_not_ready" 1 \
    "after the delete of main-mysql-haproxy-0: the new main-mysql-haproxy-0 uid=4e233412-cca3-468b-a78f-d3d0c90ec0b3 is not-ready and live"
}

t_haproxy_list_wrong() {
  move_env
  trace_on
  st_cp del1 hap0 "" hap0.txt
  run_past_bound haproxy
  expect_haproxy_stop "haproxy_list_wrong" 1 \
    "after the delete of main-mysql-haproxy-0: main-mysql-haproxy-0 mysql-replicas lists 1 server(s) '10-42-1-172'"
}

# main-mysql-haproxy-0 restarted after the snapshot (UID 4e233412-...), and its replacement after
# the delete gets a third UID.
t_haproxy_restarted_before_delete() {
  local u3=5f6a7b8c-0000-4000-8000-000000000003
  move_env
  cp "$DERIVED/pods-del1.json" "$(st_fx taken pods).out"
  st_pod del1 "" main-mysql-haproxy-0 ".metadata.uid = \"$u3\""
  st_pod del2 "" main-mysql-haproxy-0 ".metadata.uid = \"$u3\""
  run_sw mysql-move "$W"
  expect_moved "haproxy_restarted_before_delete"
  chk "haproxy_restarted_before_delete: the delete used the UID of step 9.1" \
    "main-mysql-haproxy-0 4e233412-cca3-468b-a78f-d3d0c90ec0b3 4e233412-cca3-468b-a78f-d3d0c90ec0b3 ok" "$(head -n 1 "$T/k/deletes.log" 2>/dev/null)"
}

t_haproxy_pod_notfound_then_ready() {
  local n i
  for n in 2 5; do
    move_env
    for ((i = 1; i <= n; i++)); do
      st_jq del1 pods "$i" 'del(.items[] | select(.metadata.name == "main-mysql-haproxy-0"))'
    done
    run_sw mysql-move "$W"
    expect_moved "haproxy_pod_notfound_then_ready: absent for $n polls"
    chk "haproxy_pod_notfound_then_ready: absent for $n polls, $n waits" "$n" \
      "$(waits haproxy 'poll [0-9]+ after the delete of main-mysql-haproxy-0: main-mysql-haproxy-0 is not in the pod list yet')"
  done
  # A Ready pod with the deleted UID never counts.
  move_env
  st_cp del1 pods 1 pods.json
  st_cp del1 pods 2 pods.json
  run_sw mysql-move "$W"
  expect_moved "haproxy_pod_notfound_then_ready: the old UID for 2 polls"
  chk "haproxy_pod_notfound_then_ready: the old UID, 2 waits" 2 \
    "$(waits haproxy 'poll [12] after the delete of main-mysql-haproxy-0: main-mysql-haproxy-0 still has the deleted UID 4862b755-0a2f-4438-a0cc-d6f1adabf763')"
}

# The EndpointSlice read never returns and ignores SIGTERM. The watcher's SIGALRM makes timeout
# send SIGTERM, and -k 5 then sends SIGKILL.
t_hung_kubectl_after_marker() {
  local got
  move_env
  trace_on
  export DBSW_ENDPOINT_WAIT=300
  printf 'ignore-term\n' >"$(st_fx taken endpointslices 1).stall"
  move_direct "$(move_cut 'get endpointslices' taken)"
  expect_post_stop "hung_kubectl_after_marker" endpoint main-mysql-mysql-0 main-mysql-mysql-1 1 0
  moved_bound_checks "hung_kubectl_after_marker" endpoint move_endpoint_wait 300
  chk_true "hung_kubectl_after_marker: the read stalled" test -e "$T/k/stall.ready"
  chk_true "hung_kubectl_after_marker: the watcher ended the stalled read" test -e "$T/cut-fired"
  chk_true "hung_kubectl_after_marker: the stalled read is dead before the release" gone_pid "$(pids_of cmd | tail -n 1)"
  got=$(count '^timeout --foreground -k 5 [0-9.]+ kubectl -n databases get endpointslices ' "$STUB_LOG")
  chk "hung_kubectl_after_marker: the read ran under timeout -k 5" 1 "$got"
  chk "hung_kubectl_after_marker: SIGTERM was ignored, so SIGKILL ended the read (137)" 137 "$(cat "$T/cut-rc" 2>/dev/null)"
  chk_true "hung_kubectl_after_marker: the log names the bound" grep -q 'note="the EndpointSlices of main-mysql-mysql-primary: stopped at the step bound"' "$T/log/runs/run-A.log"
  chk_true "hung_kubectl_after_marker: the result names the bound" grep -q 'ended during poll 1 (cannot read the EndpointSlices' "$T/out"
  release_stalls
}

# 600 s left overall and a 180 s HAProxy bound: run_bounded gets the bound as the limit of the
# stalled pod-list read of step 9.1. Later pod-list calls answer, so a read whose limit is the
# deadline would go on to a second attempt.
t_step_bound_shorter_than_deadline() {
  move_env
  trace_on
  export DBSW_DEADLINE_AT=$(($(now) + 600)) DBSW_HAPROXY_WAIT=180
  : >"$(st_fx taken pods 1).stall"
  move_direct "$(move_cut 'get pods' taken)"
  expect_post_stop "step_bound_shorter_than_deadline" haproxy main-mysql-mysql-0 main-mysql-mysql-1 1 0
  moved_bound_checks "step_bound_shorter_than_deadline" haproxy move_haproxy 180
  chk_true "step_bound_shorter_than_deadline: the read stalled" test -e "$T/k/stall.ready"
  chk_true "step_bound_shorter_than_deadline: the watcher ended the stalled read" test -e "$T/cut-fired"
  chk_true "step_bound_shorter_than_deadline: the stalled read is dead before the release" gone_pid "$(pids_of cmd | tail -n 1)"
  chk "step_bound_shorter_than_deadline: the timeout ended the read (124)" 124 "$(cat "$T/cut-rc" 2>/dev/null)"
  chk_true "step_bound_shorter_than_deadline: the result names the bound" grep -q 'reason="the HAProxy bound of 180s ended during poll 1 before the delete of main-mysql-haproxy-0' "$T/out"
  release_stalls
}

# Postcondition 4: exactly one IPv4 endpoint, the new master's IP and name, ready. Each case edits
# endpointslices-refreshed.json for the whole of step 5.8.
t_endpoint_slice_rule() {
  local name prog
  move_env
  st_jq taken endpointslices "" '.items += [.items[0] | .metadata.name = "main-mysql-mysql-primary-v6" | .addressType = "IPv6"
    | .endpoints[0].addresses = ["fd00:10:42:1::ac"] | .endpoints[0].conditions.ready = false]'
  run_sw mysql-move "$W"
  expect_moved "endpoint_slice_rule: an IPv6 slice is ignored"
  while IFS='|' read -r name prog; do
    move_env
    trace_on
    st_jq taken endpointslices "" "$prog"
    run_past_bound endpoint
    expect_endpoint_stop "endpoint_slice_rule: $name" 4
  done <<'CASES'
not ready|.items[0].endpoints[0].conditions.ready = false
two IPv4 endpoints|.items[0].endpoints += [.items[0].endpoints[0] | .addresses = ["10.42.2.103"] | .targetRef.name = "main-mysql-mysql-0"]
a wrong targetRef.name|.items[0].endpoints[0].targetRef.name = "main-mysql-mysql-0"
the old master's IP|.items[0].endpoints[0].addresses = ["10.42.2.103"]
no endpoint|.items[0].endpoints = []
CASES
}

# ---------------------------------------------------------------- unplanned exit (Task 1 step 5.5)

# kill_on SIG WHEN: the stub kubectl and flock run $T/kill.sh after the trace (if trace_on ran).
# The first time WHEN holds, it sends SIG to the script: the topmost ancestor whose command line
# holds /files/db-switchover.sh, because the script's subshells share its command line. WHEN is
# "marker" (this run's marker exists), "moved" (the results file holds a moved line) or a stage
# name, "downtime" (this run's marker exists and the metric says 1: the stub call after step 5.6 is
# the downtime request), "takeover" (the stub has counted the downtime request: the next call is the
# takeover) or "any" (only a wrapper calls it, at its own event; the stubs do not). At that moment it records the marker's cksum ($T/kill-sum), the names in $T/tmp
# ($T/kill-tmp), and the PID and command line of the nearest ancestor that is a stub ($T/kill-stub,
# $T/kill-stub-cmd), and writes "KILL <sig> <pid>" to the stub log.
kill_on() {
  cat >"$T/kill.sh" <<EOT
[ -e '$T/kill-sent' ] && exit 0
case '$2' in
marker) [ -f '$MARK/$NM_RUN_ID' ] || exit 0 ;;
downtime) [ -f '$MARK/$NM_RUN_ID' ] && grep -q '_stop_active 1$' '$METRIC' 2>/dev/null || exit 0 ;;
takeover) [ -e '$T/k/orc-downtime.count' ] || exit 0 ;;
any) ;;
moved) grep -q '^result=moved ' '$T/log/results/$NM_RUN_ID.log' 2>/dev/null || exit 0 ;;
*) [ "\$(cat '$T/k/stage' 2>/dev/null)" = '$2' ] || exit 0 ;;
esac
p=\$PPID
top=
while [ -n "\$p" ] && [ "\$p" -gt 1 ]; do
  case \$(ps -o command= -p "\$p" 2>/dev/null) in
  */files/db-switchover.sh*) top=\$p ;;
  *) [ -n "\$top" ] && break ;;
  esac
  p=\$(ps -o ppid= -p "\$p" 2>/dev/null | tr -d ' ')
done
[ -n "\$top" ] || exit 0
: >'$T/kill-sent'
ls -A '$T/tmp' >'$T/kill-tmp' 2>/dev/null
if [ -f '$MARK/$NM_RUN_ID' ]; then cksum <'$MARK/$NM_RUN_ID' | tr -s ' ' '-' >'$T/kill-sum'; fi
s=\$PPID
while [ -n "\$s" ] && [ "\$s" -gt 1 ]; do
  case \$(ps -o command= -p "\$s" 2>/dev/null) in */stubs/*) break ;; esac
  s=\$(ps -o ppid= -p "\$s" 2>/dev/null | tr -d ' ')
done
echo "\$s" >'$T/kill-stub'
ps -o command= -p "\$s" >'$T/kill-stub-cmd' 2>/dev/null
echo "KILL $1 \$top"
kill -s $1 "\$top"
EOT
  if [[ $2 != any ]]; then export STUB_TRACE="${STUB_TRACE:+$STUB_TRACE; }sh '$T/kill.sh'"; fi
}
# wd_wrap [hook]: a mktemp on $T/xbin makes the script's work directory under $T/tmp, so a test can
# see it. BSD mktemp -d ignores TMPDIR. With "hook", the temp file of write_marker (a template
# under the marker directory) first runs the kill_on hook.
wd_wrap() {
  local pre=''
  mkdir -p "$T/xbin" "$T/tmp"
  if [[ ${1:-} == hook ]]; then pre="case \"\$*\" in */.tmp-*) sh '$T/kill.sh' >>'$STUB_LOG' ;; esac"; fi
  # shellcheck disable=SC2016 # shell text for the wrapper
  printf '#!/bin/sh\n%s\nif [ "$#" = 1 ] && [ "$1" = -d ]; then exec %s -d %s; fi\nexec %s "$@"\n' \
    "$pre" "$(command -v mktemp)" "'$T/tmp/wd.XXXXXX'" "$(command -v mktemp)" >"$T/xbin/mktemp"
  chmod +x "$T/xbin/mktemp"
}
# post_wrap NAME TEST: $T/xbin/NAME runs the real NAME; then, if it exited 0 and the shell TEST on
# its arguments holds, it runs the kill_on hook. It exits with the real command's status.
post_wrap() {
  mkdir -p "$T/xbin"
  # shellcheck disable=SC2016 # shell text for the wrapper
  printf '#!/bin/sh\n%s "$@"\nrc=$?\nif [ "$rc" = 0 ] && %s; then sh %s >>%s; fi\nexit "$rc"\n' \
    "$(command -v "$1")" "$2" "'$T/kill.sh'" "'$STUB_LOG'" >"$T/xbin/$1"
  chmod +x "$T/xbin/$1"
}
# pre_wrap NAME TEST: $T/xbin/NAME runs the kill_on hook if the shell TEST on its arguments holds,
# then becomes the real NAME.
pre_wrap() {
  mkdir -p "$T/xbin"
  # shellcheck disable=SC2016 # shell text for the wrapper
  printf '#!/bin/sh\nif %s; then sh %s >>%s; fi\nexec %s "$@"\n' \
    "$2" "'$T/kill.sh'" "'$STUB_LOG'" "$(command -v "$1")" >"$T/xbin/$1"
  chmod +x "$T/xbin/$1"
}
# sig_wrap: $T/sw runs the script with INT, HUP and TERM at their defaults. A shell without job
# control starts a background job with SIGINT ignored, and bash cannot trap a signal that was
# ignored when it started, so a harness run in the background would leave SIGINT ignored.
sig_wrap() {
  # shellcheck disable=SC2016 # shell and Perl text for the wrapper
  printf '#!/bin/sh\nexec %s -e %s %s "$@"\n' "$REAL_PERL" \
    "'\$SIG{\$_} = \"DEFAULT\" for qw(INT HUP TERM); exec { \$ARGV[0] } @ARGV or exit 127'" "'$SCRIPT'" >"$T/sw"
  chmod +x "$T/sw"
}
# sig_direct SH: move_direct SH for a test that signals the call with HUP or INT. move_direct's
# subshell keeps the signals the harness ignored at its start (SIGHUP under nohup), so the call
# runs the same steps in a new bash that $T/sw starts with INT, HUP and TERM at their defaults.
sig_direct() {
  # shellcheck disable=SC2016 # shell text for the new bash
  printf '#!%s\nT=%q\n. %q\neval "$1"\nmain mysql-move %q\n' "$BASH" "$T" "$SCRIPT" "$W" >"$T/direct"
  chmod +x "$T/direct"
  SCRIPT="$T/direct" sig_wrap
  FS_BEFORE=$(fs_state)
  run_watched "$T/sw" "$1"
  END_US=$RUN_END_US
}
# after_kill: the stub calls logged after the KILL line.
after_kill() { awk 'f && /^(kubectl|flock) / { n++ } /^KILL / { f = 1 } END { print n + 0 }' "$STUB_LOG"; }
# changes_after_kill: takeover and delete calls that start after the stub call that sent the
# signal. Reads may still run until the next checkpoint; a change may not.
changes_after_kill() {
  awk 'k == 2 && /^kubectl (delete |.*graceful-master-takeover-auto)/ { n++ }
    k == 1 && /^(kubectl|flock) / { k = 2 } /^KILL / { k = 1 } END { print n + 0 }' "$STUB_LOG"
}
# expect_unplanned NAME STEP TO REASON METRIC: exit 20 with one stop line, unplanned-exit at STEP,
# from= the old writer, to= TO; the results file holds that line; the marker kept; the metric
# METRIC; the work directory, which existed when the signal came, is gone.
expect_unplanned() {
  expect_result "$1" 20 stop unplanned-exit
  chk "$1: step, from= and to=" "$2 main-mysql-mysql-0 $3" "$(field step) $(field from) $(field to)"
  chk_true "$1: the reason: $4" grep -qF "reason=\"$4\"" "$T/out"
  chk_true "$1: the results file holds the stdout bytes" cmp -s "$T/out" "$(results_file)"
  chk_true "$1: the marker is kept" test -f "$MARK/$NM_RUN_ID"
  chk_true "$1: the work directory existed" test -s "$T/kill-tmp"
  chk "$1: the work directory is gone" "" "$(ls -A "$T/tmp" 2>/dev/null)"
  chk "$1: metric $5" "$5" "$(metric active)"
  chk_true "$1: the log names the stop" grep -qF " step=$2 decision=stop reason=\"unplanned-exit: $4\"" "$T/log/runs/run-A.log"
}

# A stub call after the marker write sends the signal; the handler records it, and the call ends
# at the next checkpoint. "marker" is the metric lock of step 5.6: the publication completes
# (metric 1) and the step-5.6 checkpoint acts. "downtime" is the downtime request: it completes, and
# the checkpoint before the takeover acts. "takeover" is the takeover itself, which returns 0
# with a valid reply, so to= names the new master. "taken" is the first read of step 5.8: that
# poll succeeds, so the checkpoint at the first HAProxy poll acts. "del1" and "del2" are the first
# pod-list read after each HAProxy delete; after del2 the next checkpoint is the final check's.
t_unplanned_exit_after_marker() {
  local sig when step to dels met name
  while read -r sig when step to dels met; do
    name="unplanned_exit_after_marker: SIG$sig at $when"
    [[ $to == - ]] && to=''
    move_env
    trace_on
    wd_wrap
    sig_wrap
    kill_on "$sig" "$when"
    PATH="$T/xbin:$PATH" SCRIPT="$T/sw" run_sw mysql-move "$W"
    expect_unplanned "$name" "$step" "$to" "the call received SIG$sig" "$met"
    chk "$name: the marker is unchanged since the signal" "$(cat "$T/kill-sum" 2>/dev/null || echo none)" "$(marker_sum)"
    chk "$name: no takeover or delete call after the one that sent the signal" 0 "$(changes_after_kill)"
    chk "$name: takeover and delete calls" "$((${#to} > 0)) $dels" "$(takeover_calls) $(delete_calls)"
  done <<'CASES'
TERM marker move-metric - 0 1
TERM downtime takeover - 0 1
TERM takeover takeover main-mysql-mysql-1 0 1
TERM taken haproxy main-mysql-mysql-1 0 1
INT del1 haproxy main-mysql-mysql-1 1 1
HUP del2 final-check main-mysql-mysql-1 2 1
CASES
}

# move_pause runs sleep with no status check, so a failing sleep ends the call through set -e.
# Poll 1 of step 5.8 sees the old master in the EndpointSlice, so the pause after it sleeps; the
# sleep on $T/xbin fails once this run's marker exists.
t_unplanned_exit_on_abort() {
  move_env
  trace_on
  wd_wrap
  st_cp taken endpointslices 1 endpointslices.json
  # shellcheck disable=SC2016 # shell text for the wrapper
  printf '#!/bin/sh\nif [ -f %s ]; then ls -A %s >%s; exit 1; fi\nexec %s "$@"\n' "'$MARK/$NM_RUN_ID'" \
    "'$T/tmp'" "'$T/kill-tmp'" "$(command -v sleep)" >"$T/xbin/sleep"
  chmod +x "$T/xbin/sleep"
  PATH="$T/xbin:$PATH" run_sw mysql-move "$W"
  expect_unplanned "unplanned_exit_on_abort" endpoint main-mysql-mysql-1 "the call exited with status 1 outside its result line" 1
  chk "unplanned_exit_on_abort: one poll of step 5.8 before the pause" 1 "$(waits endpoint 'poll 1: postcondition 4: ')"
}

# fin_sig WHERE [FUNCTION COMMAND]: shell text for move_direct. A DEBUG trap (functrace, so it runs
# inside FUNCTION, default finish) sends SIGTERM to the call once, before the first command of
# FUNCTION that starts with COMMAND (default printf) ("before"), or before the command after it
# ("after"). $T/fin-sig records that it fired.
fin_sig() {
  # shellcheck disable=SC2016 # shell text for move_direct
  printf '%s' 'set -o functrace
  FS_WHERE='"$1"' FS_FN='"${2:-finish}"' FS_CMD="'"${3:-printf}"'" FS_SEEN=0
  trap '"'"'if [[ ${FUNCNAME[0]:-} == "$FS_FN" && ! -e $T/fin-sig ]]; then
      if [[ $FS_WHERE == before && $BASH_COMMAND == "$FS_CMD"* ]] || ((FS_SEEN)); then
        : >"$T/fin-sig"
        kill -TERM "$BASHPID"
      elif [[ $BASH_COMMAND == "$FS_CMD"* ]]; then
        FS_SEEN=1
      fi
    fi'"'"' DEBUG'
}

# sw_debug: the DEBUG trap of t_signal_sweep (set -o functrace). It numbers the simple commands
# that the call's own shell runs from the first command of move_marker on. Subshells and command
# substitutions are not numbered, so a number names the same command in every run of one path.
# SW_MODE base logs each command (number, function stack, first word) to $SWB/cmds, and to
# $SWB/base each checkpoint decision (the test in sig_check: number, MV_STEP, stub-log length,
# caller), the command after it, and the number of the command that sets the TERM trap; and to
# $SWB/state the guard's inputs before each command (sab_want).
# SW_MODE kill appends "KILL N FUNCTION WORD" to the stub log and sends SIGTERM to the call
# before command N.
sw_debug() {
  if [[ $BASHPID != "$SW_TOP" ]]; then return 0; fi
  if [[ -n ${SW_RMOWN:-} && ${FUNCNAME[1]:-} == move_cleanup && $BASH_COMMAND == list_markers ]]; then
    rm -f "$MARK/$NM_RUN_ID"
  fi
  if ((! SW_ON)); then
    if [[ ${FUNCNAME[1]:-} != move_marker ]]; then return 0; fi
    SW_ON=1
  fi
  SWP_N=$((SWP_N + 1))
  local word=${BASH_COMMAND%% *} lines=() mk rec
  word=${word//[[:space:]]/_}
  if [[ $SW_MODE == kill || $SW_MODE == abort ]]; then
    if ((SWP_N == SW_AT)); then
      printf 'KILL %s %s %s\n' "$SWP_N" "${FUNCNAME[1]:-main}" "$word" >>"$STUB_LOG"
      if [[ $SW_MODE == abort ]]; then
        printf '%s\t%s\n' "$SWP_N" "${BASH_COMMAND//$'\n'/ }" >"$T/kill.text"
        exit 3
      fi
      kill -TERM "$BASHPID"
    fi
    return 0
  fi
  printf '%s %s %s\n' "$SWP_N" "${FUNCNAME[*]:1}" "$word" >>"$SWB/cmds"
  printf '%s\t%s\n' "$SWP_N" "${BASH_COMMAND//$'\n'/ }" >>"$SWB/text"
  # The guard's inputs before command N. An abort at N sees them unchanged, because it exits
  # before N runs. The marker test is a builtin, so the hook forks nothing.
  mk="${DBSW_STATE_DIR:-}/db-switchover-stop/${NM_RUN_ID:-}"
  if [[ -e $mk || -L $mk ]]; then mk=present; else mk=absent; fi
  rec=0
  if [[ -n ${RECORDED_LINE:-} ]]; then rec=1; fi
  printf '%s %s %s %s %s %s %s %s\n' "$SWP_N" "${MOVE_GUARDED:-0}" "${PLANNED_EXIT:-0}" "${MV_PHASE:--}" "$rec" \
    "${RECORDED_APPEND_STARTED:-0}" "${PUB_DONE_AFTER:-0}" "$mk" >>"$SWB/state"
  # shellcheck disable=SC2016 # the text of the command, not an expansion
  if [[ ${FUNCNAME[1]:-} == sig_check && $BASH_COMMAND == '[[ -n $SIG_PENDING ]]' ]]; then
    mapfile -t lines <"$STUB_LOG"
    printf 'C %s %s %s %s\n' "$SWP_N" "$MV_STEP" "${#lines[@]}" "${FUNCNAME[2]}" >>"$SWB/base"
    SW_AFTER=1
  elif ((SW_AFTER)) && [[ ${FUNCNAME[1]:-} != sig_check ]]; then
    SW_AFTER=0
    printf 'A %s %s\n' "${FUNCNAME[1]:-main}" "$word" >>"$SWB/base"
  fi
  if [[ $BASH_COMMAND == "trap 'on_signal TERM' TERM" ]]; then printf 'T %s\n' "$SWP_N" >>"$SWB/base"; fi
}
# sw_trap MODE [N]: shell text for move_direct that sets sw_debug as the DEBUG trap.
sw_trap() {
  # shellcheck disable=SC2016 # shell text for move_direct
  printf 'set -o functrace; SW_TOP=$BASHPID SW_ON=0 SWP_N=0 SW_AFTER=0 SW_MODE=%s SW_AT=%s; trap sw_debug DEBUG' \
    "$1" "${2:-0}"
}

# sw_setup PATH: the environment of one sweep path. moved: the default move. rollback: the
# step-5.6 publication fails, so the call removes its marker and ends 10. row5: another run's
# marker is a directory that rm cannot remove, so the call ends 20 marker-not-removed through
# finish_recorded.
# Command numbers must not depend on the clock or on the listing order. publish_metric's oldest-
# mtime loop assigns `since` only for an entry older than the first, and c_sort_names shifts
# names in proportion to their disorder. So run-B's mtime is pinned to SW_OLD (2001), older than
# any marker the call writes, and a find wrapper (sw_sorted_find) returns the listing in C order.
sw_setup() {
  move_env
  # The production bounds (deadline now+600, catch-up 300 s, takeover 60 s, endpoint 30 s, HAProxy
  # 180 s) let a loaded machine cut a poll: a cut catch-up poll ends the base run 10, and a cut
  # step poll ends it 20 before step 5.11. No check reads them.
  export DBSW_DEADLINE_AT=$(($(now) + 7200)) DBSW_CATCHUP_WAIT=3600 DBSW_TAKEOVER_WAIT=3600 \
    DBSW_ENDPOINT_WAIT=3600 DBSW_HAPROXY_WAIT=3600
  case $1 in
  rollback)
    write_metric 0 0
    metric_fails_once_marked
    ;;
  row5)
    mkdir "$MARK/run-B"
    set_mtime "$SW_OLD" "$MARK/run-B"
    ;;
  h3)
    touch "$MARK/run-B"
    set_mtime "$SW_OLD" "$MARK/run-B"
    lookup_fails_after_rm "$MARK/run-B"
    ;;
  esac
  SW_XPATH='' SW_RMOWN=''
  if [[ $1 == h3 ]]; then SW_XPATH="$T/xbin:" SW_RMOWN=1; fi
  sw_sorted_find
  SW_XPATH="$T/swfind:$SW_XPATH"
  if [[ -n ${SW_ABORT:-} ]]; then
    trace_on
    # An rm wrapper logs each rm of a stop marker, then runs the next rm (h3's wrapper, if any).
    mkdir -p "$T/rmlog"
    # shellcheck disable=SC2016 # shell text for the wrapper
    printf '#!/bin/sh\nfor a; do last=$a; done\ncase $last in %s/*) echo "rm-marker $last" >>"$STUB_LOG" ;; esac\nexec %s "$@"\n' \
      "'$MARK'" "$(if [[ -x $T/xbin/rm ]]; then echo "'$T/xbin/rm'"; else command -v rm; fi)" >"$T/rmlog/rm"
    chmod +x "$T/rmlog/rm"
    SW_XPATH="$T/rmlog:$SW_XPATH"
  fi
}
SW_OLD=1000000000
# sw_sorted_find: a find on $T/swfind returns the marker listing (the script's only `find -H`) with
# its NUL-ended paths in C order, and appends the names it returned to $T/swfind/listing as a line
# "a|b|".
sw_sorted_find() {
  mkdir -p "$T/swfind"
  # shellcheck disable=SC2016 # shell and Perl text for the wrapper
  printf '#!/bin/sh\nif [ "$1" != -H ]; then exec %s "$@"; fi\n%s "$@" >%s || exit $?\nexec %s -0 -e %s %s <%s\n' \
    "$(command -v find)" "$(command -v find)" "'$T/swfind/out'" "$REAL_PERL" \
    "'my @n = sort <STDIN>; print @n; open(my \$f, \">>\", \$ARGV[0]) or exit 1; print \$f map({ my \$x = \$_; chop \$x; \$x =~ s{.*/}{}; \"\$x|\" } @n), \"\\n\";'" \
    "'$T/swfind/listing'" "'$T/swfind/out'" >"$T/swfind/find"
  chmod +x "$T/swfind/find"
}
# sw_since SWEEP PATH: the base run of PATH assigns `since` in publish_metric's oldest-mtime loop
# as often as the pinned fixture makes it: once in each publication that lists run-A, then run-B.
sw_since() {
  local want
  case $2 in moved | rollback) want=0 ;; row5) want=2 ;; h3) want=1 ;; esac
  chk "$1: $2 path, the base run's since assignments" "$want" "$(grep -c $'\tsince=\\$mt$' "$SWB/text")"
}
# sw_norm FILE TDIR: FILE without the move's duration and with TDIR, the run's test directory, as @T@.
sw_norm() { sed -e 's/ in [0-9]*s"$/"/' -e "s|$2|@T@|g" "$1"; }
# sw_lognorm TDIR: a stub log without what differs between two runs of one path: the test
# directory, the work-directory file names and the seconds left that timeout gets.
sw_lognorm() {
  grep -v '^KILL ' | sed -E -e "s|$1|@T@|g" -e 's#/[^ ]*tmp\.[A-Za-z0-9]{6,}/([a-z]+)\.[A-Za-z0-9]{6}#@W@/\1#g' \
    -e 's/ -k 5 [0-9.]+ / -k 5 S /'
}
sw_changes() { grep -cE '^kubectl (delete |.*graceful-master-takeover-auto)' || true; }
# sw_pinned PATH: the status and the result line, as sw_norm prints it, that the base run of PATH
# must end with, so a regression that the base and the signalled runs share still fails.
sw_pinned() {
  local head="run=run-A db=mysql worker=$W from=main-mysql-mysql-0"
  case $1 in
  moved) printf '0 result=moved %s to=main-mysql-mysql-1 step=move reason_code=moved reason="%s"' "$head" \
    "moved the MySQL primary from main-mysql-mysql-0 to main-mysql-mysql-1" ;;
  rollback) printf '10 result=skip %s to= step=move-metric reason_code=metric-unpublished reason="%s"' "$head" \
    "cannot publish the stop metric; nothing changed and the marker is removed" ;;
  row5) printf '20 result=stop %s to=main-mysql-mysql-1 step=cleanup reason_code=marker-not-removed reason="%s"' "$head" \
    "moved and recorded, but a stop marker stays in @T@/state/db-switchover-stop" ;;
  esac
}
# confirmed_absent PATH: lstat fails with ENOENT, so PATH is known to be gone.
# shellcheck disable=SC2016 # Perl code
confirmed_absent() { "$REAL_PERL" -e 'lstat $ARGV[0] ? exit 1 : $!{ENOENT} ? exit 0 : exit 1' "$1"; }

# sw_from_to: the from= and to= a sweep run's line must carry, from the fixture and this run's
# stub log, not from the script's variables: the old writer, and, if the run's takeover returned
# success, the pod the fixture's reply names, else nothing. The fixture's takeover always
# succeeds, and no sweep run stops between the takeover's call and its parsed reply, so the call
# in the stub log stands for the success. The targeted tests pin to= empty for a takeover that
# times out, exits 1 or gives a malformed reply.
sw_from_to() {
  if (($(takeover_calls) > 0)); then echo "main-mysql-mysql-0 main-mysql-mysql-1"; else echo "main-mysql-mysql-0 "; fi
}
# sw_expect PATH N: the checks for one sweep run against the base run in $SWB. If N is at or before
# the command that sets the TERM trap, the signal has its default action. Otherwise the call must
# end at the first checkpoint decision at or after N, with exactly the stub calls the base run made
# before that decision; if no checkpoint follows N, the base run's planned outcome stands. A stub
# log difference prints as the diff.
sw_expect() {
  local name="signal_sweep: $1 path, SIGTERM before command $2" t c step lines rc_res base_t k rb
  t=$(awk '$1 == "T" { print $2 }' "$SWB/base")
  read -r c step lines < <(awk -v n="$2" '$1 == "C" && $2 >= n { print $2, $3, $4; exit }' "$SWB/base")
  chk "$name: the base run has the same command there" "$(awk -v n="$2" '$1 == n { print $2, $NF; exit }' "$SWB/cmds")" \
    "$(sed -n 's/^KILL [0-9]* //p' "$STUB_LOG")"
  base_t=$(cat "$SWB/tdir")
  if (($2 <= t)); then
    chk "$name: the default action, no stdout bytes" "143 0" "$RC $(wc -c <"$T/out" | tr -d ' ')"
    chk_true "$name: no marker" test ! -e "$MARK/$NM_RUN_ID"
    chk "$name: no takeover call" 0 "$(takeover_calls)"
    return 0
  fi
  # Independent of the base run: a change may start after the signal only if the signal came in
  # run_bounded, after the last checkpoint and before the fork.
  k=$(sed -n 's/^KILL [0-9]* //p' "$STUB_LOG")
  if [[ $k != "run_bounded "* && $k != *" run_bounded" ]]; then
    chk "$name: no takeover or delete after the signal" 0 "$(awk 'f; /^KILL /{ f = 1 }' "$STUB_LOG" | sw_changes)"
  fi
  # The whole stdout record, newline included: the recorded line, or for the rollback's skip,
  # which has no record, the pinned line.
  if [[ -s $T/out ]]; then chk "$name: from= and to=" "$(sw_from_to)" "$(field from) $(field to)"; fi
  case $RC in
  0 | 20 | 21)
    chk_true "$name: the stdout bytes are the results file's last line" \
      cmp -s "$T/out" <(tail -n 1 "$(results_file)" 2>/dev/null)
    ;;
  10)
    rb=$(sw_pinned rollback)
    chk_true "$name: the stdout bytes are the pinned rollback line" cmp -s "$T/out" <(printf '%s\n' "${rb#10 }")
    ;;
  *) bad "$name: exit $RC is outside 0, 10, 20 and 21" ;;
  esac
  case $RC in
  20) chk_true "$name: exit 20 keeps the marker" test -e "$MARK/$NM_RUN_ID" ;;
  0)
    chk_true "$name: exit 0 removes the marker" confirmed_absent "$MARK/$NM_RUN_ID"
    chk_true "$name: exit 0 records moved" grep -q '^result=moved ' "$(results_file)"
    ;;
  10)
    chk_true "$name: exit 10 removes the marker" confirmed_absent "$MARK/$NM_RUN_ID"
    chk "$name: exit 10 without a takeover call" 0 "$(takeover_calls)"
    ;;
  21) chk "$name: exit 21 without a takeover call" 0 "$(takeover_calls)" ;;
  esac
  if [[ -n $c ]]; then
    rc_res="$RC $(sed -n 's/^result=\([^ ]*\) .*/\1/p' "$T/out") $(field reason_code) $(field step)"
    chk "$name: unplanned-exit at the checkpoint at command $c" "20 stop unplanned-exit $step" "$rc_res"
    chk_true "$name: the reason names the signal" grep -qF 'reason="the call received SIGTERM"' "$T/out"
    chk "$name: the stub calls of the base run before that checkpoint" "" \
      "$(diff <(head -n "$lines" "$SWB/stub.log" | sw_lognorm "$base_t") <(sw_lognorm "$T" <"$STUB_LOG"))"
    chk "$name: no takeover or delete after that checkpoint" "$(head -n "$lines" "$SWB/stub.log" | sw_changes)" \
      "$(grep -v '^KILL ' "$STUB_LOG" | sw_changes)"
  else
    chk "$name: the planned outcome of the base run" "$(cat "$SWB/rc") $(sw_norm "$SWB/out" "$base_t")" \
      "$RC $(sw_norm "$T/out" "$T")"
    chk "$name: the stub calls of the base run" "" \
      "$(diff <(sw_lognorm "$base_t" <"$SWB/stub.log") <(sw_lognorm "$T" <"$STUB_LOG"))"
  fi
}

# sw_keep SWEEP PATH WHAT F0: if SW_KEEP_DIR is set and a check failed since the failure count was
# F0, copies the $SWB files and the current run's out, err and stub.log to a new directory
# $SW_KEEP_DIR/SWEEP-PATH-WHAT.XXXXXX (WHAT: base or nN). Parallel shards repeat the same base
# runs, so each copy gets its own mktemp -d directory.
sw_keep() {
  local d
  if [[ -z ${SW_KEEP_DIR:-} ]] || ((fail == $4)); then return 0; fi
  mkdir -p "$SW_KEEP_DIR" && d=$(mktemp -d "$SW_KEEP_DIR/$1-$2-$3.XXXXXX") || return 0
  mkdir -p "$d/swb" || return 0
  cp -R "$SWB/." "$d/swb/" 2>/dev/null
  cp "$T/out" "$T/err" "$STUB_LOG" "$d/" 2>/dev/null
  echo "kept: $d" >&2
}
# sw_keep_run SWEEP PATH N F0: sw_keep for injection run N, at most 5 per path (SW_KEPT).
sw_keep_run() {
  if ((fail == $4 || SW_KEPT >= 5)); then return 0; fi
  if [[ -n ${SW_KEEP_DIR:-} ]]; then SW_KEPT=$((SW_KEPT + 1)); fi
  sw_keep "$1" "$2" "n$3" "$4"
}
# sw_detail LABEL F0: if a check failed since the failure count was F0, prints the run's status,
# the last line of its stdout and the last decision= line of its run log, or of its stderr if the
# run log has none. A failure that does not repeat then still names the step and the reason of the
# stop. A stop before the script opens its run log (check_marker) is only in stderr.
sw_detail() {
  local line
  if ((fail == $2)); then return 0; fi
  echo "  detail: $1: status ${RC:-none}"
  echo "  detail: $1: stdout $(tail -n 1 "$T/out" 2>/dev/null)"
  line=$(grep -h ' decision=' "$T/log/runs/$NM_RUN_ID.log" 2>/dev/null | tail -n 1)
  if [[ -z $line ]]; then line=$(grep -h ' decision=' "$T/err" 2>/dev/null | tail -n 1); fi
  echo "  detail: $1: last decision ${line:-none}"
}
# sw_checkpoints: the moved path's checkpoint decisions in the base run, each with the command the
# design puts after it (A events of $SWB/base).
sw_checkpoints() {
  chk "signal_sweep: the checkpoints of the moved path" "$(
    cat <<'EOT'
move_marker cmd_mysql_move MV_STEP=move-metric
move_publish move_publish return
move_downtime move_downtime run_bounded
move_takeover move_takeover run_bounded
move_takeover cmd_mysql_move MV_STEP=endpoint
move_endpoint_wait move_endpoint_wait poll=$((poll
move_haproxy move_haproxy poll=$((poll
hap_delete hap_delete run_bounded
move_haproxy move_haproxy poll=$((poll
move_haproxy move_haproxy poll=$((poll
hap_delete hap_delete run_bounded
move_haproxy move_haproxy poll=$((poll
cmd_mysql_move cmd_mysql_move move_final_check
cmd_mysql_move cmd_mysql_move result_text
move_cleanup move_cleanup withlock
EOT
  )" "$(awk '$1 == "C" { c = $5 } $1 == "A" { print c, $2, $3 }' "$SWB/base")"
}
# sw_path PATH STRIDE FROM FUNCTIONS...: one base run of PATH, then one run per N with SIGTERM
# before command N. N covers every STRIDE-th command, every command whose own function is one of
# FUNCTIONS, and the commands from one before to two after each checkpoint decision; FROM is the
# lowest N, or "last" for the command before the last checkpoint decision.
sw_path() {
  local path=$1 stride=$2 from=$3 n f0
  shift 3
  SWB=$(mktemp -d "$ROOT/sw.XXXXXX")
  sw_setup "$path"
  f0=$fail
  # If the base run does not run, the status and stdout checks fail on these values.
  RC=''
  : >"$T/out"
  PATH="$SW_XPATH$PATH" RUN_LABEL="signal_sweep: $path path, the base run" move_direct "$(sw_trap base)"
  chmod 0700 "$T/metric"
  printf '%s\n' "$RC" >"$SWB/rc"
  printf '%s\n' "$T" >"$SWB/tdir"
  cp "$T/out" "$SWB/out"
  chk "signal_sweep: $path path, the base run's status" "$(sw_pinned "$path" | cut -d' ' -f1)" "$RC"
  # perl, not sed, so a missing final newline stays missing.
  # shellcheck disable=SC2016 # Perl code
  chk_true "signal_sweep: $path path, the base run's stdout bytes" \
    cmp -s <(printf '%s\n' "$(sw_pinned "$path" | cut -d' ' -f2-)") \
    <(SWT=$T "$REAL_PERL" -pe 's/ in [0-9]+s"$/"/; s/\Q$ENV{SWT}\E/\@T\@/g' "$T/out")
  cp "$STUB_LOG" "$SWB/stub.log"
  if [[ $path == moved ]]; then sw_checkpoints; fi
  sw_since signal_sweep "$path"
  sw_keep signal "$path" base "$f0"
  SW_KEPT=0
  if [[ $from == last ]]; then from=$(awk '$1 == "C" { n = $2 } END { print n - 1 }' "$SWB/base"); fi
  awk -v stride="$stride" -v from="$from" -v funcs="$*" '
    BEGIN { k = split(funcs, f, " "); for (i = 1; i <= k; i++) want[f[i]] = 1 }
    FNR == NR { if ($1 == "C") for (d = -1; d <= 2; d++) near[$2 + d] = 1; next }
    $1 >= from && ($1 % stride == 0 || ($2 in want) || ($1 in near)) { print $1 }' \
    "$SWB/base" "$SWB/cmds" >"$SWB/ns"
  # If SW_BASE_ONLY is set, only the base runs execute: the pinned base outcomes and the
  # checkpoint list apply, and no signalled run does.
  if [[ -n ${SW_BASE_ONLY:-} ]]; then
    SW_COUNT+=" $path=$(wc -l <"$SWB/cmds" | tr -d ' '):0"
    return 0
  fi
  if ((fail > f0)); then
    bad "signal_sweep: $path path, the signalled runs are skipped: the base run failed its checks"
    SW_COUNT+=" $path=$(wc -l <"$SWB/cmds" | tr -d ' '):skipped"
    return 0
  fi
  if ((SHARD_N == 0)); then
    SW_COUNT+=" $path=$(wc -l <"$SWB/cmds" | tr -d ' '):none"
    return 0
  fi
  if ! sweep_shard_take "signal_sweep: $path path"; then
    SW_COUNT+=" $path=$(wc -l <"$SWB/cmds" | tr -d ' '):pick-failed"
    return 0
  fi
  SW_COUNT+=" $path=$(wc -l <"$SWB/cmds" | tr -d ' '):$(wc -l <"$SWB/ns.shard" | tr -d ' ')"
  while read -r n; do
    sw_setup "$path"
    f0=$fail
    PATH="$SW_XPATH$PATH" RUN_LABEL="signal_sweep: $path path, SIGTERM before command $n" move_direct "$(sw_trap kill "$n")"
    chmod 0700 "$T/metric"
    sw_expect "$path" "$n"
    sw_detail "signal_sweep: $path path, SIGTERM before command $n" "$f0"
    sw_keep_run signal "$path" "$n" "$f0"
  done <"$SWB/ns.shard"
}

# sab_gaps: from the base run's commands, the N of each residual window the sweep can reach, as
# "N GAP" lines in $SWB/gaps. arming: every command up to MOVE_GUARDED=1, so an abort before the
# guard is armed. moved-record: from the step-5.11 append to MV_PHASE=post-moved. print: finish's
# commands after PLANNED_EXIT=1; a third field says whether finish's printf has run. The window
# inside append_result is not swept: the sweep stops only at commands of the listed functions.
sab_gaps() {
  awk -F'\t' 'FNR == NR { cmd[$1] = $2; next }
    { split($0, w, " "); n = w[1]; own = w[2]; c = cmd[n] }
    !armed { print n, "arming" }
    own == "move_marker" && c == "MOVE_GUARDED=1" { armed = 1 }
    own == "cmd_mysql_move" && (c ~ /^MV_MOVED_LINE=/ || c == "MV_PHASE=post-moved") { print n, "moved-record" }
    own != "finish" { inprint = 0 }
    own == "finish" && inprint { print n, "print", printed; if (c ~ /^printf /) printed = 1 }
    own == "finish" && c == "PLANNED_EXIT=1" { inprint = 1 }' "$SWB/text" "$SWB/cmds" >"$SWB/gaps"
}
# sab_want N: "STATUS LINE RESULT CODE" for an abort before command N, from the guard's inputs
# that the base run logged before N ($SWB/state); LINE is yes or no, and RESULT and CODE are - if
# no line prints. The injected status 3 stands if the guard is not armed or finish has set
# PLANNED_EXIT; a recorded line is pinned to row 5; otherwise the case below is the plan's table
# in "Signals and aborts on the move path".
sab_want() {
  local g pe ph rec mk printed
  read -r g pe ph rec _ _ mk < <(awk -v n="$1" '$1 == n { $1 = ""; print; exit }' "$SWB/state") || true
  printed=$(awk -v n="$1" '$1 == n && $2 == "print" { print $3; exit }' "$SWB/gaps")
  if [[ $g == 0 ]]; then
    echo '3 no - -'
  elif [[ $pe == 1 ]]; then
    if [[ $printed == 1 ]]; then echo '3 yes - -'; else echo '3 no - -'; fi
  elif [[ $rec == 1 ]]; then
    echo '20 yes stop marker-not-removed'
  else
    case $ph:$mk in
    rollback:absent) echo '10 yes skip metric-unpublished' ;;
    pre-moved:absent) echo '21 yes stop marker-unpersisted' ;;
    cleaned:absent) echo '0 yes moved moved' ;;
    rollback:present | pre-moved:present | post-moved:absent | post-moved:present | cleaned:present)
      echo '20 yes stop unplanned-exit'
      ;;
    *) echo "unknown-state($ph:$mk) - - -" ;;
    esac
  fi
}
# sab_expect PATH N: the checks for one abort-sweep run against sab_want, the base trace and the
# pinned lines. Every line names the test's worker; a guard stop line names the step of the last
# MV_STEP= assignment before N in the base trace. The guard publishes once for 0 and 10, and only
# if the publication after the removal has not started.
sab_expect() {
  local name bytes lines stops nm last gap re lastr lastp want want_rc want_line want_result want_code \
    win pda pubs pin step
  gap=$(awk -v n="$2" '$1 == n { print $2; exit }' "$SWB/gaps")
  name="abort_sweep: $1 path, exit 3 before command $2 ($(awk -F'\t' -v n="$2" '$1 == n { print $2; exit }' "$SWB/text"))${gap:+ [gap $gap]}"
  chk "$name: the injection hit that command" "$(awk -v n="$2" '$1 == n { print $1, $2, $NF; exit }' "$SWB/cmds")" \
    "$(sed -n 's/^KILL //p' "$STUB_LOG")"
  chk "$name: the injection's command text" "$(awk -F'\t' -v n="$2" '$1 == n { print; exit }' "$SWB/text")" \
    "$(cat "$T/kill.text" 2>/dev/null)"
  want=$(sab_want "$2")
  read -r want_rc want_line want_result want_code <<<"$want"
  win=$(awk -v n="$2" '$1 == n { print ($2 == 0 ? "arming" : $3 == 1 ? "print" : "other"); exit }' "$SWB/state")
  chk "$name: the logged state fits the window" "$(case $gap in arming | print) echo "$gap" ;; *) echo other ;; esac)" "$win"
  chk "$name: the status the logged state gives ($want)" "$want_rc" "$RC"
  bytes=$(wc -c <"$T/out" | tr -d ' ')
  lines=$(wc -l <"$T/out" | tr -d ' ')
  if [[ $want_line == yes ]]; then
    if [[ $bytes == 0 || $lines != 1 || $(tail -c 1 "$T/out" | od -An -tx1 | tr -d ' ') != 0a ]]; then bad "$name: one stdout line (rc=$RC lines=$lines bytes=$bytes)"; fi
    re="^result=[a-z-]+ run=$NM_RUN_ID db=mysql worker=[^ ]+ from=[^ ]* to=[^ ]* step=[^ ]+ reason_code=[a-z-]+ reason=\"[^\"]+\"\$"
    if [[ $(head -n 1 "$T/out") =~ $re ]]; then ok "$name: the line follows the grammar"; else bad "$name: the line follows the grammar (got=[$(head -n 1 "$T/out")])"; fi
    chk "$name: the line's worker" "$W" "$(field worker)"
    chk "$name: from= and to=" "$(sw_from_to)" "$(field from) $(field to)"
  else
    chk "$name: no stdout line (rc=$RC)" 0 "$bytes"
  fi
  if [[ $want_code != - ]]; then
    # field needs a space before the key, and result= starts the line.
    chk "$name: the line's result and reason code" "$want_result $want_code" \
      "$(sed -n 's/^result=\([a-z-]*\) .*/\1/p' "$T/out") $(field reason_code)"
  fi
  if [[ $want_code == unplanned-exit || $want_code == marker-unpersisted ]]; then
    step=$(awk -F'\t' -v n="$2" '$1 < n && $2 ~ /^MV_STEP=[a-z-]+$/ { s = substr($2, 9) } END { print (s == "" ? "move-marker" : s) }' "$SWB/text")
    chk "$name: the guard's step is the base trace's step at N" "$step" "$(field step)"
  fi
  if [[ $want_code == marker-not-removed ]]; then
    chk_true "$name: the recorded line is the pinned row-5 line" \
      cmp -s <(printf '%s\n' "$(sw_pinned row5 | cut -d' ' -f2-)") <(sw_norm "$T/out" "$T")
  fi
  if [[ $gap == print && $want_line == yes ]]; then
    pin=$(sw_pinned "$(if [[ $1 == h3 ]]; then echo row5; else echo "$1"; fi)")
    chk_true "$name: the line in the print window is the pinned line" cmp -s <(printf '%s\n' "${pin#* }") <(sw_norm "$T/out" "$T")
  fi
  if [[ $gap == moved-record ]]; then
    chk "$name: a stop after the moved record" "20 2 moved" \
      "$RC $(wc -l <"$(results_file)" | tr -d ' ') $(head -n 1 "$(results_file)" | sed -n 's/^result=\([a-z]*\) .*/\1/p')"
  fi
  stops=$(grep -c '^result=stop ' "$(results_file)" 2>/dev/null)
  chk "$name: at most one stop record (rc=$RC)" yes "$(if ((${stops:-0} <= 1)); then echo yes; else echo "no: $stops"; fi)"
  pda=$(awk -v n="$2" '$1 == n { print $7; exit }' "$SWB/state")
  pubs=$(awk '/^KILL / { k = 1; next } k && /^flock -w 10 / { c++ } END { print c + 0 }' "$STUB_LOG")
  chk "$name: publications after the injection (PUB_DONE_AFTER=$pda)" \
    "$(if [[ ($want_rc == 0 || $want_rc == 10) && $pda == 0 ]]; then echo 1; else echo 0; fi)" "$pubs"
  ((bytes > 0)) || return 0
  case $RC in
  0)
    while read -r nm; do
      chk_true "$name: exit 0, no marker $nm" confirmed_absent "$MARK/$nm"
    done <"$SWB/names"
    last=$(trace_events | tr ' ' '\n' | grep '^P\[' | tail -n 1)
    chk "$name: exit 0, a publication after the last removal" "P[," "${last:0:3}"
    chk_true "$name: exit 0, stdout is the pinned moved line" \
      cmp -s <(printf '%s\n' "$(sw_pinned moved | cut -d' ' -f2-)") <(sw_norm "$T/out" "$T")
    head -n 1 "$(results_file)" >"$T/first-record" 2>/dev/null
    chk_true "$name: exit 0, the first record is the pinned moved line" \
      cmp -s <(printf '%s\n' "$(sw_pinned moved | cut -d' ' -f2-)") <(sw_norm "$T/first-record" "$T")
    chk_true "$name: exit 0, the takeover ran" test "$(takeover_calls)" -gt 0
    read -r lastr lastp < <(trace_events | tr ' ' '\n' | awk '/^R/ { r = NR } /^P\[/ { p = NR } END { print r + 0, p + 0 }')
    chk_true "$name: exit 0, a publication event after the last rm of a marker (R at $lastr, P at $lastp)" \
      test "$lastr" -gt 0 -a "$lastp" -gt "$lastr"
    ;;
  10)
    chk_true "$name: exit 10, the stdout bytes are the pinned rollback line" \
      cmp -s "$T/out" <(printf '%s\n' "$(sw_pinned rollback | cut -d' ' -f2-)")
    chk_true "$name: exit 10, no marker of this run" confirmed_absent "$MARK/$NM_RUN_ID"
    chk "$name: exit 10, no takeover" 0 "$(takeover_calls)"
    last=$(trace_events | tr ' ' '\n' | grep '^P\[' | tail -n 1)
    chk "$name: exit 10, a publication after the removal" "P[," "${last:0:3}"
    ;;
  20 | 21)
    chk_true "$name: exit $RC, the stdout bytes are the results file's last line" \
      cmp -s "$T/out" <(tail -n 1 "$(results_file)" 2>/dev/null)
    ;;
  esac
}
# sab_needs PATH: the boundary commands each path must reach, as F:<function>, W:<function>:<first
# word> or X:<function>:<command text>.
sab_needs() {
  printf '%s\n' F:move_marker F:move_publish F:finish
  case $1 in
  moved | row5 | h3) printf '%s\n' F:move_cleanup W:cmd_mysql_move:result_text X:cmd_mysql_move:MV_PHASE=post-moved ;;
  esac
  case $1 in row5 | h3) printf '%s\n' F:finish_recorded ;; esac
}
# sab_order PATH: the command orders that the guard's phase and step rest on, taken from the base
# trace and not from the state log. FUNC:TEXT|TEXT...: these are consecutive commands of FUNC's
# own level. !FUNC:TEXT: the trace never runs TEXT in FUNC.
sab_order() {
  # shellcheck disable=SC2016 # command text as the trace records it
  case $1 in
  rollback) printf '%s\n' 'move_publish:MV_PHASE=rollback|withlock rm -- "$marker" 2> /dev/null' ;;
  moved) printf '%s\n' 'move_cleanup:MV_PHASE=cleaned|sig_check|withlock rm -- "$dir/$NM_RUN_ID" 2> /dev/null' ;;
  row5 | h3) printf '%s\n' '!move_cleanup:MV_PHASE=cleaned' ;;
  esac
  case $1 in moved | row5 | h3) printf '%s\n' 'cmd_mysql_move:move_final_check|MV_STEP=move-record' ;; esac
  # The plan: a publication counts as started on entry to the publisher.
  # shellcheck disable=SC2016 # command text as the trace records it
  printf '%s\n' 'publish_metric:publish_metric after|[[ ${1:-} == after ]]|PUB_DONE_AFTER=1'
}
# sab_steps PATH: every command of the base trace that assigns MV_STEP, as FUNC:TEXT, in order.
# The trace starts at move_marker, after MV_STEP=move-marker.
sab_steps() {
  local s
  case $1 in
  rollback) set -- move-metric ;;
  *) set -- move-metric takeover endpoint haproxy final-check move-record cleanup ;;
  esac
  for s; do printf 'cmd_mysql_move:MV_STEP=%s ' "$s"; done
}
# sab_seq FUNC:TEXT|TEXT... FILE: FILE (as for sab_has) holds the texts as consecutive commands of
# FUNC's own level.
sab_seq() {
  awk -F'\t' -v need="$1" 'BEGIN { f = substr(need, 1, index(need, ":") - 1); k = split(substr(need, length(f) + 2), want, "|") }
    $2 == f { got[++m] = $4 }
    END { for (i = 1; i + k - 1 <= m; i++) { for (j = 1; j <= k && got[i + j - 1] == want[j]; j++) {}; if (j > k) exit 0 }; exit 1 }' "$2"
}
# sab_base PATH: the base run ended with the path's pinned outcome, and both its trace and the
# selected injection points hold every boundary command of the path.
sab_base() {
  local path=$1 pin need
  pin=$(sw_pinned "$(if [[ $path == h3 ]]; then echo row5; else echo "$path"; fi)")
  chk "abort_sweep: $path path, the base run's status" "${pin%% *}" "$RC"
  chk_true "abort_sweep: $path path, the base run's stdout is the pinned line" \
    cmp -s <(printf '%s\n' "${pin#* }") <(sw_norm "$T/out" "$T")
  awk -F'\t' 'FNR == NR { txt[$1] = $2; next } { print $1 "\t" $2 "\t" $NF "\t" txt[$1] }' \
    "$SWB/text" <(tr ' ' '\t' <"$SWB/cmds" | awk -F'\t' '{ printf "%s\t%s\t%s\n", $1, $2, $NF }') >"$SWB/joined"
  # Every command of the promised functions, and of cmd_mysql_move from the moved line's
  # result_text on, is an injection point, in order. The tail starts at the command text here, not
  # at the first word as in sab_path's selector.
  chk "abort_sweep: $path path, every promised command is an injection point" \
    "$(awk -F'\t' '$2 == "cmd_mysql_move" && $4 ~ /^result_text moved / { tail = 1 }
      $2 == "move_marker" || $2 == "move_publish" || $2 == "finish_recorded" || $2 == "finish" ||
      $2 == "move_cleanup" || ($2 == "cmd_mysql_move" && tail) { printf "%s ", $1 }' "$SWB/joined")" \
    "$(tr '\n' ' ' <"$SWB/ns")"
  while read -r need; do
    chk_true "abort_sweep: $path path, the base trace reaches $need" sab_has "$need" "$SWB/joined"
    chk_true "abort_sweep: $path path, an injection point at $need" sab_has "$need" <(awk -F'\t' 'FNR == NR { want[$1] = 1; next } $1 in want' "$SWB/ns" "$SWB/joined")
  done < <(sab_needs "$path")
  while read -r need; do
    if [[ $need == '!'* ]]; then
      chk_true "abort_sweep: $path path, the base trace never runs ${need#!}" \
        not sab_seq "${need#!}" "$SWB/joined"
    else
      chk_true "abort_sweep: $path path, the base trace runs $need in that order" sab_seq "$need" "$SWB/joined"
    fi
  done < <(sab_order "$path")
  # Any text with MV_STEP= counts, so an assignment in another function or out of order fails.
  chk "abort_sweep: $path path, the base trace's MV_STEP assignments" "$(sab_steps "$path")" \
    "$(awk -F'\t' '$4 ~ /MV_STEP=/ { printf "%s:%s ", $2, $4 }' "$SWB/joined")"
}
# sab_has NEED FILE: FILE (N, function, first word, text; tab-separated) has a command for NEED.
sab_has() {
  awk -F'\t' -v need="$1" 'BEGIN { split(need, n, ":"); k = n[1]; f = n[2]; v = substr(need, length(k) + length(f) + 3) }
    $2 == f && (k == "F" || (k == "W" && $3 == v) || (k == "X" && $4 == v)) { found = 1 }
    END { exit !found }' "$2"
}
# sab_path PATH: one base run of PATH, then one run per command of the call's own shell in
# move_marker, move_publish, finish_recorded, finish and move_cleanup, and in cmd_mysql_move from
# the step-5.11 result_text on, each with exit 3 before that command. Status 3 is outside
# mysql-move's codes, so a caller stops (plan "Result validity"). If SAB_BASE_ONLY is set, only
# the base runs and their checks execute.
sab_path() {
  local path=$1 n m f0
  SWB=$(mktemp -d "$ROOT/sw.XXXXXX")
  sw_setup "$path"
  for m in "$MARK"/*; do if [[ -e $m ]]; then printf '%s\n' "${m##*/}"; fi; done >"$SWB/names"
  echo "$NM_RUN_ID" >>"$SWB/names"
  f0=$fail
  # If the base run does not run, the status and stdout checks fail on these values.
  RC=''
  : >"$T/out"
  PATH="$SW_XPATH$PATH" RUN_LABEL="abort_sweep: $path path, the base run" move_direct "$(sw_trap base)"
  chmod 0700 "$T/metric"
  sab_gaps
  sw_since abort_sweep "$path"
  # A cmds line is "N FUNCNAME... WORD": $2 is the command's own function, $NF its first word.
  awk '$2 == "cmd_mysql_move" && $NF == "result_text" { tail = 1 }
    $2 ~ /^(move_marker|move_publish|finish_recorded|finish|move_cleanup)$/ || ($2 == "cmd_mysql_move" && tail) { print $1 }' \
    "$SWB/cmds" >"$SWB/ns"
  sab_base "$path"
  sw_keep abort "$path" base "$f0"
  SW_KEPT=0
  if [[ -n ${SAB_BASE_ONLY:-} ]]; then
    SAB_COUNT+=" $path=$(wc -l <"$SWB/ns" | tr -d ' ')"
    return 0
  fi
  if ((fail > f0)); then
    bad "abort_sweep: $path path, the injection runs are skipped: the base run failed its checks"
    SAB_COUNT+=" $path=skipped"
    return 0
  fi
  if ((SHARD_N == 0)); then
    SAB_COUNT+=" $path=none"
    return 0
  fi
  if ! sweep_shard_take "abort_sweep: $path path"; then
    SAB_COUNT+=" $path=pick-failed"
    return 0
  fi
  SAB_COUNT+=" $path=$(wc -l <"$SWB/ns.shard" | tr -d ' ')"
  while read -r n; do
    sw_setup "$path"
    f0=$fail
    PATH="$SW_XPATH$PATH" RUN_LABEL="abort_sweep: $path path, exit 3 before command $n" move_direct "$(sw_trap abort "$n")"
    chmod 0700 "$T/metric"
    sab_expect "$path" "$n"
    sw_detail "abort_sweep: $path path, exit 3 before command $n" "$f0"
    sw_keep_run abort "$path" "$n" "$f0"
  done <"$SWB/ns.shard"
}
# SWEEP_SHARD=k/N (0 <= k < N): each sweep path runs its base run and the base checks, then only
# the injection runs whose 0-based index in $SWB/ns is k modulo N. run-parallel.sh runs N such
# shards; their union is the unsharded sweep. Unset, a sweep is shard 0/1.
# sweep_shard_parse VALUE: sets SHARD_K and SHARD_N if VALUE is k/N with 0 <= k < N; else returns 1.
sweep_shard_parse() {
  [[ $1 =~ ^(0|[1-9][0-9]{0,5})/([1-9][0-9]{0,5})$ ]] || return 1
  ((BASH_REMATCH[1] < BASH_REMATCH[2])) || return 1
  SHARD_K=${BASH_REMATCH[1]} SHARD_N=${BASH_REMATCH[2]}
}
# sweep_shard_pick K N IN OUT: the lines of IN whose 0-based index is K modulo N, in order.
sweep_shard_pick() { awk -v k="$1" -v n="$2" '(NR - 1) % n == k' "$3" >"$4"; }
# sweep_shard_take LABEL: this shard's part of $SWB/ns in $SWB/ns.shard. If the filter fails, its
# output may hold part of the shard, so the path fails and runs no injection.
sweep_shard_take() {
  local rc
  sweep_shard_pick "$SHARD_K" "$SHARD_N" "$SWB/ns" "$SWB/ns.shard"
  rc=$?
  if ((rc != 0)); then
    bad "$1: the shard filter exited $rc, so no injection run executes"
    return 1
  fi
}
# sweep_shard_init NAME: reads SWEEP_SHARD for the sweep NAME. If the value is malformed, the
# sweep fails and SHARD_N is 0, so each path runs its base run and no injection run.
sweep_shard_init() {
  SHARD_K=0 SHARD_N=1
  if [[ -z ${SWEEP_SHARD+set} ]]; then return 0; fi
  if ! sweep_shard_parse "$SWEEP_SHARD"; then
    bad "$1: SWEEP_SHARD='$SWEEP_SHARD' is not k/N with 0 <= k < N, so no injection run executes"
    SHARD_K=0 SHARD_N=0
  fi
}
# The shard filter on a list of 7 entries with N=3, and the values SWEEP_SHARD accepts. No sweep
# runs.
t_sweep_shard() {
  local name=sweep_shard k v want
  new_env
  printf '%s\n' a b c d e f g >"$T/ns"
  for k in 0 1 2; do
    sweep_shard_pick "$k" 3 "$T/ns" "$T/ns.$k"
    case $k in 0) want="a d g" ;; 1) want="b e" ;; 2) want="c f" ;; esac
    chk "$name: shard $k/3" "$want" "$(paste -sd ' ' "$T/ns.$k")"
  done
  chk "$name: the shards' union is the list, with no entry twice" "$(cat "$T/ns")" "$(cat "$T/ns.0" "$T/ns.1" "$T/ns.2" | sort)"
  for v in 0/3 2/3 0/1; do chk_true "$name: accepts $v" sweep_shard_parse "$v"; done
  sweep_shard_parse 2/3
  chk "$name: 2/3 sets k and N" "2 3" "$SHARD_K $SHARD_N"
  for v in 3/3 x/2 1 '' 1/0 -1/2 '1/3 ' 01/3; do chk_true "$name: rejects [$v]" not sweep_shard_parse "$v"; done
  # The subshell's own bad records the report, so the expected report fails no test.
  (
    # shellcheck disable=SC2329 # called by sweep_shard_init
    bad() { printf '%s\n' "$1" >>"$T/bad"; }
    SWEEP_SHARD=x/2 sweep_shard_init abort_sweep
    printf '%s %s\n' "$SHARD_K" "$SHARD_N" >"$T/kn"
  )
  chk "$name: a malformed value fails the sweep" \
    "abort_sweep: SWEEP_SHARD='x/2' is not k/N with 0 <= k < N, so no injection run executes" "$(cat "$T/bad" 2>/dev/null)"
  chk "$name: a malformed value runs no injection" "0 0" "$(cat "$T/kn" 2>/dev/null)"
  # A filter that writes part of the shard, then fails.
  mkdir -p "$T/xbin"
  printf '#!/bin/sh\necho a\nexit 2\n' >"$T/xbin/awk"
  chmod +x "$T/xbin/awk"
  (
    # shellcheck disable=SC2329 # called by sweep_shard_take
    bad() { printf '%s\n' "$1" >>"$T/take-bad"; }
    SWB=$T SHARD_K=0 SHARD_N=3 PATH="$T/xbin:$PATH" sweep_shard_take "abort_sweep: moved path"
    printf '%s\n' "$?" >"$T/take-rc"
  )
  chk "$name: a failed filter fails the path" \
    "abort_sweep: moved path: the shard filter exited 2, so no injection run executes|1" \
    "$(cat "$T/take-bad" 2>/dev/null)|$(cat "$T/take-rc" 2>/dev/null)"
  # Two copies of one run in the same second, as two shards make them.
  mkdir -p "$T/swb"
  : >"$T/swb/rc"
  (
    SWB="$T/swb" SW_KEEP_DIR="$T/keep"
    sw_keep abort moved base -1
    sw_keep abort moved base -1
  ) 2>/dev/null
  chk "$name: each kept copy gets its own directory" 2 \
    "$(find "$T/keep" -mindepth 1 -maxdepth 1 -type d -name 'abort-moved-base.*' 2>/dev/null | wc -l | tr -d ' ')"
  : >"$T/err"
  mkdir -p "$T/log/runs"
  printf '%s\n' 'first' 'result=stop code=marker-present' >"$T/out"
  printf '%s\n' 'x step=check decision=go reason="a"' 'x step=marker decision=stop reason="b"' 'x step=marker note' \
    >"$T/log/runs/$NM_RUN_ID.log"
  chk "$name: sw_detail after a failure prints three lines" \
    "  detail: L: status 20|  detail: L: stdout result=stop code=marker-present|  detail: L: last decision x step=marker decision=stop reason=\"b\"" \
    "$(fail=1 RC=20 sw_detail L 0 | paste -sd '|' -)"
  chk "$name: sw_detail without a failure prints nothing" "" "$(fail=1 RC=20 sw_detail L 1)"
  rm "$T/log/runs/$NM_RUN_ID.log"
  printf '%s\n' 'x step=dispatch note="n"' 'x step=marker decision=stop reason="c"' >"$T/err"
  chk "$name: sw_detail without a run log takes the decision from stderr" \
    "  detail: L: last decision x step=marker decision=stop reason=\"c\"" "$(fail=1 RC=20 sw_detail L 0 | tail -n 1)"
}
# run-parallel.sh against a fake harness (RP_HARNESS); the cases are in the README's run_parallel
# rows.
t_run_parallel() {
  local name=run_parallel rc held hook d
  new_env
  cat >"$T/fake" <<'EOF'
case $1 in
--list)
  printf '%s\n' t_abort_sweep t_a t_b
  if [ -e "$FAKE_DIR/listfail" ]; then exit 1; fi
  ;;
t_abort_sweep)
  echo "PASS: shard ${SWEEP_SHARD:-none}" >>"$FAKE_DIR/shards"
  echo "---- 1 passed, 0 failed ----"
  ;;
t_a)
  echo "ran" >>"$FAKE_DIR/ran"
  echo "${SW_KEEP_DIR-unset}" >"$FAKE_DIR/keepdir"
  echo "PASS: a"
  echo "---- 1 passed, 0 failed ----"
  ;;
t_b)
  if [ -e "$FAKE_DIR/fail" ]; then
    echo "FAIL: b broke"
    echo "---- 0 passed, 1 failed ----"
    exit 1
  fi
  if [ -e "$FAKE_DIR/nosum" ]; then exit 0; fi
  echo "PASS: b"
  echo "---- 1 passed, 0 failed ----"
  ;;
t_killed)
  n=0
  while [ ! -e "$FAKE_DIR/go" ] && [ $n -lt 600 ]; do
    sleep 0.1
    n=$((n + 1))
  done
  kill -KILL $$
  ;;
t_status)
  echo "PASS: status"
  echo "---- 1 passed, 0 failed ----"
  exit 1
  ;;
t_term)
  trap 'echo term >"$FAKE_DIR/term"; exit 143' TERM
  : >"$FAKE_DIR/term-ready"
  n=0
  while [ $n -lt 300 ]; do
    sleep 0.1
    n=$((n + 1))
  done
  echo "no TERM within 30 s" >"$FAKE_DIR/term"
  ;;
t_slow)
  sleep 1
  echo "PASS: slow"
  echo "---- 1 passed, 0 failed ----"
  ;;
t_stopped)
  trap 'echo term >"$FAKE_DIR/stopped-term"; exit 143' TERM
  : >"$FAKE_DIR/stopped-ready"
  n=0
  while [ $n -lt 600 ]; do
    sleep 0.1
    n=$((n + 1))
  done
  echo "no TERM within 60 s" >"$FAKE_DIR/stopped-term"
  ;;
*) exit 3 ;;
esac
EOF
  env -u SW_KEEP_DIR FAKE_DIR="$T" RP_HARNESS="$T/fake" "$BASH" "$HERE/run-parallel.sh" -j 3 >"$T/rp.out" 2>&1
  rc=$?
  chk "$name: all pass: status and totals" "0 ---- 5 passed, 0 failed ----" "$rc $(tail -n 1 "$T/rp.out")"
  chk "$name: one job per shard" "PASS: shard 0/3 PASS: shard 1/3 PASS: shard 2/3" "$(sort "$T/shards" | paste -sd ' ' -)"
  chk "$name: SW_KEEP_DIR unset: the jobs get keep under the log directory" \
    "$(sed -n 's/.*; logs in //p' "$T/rp.out")/keep" "$(cat "$T/keepdir" 2>/dev/null)"
  SW_KEEP_DIR="$T/mykeep" FAKE_DIR=$T RP_HARNESS="$T/fake" "$BASH" "$HERE/run-parallel.sh" -j 1 t_a >"$T/rp.out" 2>&1
  chk "$name: SW_KEEP_DIR set: the jobs get it unchanged" "$T/mykeep" "$(cat "$T/keepdir" 2>/dev/null)"
  : >"$T/fail"
  FAKE_DIR=$T RP_HARNESS="$T/fake" "$BASH" "$HERE/run-parallel.sh" -j 2 t_a t_b >"$T/rp.out" 2>&1
  rc=$?
  chk "$name: a failed check: status and totals" "1 ---- 1 passed, 1 failed ----" "$rc $(tail -n 1 "$T/rp.out")"
  chk_true "$name: a failed check: the FAIL line is printed" grep -qx 'FAIL: b broke' "$T/rp.out"
  rm "$T/fail"
  : >"$T/nosum"
  FAKE_DIR=$T RP_HARNESS="$T/fake" "$BASH" "$HERE/run-parallel.sh" -j 2 t_a t_b >"$T/rp.out" 2>&1
  rc=$?
  chk "$name: no summary: status and totals" "1 ---- 1 passed, 0 failed ----" "$rc $(tail -n 1 "$T/rp.out")"
  chk_true "$name: no summary: the job is named" grep -q '^PROBLEM: t_b: no summary line (status 0)' "$T/rp.out"
  rm "$T/nosum"
  # The hook runs in the runner after it starts t_killed. It records whether `jobs -rp` lists the
  # job, lets the job go on, then polls with an external sleep until `jobs -rp` no longer lists it
  # (at most 600 polls). The job dies while the runner waits for a foreground command, so bash
  # drops it: no `wait -n` names it, and only the reap's plain wait on its PID returns its status.
  # Without that wait, 20 of 20 runs of this hook lost the status on bash 5.2.21 and on 5.3.20.
  # shellcheck disable=SC2016 # shell text for the runner
  hook='if [ "${names[$i]}" = t_killed ]; then
    jobs -rp >"$FAKE_DIR/running"
    if grep -qx "$!" "$FAKE_DIR/running"; then echo listed >"$FAKE_DIR/held"; fi
    : >"$FAKE_DIR/go"
    hk=0
    while [ $hk -lt 600 ]; do
      sleep 0.1
      jobs -rp >"$FAKE_DIR/running"
      if ! grep -qx "$!" "$FAKE_DIR/running"; then break; fi
      hk=$((hk + 1))
    done
    echo "$hk" >>"$FAKE_DIR/held"
  fi'
  FAKE_DIR=$T RP_HARNESS="$T/fake" RP_LAUNCH_HOOK=$hook \
    "$BASH" "$HERE/run-parallel.sh" -j 2 t_a t_killed t_status >"$T/rp.out" 2>&1
  rc=$?
  chk "$name: a signal death and an unexplained status: status and totals" "1 ---- 2 passed, 0 failed ----" \
    "$rc $(tail -n 1 "$T/rp.out")"
  chk_true "$name: a signal death: the job and its status are named" \
    grep -q '^PROBLEM: t_killed: no summary line (status 137); log ' "$T/rp.out"
  chk_true "$name: an unexplained status: the job and its status are named" \
    grep -q '^PROBLEM: t_status: status 1 with 0 failed; log ' "$T/rp.out"
  held=$(paste -sd ' ' "$T/held" 2>/dev/null)
  chk "$name: a signal death: the hook saw the job listed, then gone within 600 polls" yes \
    "$(if [[ $held =~ ^listed\ ([0-9]+)$ ]] && ((BASH_REMATCH[1] < 600)); then echo yes; else echo "no (${held:-none})"; fi)"
  rm -f "$T/ran"
  : >"$T/listfail"
  FAKE_DIR=$T RP_HARNESS="$T/fake" "$BASH" "$HERE/run-parallel.sh" -j 2 >"$T/rp.out" 2>&1
  rc=$?
  rm "$T/listfail"
  chk "$name: a failed listing: status 2, and no job runs" "2 none" "$rc $(if [[ -e $T/ran ]]; then echo ran; else echo none; fi)"
  chk_true "$name: a failed listing: the status is named" grep -q '^run-parallel.sh: .* --list exited 1; ' "$T/rp.out"
  # The hook waits until the job has set its TERM trap, or 600 polls of 0.1 s. It makes the log
  # directory read-only, so the runner cannot store a job listing there.
  # shellcheck disable=SC2016 # shell text for the runner
  FAKE_DIR=$T RP_HARNESS="$T/fake" RP_LAUNCH_HOOK='n=0; until [ -e "$FAKE_DIR/term-ready" ] || [ $n -ge 600 ]; do sleep 0.1; n=$((n + 1)); done; chmod a-w "$out"; kill -TERM $$' "$BASH" "$HERE/run-parallel.sh" -j 2 t_term >"$T/rp.out" 2>&1
  rc=$?
  chk "$name: a TERM before job_of names the job, read-only logs: status 130, and the job got TERM" "130 term" \
    "$rc $(cat "$T/term" 2>/dev/null)"
  d=$(sed -n 's/^run-parallel.sh: interrupted; partial logs in //p' "$T/rp.out")
  if [[ -n $d ]]; then chmod u+w "$d"; fi
  # A hook that starts a helper job, which exits 5, must not change which PID the runner records.
  # shellcheck disable=SC2016 # shell text for the runner
  FAKE_DIR=$T RP_HARNESS="$T/fake" RP_LAUNCH_HOOK='(exit 5) &' "$BASH" "$HERE/run-parallel.sh" -j 1 t_a >"$T/rp.out" 2>&1
  rc=$?
  chk "$name: a hook with a helper job: the job's own status counts" "0 ---- 1 passed, 0 failed ---- 0" \
    "$rc $(tail -n 1 "$T/rp.out") $(grep -c '^PROBLEM' "$T/rp.out")"
  # The helper exits 127 at once, while t_slow runs for 1 s more, so `wait -n` names the helper
  # with status 127 and the reap collects no job.
  # shellcheck disable=SC2016 # shell text for the runner
  FAKE_DIR=$T RP_HARNESS="$T/fake" RP_LAUNCH_HOOK='(exit 127) &' "$BASH" "$HERE/run-parallel.sh" -j 1 t_slow >"$T/rp.out" 2>&1
  rc=$?
  chk "$name: a helper job that exits 127: the batch passes, no PROBLEM line" "0 ---- 1 passed, 0 failed ---- 0" \
    "$rc $(tail -n 1 "$T/rp.out") $(grep -c '^PROBLEM' "$T/rp.out")"
  # The hook waits until the job has set its TERM trap, stops it from outside (a job that stops
  # itself dies on a later TERM on Darwin, as in harness_exit_kills_run), waits until ps shows it
  # stopped, then sends TERM to the runner; each wait is at most 600 polls of 0.1 s. A stopped job
  # holds a TERM until it gets CONT, so without CONT the runner's wait would not return. timeout
  # bounds the runner, and its SIGKILL reaches the job too: both are in its group. The STOP goes
  # through the job spec that `jobs -lr` lists for "$launched", so it cannot reach a reused PID;
  # `-r` lists running jobs only, so an ended job gets no STOP, and the hook reads no translated
  # state word. The hook writes stopped-seen only if a poll saw the job stopped, and the check requires
  # it.
  # shellcheck disable=SC2016 # shell text for the runner
  "$STUB_REAL_TIMEOUT" -k 5 60 env FAKE_DIR="$T" RP_HARNESS="$T/fake" \
    RP_LAUNCH_HOOK='n=0; until [ -e "$FAKE_DIR/stopped-ready" ] || ((n >= 600)); do sleep 0.1; n=$((n + 1)); done
      j=$(jobs -lr | awk -v p="$launched" '\''$2 == p { print $1 }'\'' | tr -dc 0-9)
      if [[ -n $j ]] && kill -STOP "%$j"; then
        n=0; until [[ $(ps -o stat= -p "$launched") == T* ]] || ((n >= 600)); do sleep 0.1; n=$((n + 1)); done
        if ((n < 600)); then : >"$FAKE_DIR/stopped-seen"; fi
      fi
      kill -TERM $$' \
    "$BASH" "$HERE/run-parallel.sh" -j 1 t_stopped >"$T/rp.out" 2>&1
  rc=$?
  chk "$name: a TERM while a job is stopped: status 130, the hook saw the job stopped, and the job got TERM" "130 seen term" \
    "$rc $(if [[ -e $T/stopped-seen ]]; then echo seen; else echo unseen; fi) $(cat "$T/stopped-term" 2>/dev/null)"
  # The harness's own PATH holds the stubs, so the second harness gets the PATH it started with.
  env -i PATH="$HARNESS_PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" HARNESS_EXTRA_TESTS=t_no_such_function \
    "$BASH" "$HERE/test-db-switchover.sh" t_no_such_function >"$T/h.out" 2>&1 </dev/null
  rc=$?
  chk "$name: a registered name without a function fails the harness" \
    "1|FAIL: the registered test t_no_such_function has no function|---- 0 passed, 1 failed ----" \
    "$rc|$(grep '^FAIL: ' "$T/h.out")|$(grep '^---- ' "$T/h.out")"
}
# fixture_loop_abort: registered only through HARNESS_EXTRA_TESTS by t_harness_loop_abort.
fixture_loop_abort() {
  local z=08 v
  v=$((z))
  echo "fixture_loop_abort: unreachable $v"
}
# A second harness runs fixture_loop_abort, whose arithmetic error ends the test loop, and then
# t_usec_left, which therefore never runs.
t_harness_loop_abort() {
  local name=harness_loop_abort rc
  new_env
  env -i PATH="$HARNESS_PATH" HOME="$HOME" TMPDIR="${TMPDIR:-/tmp}" HARNESS_EXTRA_TESTS=fixture_loop_abort \
    "$BASH" "$HERE/test-db-switchover.sh" fixture_loop_abort t_usec_left >"$T/h.out" 2>&1 </dev/null
  rc=$?
  chk "$name: the aborted loop fails the harness, and the second test never ran" \
    "1|FAIL: only 0 of 2 tests finished: a shell error ended the test loop (see its message above)|---- 0 passed, 1 failed ----|0" \
    "$rc|$(grep '^FAIL: ' "$T/h.out")|$(grep '^---- ' "$T/h.out")|$(grep -c 'usec_left' "$T/h.out")"
}
# A second harness whose setup fails after the EXIT trap is set: a jq that exits 1 makes the
# derived pod lists fail. Its cleanup must run without errors and remove its temp root.
t_harness_setup_fails() {
  local name=harness_setup_fails rc
  new_env
  mkdir "$T/fakebin" "$T/tmp"
  printf '#!/bin/sh\nexit 1\n' >"$T/fakebin/jq"
  chmod +x "$T/fakebin/jq"
  env -i PATH="$T/fakebin:$HARNESS_PATH" HOME="$HOME" TMPDIR="$T/tmp" \
    "$BASH" "$HERE/test-db-switchover.sh" --list >"$T/h.out" 2>&1 </dev/null
  rc=$?
  chk "$name: status 1 and only the setup error" "1|cannot build the derived pod and endpoint lists" "$rc|$(paste -sd '|' "$T/h.out")"
  chk "$name: cleanup removed the temp root" "" "$(ls -A "$T/tmp")"
}
# Every abort point in the functions that decide the outcome, on four paths: the three sweep paths
# and h3, where the cleanup listing omits this run's marker and run-B's lookup fails after its rm.
t_abort_sweep() {
  local t0 path
  SAB_COUNT=''
  t0=$(now)
  sweep_shard_init abort_sweep
  export SW_ABORT=1
  for path in moved rollback row5 h3; do sab_path "$path"; done
  unset SW_ABORT
  echo "abort_sweep: runs per path:$SAB_COUNT${SWEEP_SHARD+; shard $SWEEP_SHARD}; $(($(now) - t0)) s" >&2
}

# A sampled sweep: every chosen N on three paths obeys the same rules; see sw_expect. The moved path
# also checks where the checkpoints run: each decision is followed by the command the design puts
# after it. No chosen N reaches move_pause after a failed poll, a failing move_stop, or a second
# signal inside guard_exit; t_guard_phases and the targeted signal tests cover the abort
# boundaries.
t_signal_sweep() {
  local t0
  SW_COUNT=''
  t0=$(now)
  sweep_shard_init signal_sweep
  sw_path moved 40 1 move_marker write_marker move_publish move_downtime move_takeover hap_delete move_lost_check move_cleanup sig_check
  sw_path rollback 10 1 move_marker write_marker move_publish
  sw_path row5 1000000 last move_cleanup finish_recorded
  echo "signal_sweep: commands:runs per path:$SW_COUNT${SWEEP_SHARD+; shard $SWEEP_SHARD}; $(($(now) - t0)) s" >&2
}

# A signal that arrives once finish has set the planned-exit flag leaves the planned line the only
# one, and the planned status stands.
t_signal_in_finish() {
  local where
  for where in before after; do
    move_env
    move_direct "$(fin_sig "$where")"
    expect_moved "signal_in_finish: SIGTERM $where the printf"
    chk_true "signal_in_finish: SIGTERM $where the printf was sent" test -e "$T/fin-sig"
  done
}

# Standalone: the call holds the maintenance lock. SIGKILL cannot be trapped.
t_killed_after_takeover() {
  new_env
  kill_on KILL taken
  run_sw mysql-move "$W"
  chk "killed_after_takeover: the script died of SIGKILL" 137 "$RC"
  chk "killed_after_takeover: no result line" 0 "$(wc -c <"$T/out" | tr -d ' ')"
  chk "killed_after_takeover: one takeover call" 1 "$(takeover_calls)"
  chk "killed_after_takeover: metric 1" 1 "$(metric active)"
  chk_true "killed_after_takeover: the lock is free at once" lock_free "$DBSW_LOCK_FILE"
  chk_true "killed_after_takeover: the marker is kept" test -f "$MARK/$NM_RUN_ID"
  chk_true "killed_after_takeover: the signal came from the kubectl stub" grep -q '/stubs/kubectl' "$T/kill-stub-cmd"
  chk_true "killed_after_takeover: the stub that sent the signal ends" wait_for 60 gone_pid "$(cat "$T/kill-stub" 2>/dev/null)"
  unset STUB_TRACE
  : >"$STUB_LOG"
  run_sw mysql-move "$W"
  expect_result "killed_after_takeover: the fresh same-run call" 20 stop marker-present
  chk "killed_after_takeover: the fresh call makes no kubectl call" 0 "$(kcalls)"
}

t_killed_after_first_haproxy_delete() {
  move_env
  kill_on KILL del1
  run_sw mysql-move "$W"
  chk "killed_after_first_haproxy_delete: the script died of SIGKILL" 137 "$RC"
  chk "killed_after_first_haproxy_delete: one delete" 1 "$(delete_calls)"
  chk_true "killed_after_first_haproxy_delete: the marker is kept" test -f "$MARK/$NM_RUN_ID"
  chk_true "killed_after_first_haproxy_delete: the signal came from the kubectl stub" grep -q '/stubs/kubectl' "$T/kill-stub-cmd"
  chk_true "killed_after_first_haproxy_delete: the stub that sent the signal ends" wait_for 60 gone_pid "$(cat "$T/kill-stub" 2>/dev/null)"
  unset STUB_TRACE
  : >"$STUB_LOG"
  run_sw mysql-check "$W"
  expect_result "killed_after_first_haproxy_delete: a fresh same-run mysql-check" 20 stop marker-present
  chk "killed_after_first_haproxy_delete: the fresh call makes no kubectl call" 0 "$(kcalls)"
}

# After the append of step 5.11, the script runs log_note, then the find of the marker listing in
# step 5.12, its first command. A find wrapper runs the kill hook first, so the kill lands after
# the append and before any marker removal.
t_result_before_marker_removed() {
  move_env
  kill_on KILL moved
  mkdir -p "$T/xbin"
  printf '#!/bin/sh\nsh %s\nexec %s "$@"\n' "'$T/kill.sh'" "$(command -v find)" >"$T/xbin/find"
  chmod +x "$T/xbin/find"
  PATH="$T/xbin:$PATH" run_sw mysql-move "$W"
  chk "result_before_marker_removed: the script died of SIGKILL" 137 "$RC"
  chk_true "result_before_marker_removed: the kill came from the hook" test -e "$T/kill-sent"
  chk "result_before_marker_removed: no result line on stdout" 0 "$(wc -c <"$T/out" | tr -d ' ')"
  chk "result_before_marker_removed: the results file holds the moved line only" "1 1" \
    "$(wc -l <"$(results_file)" | tr -d ' ') $(count '^result=moved ' "$(results_file)")"
  chk_true "result_before_marker_removed: the marker remains" test -f "$MARK/$NM_RUN_ID"
  chk "result_before_marker_removed: metric 1" 1 "$(metric active)"
}

# If a signal arrives during step 5.5, the handler records it and checkpoint 1 acts on it once the
# marker exists, whether the signal came before or right after the link. If the marker directory
# cannot be written, the planned exit 21 prints its stop line and consumes the recorded signal.
t_signal_around_marker_write() {
  local name
  name="signal_around_marker_write: SIGTERM before the link"
  move_env
  trace_on
  wd_wrap hook
  sig_wrap
  kill_on TERM any
  PATH="$T/xbin:$PATH" SCRIPT="$T/sw" run_sw mysql-move "$W"
  expect_unplanned "$name" move-marker "" "the call received SIGTERM" 0
  chk_true "$name: the signal came before the marker existed" test ! -e "$T/kill-sum"
  chk "$name: no takeover, no stub call after the signal" "0 0" "$(takeover_calls) $(after_kill)"
  name="signal_around_marker_write: SIGTERM, marker directory unwritable"
  move_env
  wd_wrap hook
  sig_wrap
  kill_on TERM any
  chmod 0500 "$MARK"
  PATH="$T/xbin:$PATH" SCRIPT="$T/sw" run_sw mysql-move "$W"
  chmod 0700 "$MARK"
  expect_result "$name" 21 stop marker-unpersisted
  chk_true "$name: the signal was sent" test -e "$T/kill-sent"
  chk "$name: no marker" "" "$(ls -A "$MARK")"
  chk "$name: the results file is empty" 0 "$(wc -c <"$(results_file)" | tr -d ' ')"
  name="signal_around_marker_write: SIGTERM right after the link"
  move_env
  trace_on
  wd_wrap
  sig_wrap
  kill_on TERM any
  # shellcheck disable=SC2016 # shell text for the wrapper
  post_wrap perl 'case "$*" in *"link("*) true ;; *) false ;; esac'
  PATH="$T/xbin:$PATH" SCRIPT="$T/sw" run_sw mysql-move "$W"
  expect_unplanned "$name" move-marker "" "the call received SIGTERM" 0
  chk "$name: the marker is unchanged since the signal" "$(cat "$T/kill-sum" 2>/dev/null || echo none)" "$(marker_sum)"
  chk "$name: no takeover" 0 "$(takeover_calls)"
}

# A signal right after this run's marker is removed (step 5.13, or the step 5.6 rollback) is
# recorded, and no checkpoint follows: the planned finish ends the call first, and its line is the
# only one.
t_signal_after_own_marker_removed() {
  local name
  name="signal_after_own_marker_removed: cleanup"
  move_env
  sig_wrap
  kill_on TERM any
  post_wrap rm "[ \"\$2\" = '$MARK/$NM_RUN_ID' ]"
  PATH="$T/xbin:$PATH" SCRIPT="$T/sw" run_sw mysql-move "$W"
  expect_moved "$name"
  chk_true "$name: the signal was sent" test -e "$T/kill-sent"
  name="signal_after_own_marker_removed: the step 5.6 rollback"
  move_env
  sig_wrap
  kill_on TERM any
  post_wrap rm "[ \"\$2\" = '$MARK/$NM_RUN_ID' ]"
  metric_fails_once_marked
  PATH="$T/xbin:$PATH" SCRIPT="$T/sw" run_sw mysql-move "$W"
  chmod 0700 "$T/metric"
  expect_result "$name" 10 skip metric-unpublished
  chk_true "$name: the signal was sent" test -e "$T/kill-sent"
  chk "$name: no marker, no takeover" "absent 0" "$(if [[ -e $MARK/$NM_RUN_ID ]]; then echo kept; else echo absent; fi) $(takeover_calls)"
}

# rm_dies MARKER: $T/xbin/rm removes its files; then, if it removed MARKER, it kills itself with
# SIGTERM, so the caller sees a signal status although the unlink happened.
rm_dies() {
  mkdir -p "$T/xbin"
  # shellcheck disable=SC2016 # shell text for the wrapper
  printf '#!/bin/sh\n%s "$@"\nrc=$?\nif [ "$rc" = 0 ] && [ "$2" = %s ]; then kill -TERM $$; fi\nexit "$rc"\n' \
    "$(command -v rm)" "'$1'" >"$T/xbin/rm"
  chmod +x "$T/xbin/rm"
}

# rm_relinks MARKER: $T/xbin/rm removes its files; then, if it removed MARKER, it puts a dangling
# symlink at that name and exits 1, so the name stays in the directory with no file behind it.
rm_relinks() {
  mkdir -p "$T/xbin"
  # shellcheck disable=SC2016 # shell text for the wrapper
  printf '#!/bin/sh\n%s "$@"\nrc=$?\nif [ "$rc" = 0 ] && [ "$2" = %s ]; then ln -s %s "$2"; exit 1; fi\nexit "$rc"\n' \
    "$(command -v rm)" "'$1'" "'$T/no-such-file'" >"$T/xbin/rm"
  chmod +x "$T/xbin/rm"
}
# If an rm unlinks a marker and then dies of a signal, the lookup after it finds the marker gone,
# so the removal counts. Cases: this run's marker in the cleanup and in the step-5.6 rollback, and
# another run's marker in the cleanup.
t_unlink_then_child_dies() {
  local name
  # A dangling symlink counts: the marker listing names it, so a later start finds a marker.
  name="unlink_then_child_dies: cleanup, a dangling link takes the name"
  move_env
  rm_relinks "$MARK/$NM_RUN_ID"
  PATH="$T/xbin:$PATH" run_sw mysql-move "$W"
  expect_result "$name" 20 stop marker-not-removed
  chk_true "$name: the dangling link is still there" test -L "$MARK/$NM_RUN_ID"
  name="unlink_then_child_dies: cleanup, this run's marker"
  move_env
  rm_dies "$MARK/$NM_RUN_ID"
  PATH="$T/xbin:$PATH" run_sw mysql-move "$W"
  expect_moved "$name"
  chk_true "$name: the log names the rm status" grep -qF 'rm of the stop marker of run run-A exited non-zero' "$T/log/runs/run-A.log"
  name="unlink_then_child_dies: cleanup, another run's marker"
  move_env
  touch "$MARK/run-B"
  rm_dies "$MARK/run-B"
  PATH="$T/xbin:$PATH" run_sw mysql-move "$W"
  expect_moved "$name"
  chk_true "$name: run-B is gone" test ! -e "$MARK/run-B"
  chk_true "$name: the log names the removal" grep -qF 'removed the stop marker of run run-B' "$T/log/runs/run-A.log"
  name="unlink_then_child_dies: the step 5.6 rollback"
  move_env
  write_metric 0 0
  metric_fails_once_marked
  rm_dies "$MARK/$NM_RUN_ID"
  PATH="$T/xbin:$PATH" run_sw mysql-move "$W"
  chmod 0700 "$T/metric"
  expect_result "$name" 10 skip metric-unpublished
  chk "$name: one stdout line, no marker, no takeover" "1 absent 0" \
    "$(wc -l <"$T/out" | tr -d ' ') $(if [[ -e $MARK/$NM_RUN_ID ]]; then echo kept; else echo absent; fi) $(takeover_calls)"
}

# at_cmd FUNCTION COMMAND ACTION: shell text for move_direct. A DEBUG trap (functrace) runs ACTION
# once in the call's own shell, before the first command of FUNCTION whose text starts with
# COMMAND. $T/at-cmd records that it ran.
at_cmd() {
  # shellcheck disable=SC2016 # shell text for move_direct
  printf 'set -o functrace\nAT_FN=%q AT_CMD=%q AT_TOP=$BASHPID\n%s' "$1" "$2" \
    'trap '"'"'if [[ $BASHPID == "$AT_TOP" && ${FUNCNAME[0]:-} == "$AT_FN" && $BASH_COMMAND == "$AT_CMD"* && ! -e $T/at-cmd ]]; then
      : >"$T/at-cmd"
      '"$3"'
    fi'"'"' DEBUG'
}

# The commands right after the cleanup's and the rollback's rm of this run's marker.
# shellcheck disable=SC2016 # the command's text, not an expansion
AT_OWN_LOOKUP='marker_state "$dir/$NM_RUN_ID"'
# shellcheck disable=SC2016 # the command's text, not an expansion
AT_ROLLBACK_LOOKUP='marker_state "$marker"'
pub_attempts() { count '^flock -w 10 ' "$STUB_LOG"; }
own_marker() { if [[ -e $MARK/$NM_RUN_ID || -L $MARK/$NM_RUN_ID ]]; then echo kept; else echo absent; fi; }
# expect_last_record NAME: one stdout line, equal byte for byte to the results file's last line.
expect_last_record() {
  chk "$1: one stdout line" 1 "$(wc -l <"$T/out" | tr -d ' ')"
  chk_true "$1: the stdout bytes are the results file's last line" cmp -s "$T/out" <(tail -n 1 "$(results_file)")
}

# lookup_fails_after_rm PATH [STATUS]: an rm wrapper leaves PATH in place and exits 1; once it has
# run, a perl wrapper ends each lstat of PATH with STATUS (default 2, as an EACCES or EIO lookup
# would) and prints nothing. Status 1 is what a failed redirection gives.
lookup_fails_after_rm() {
  rm_leaves "$1"
  probe_wrapper "$1" "[ -e '$T/rm-ran' ] && exit ${2:-2}"
}
# rm_leaves PATH: an rm wrapper on $T/xbin leaves PATH in place, writes $T/rm-ran and exits 1.
rm_leaves() {
  mkdir -p "$T/xbin"
  # shellcheck disable=SC2016 # shell text for the wrapper
  printf '#!/bin/sh\nfor a; do last=$a; done\nif [ "$last" = %s ]; then : >%s; exit 1; fi\nexec %s "$@"\n' \
    "'$1'" "'$T/rm-ran'" "$(command -v rm)" >"$T/xbin/rm"
  chmod +x "$T/xbin/rm"
}
# probe_wrapper PATH SH: a perl wrapper on $T/xbin that runs SH before each lstat probe of PATH,
# then runs the real perl.
probe_wrapper() {
  mkdir -p "$T/xbin"
  # shellcheck disable=SC2016 # shell text for the wrapper
  printf '#!/bin/sh\nfor a; do last=$a; done\ncase $2 in *lstat*) if [ "$last" = %s ]; then %s; fi ;; esac\nexec %s "$@"\n' \
    "'$1'" "$2" "$REAL_PERL" >"$T/xbin/perl"
  chmod +x "$T/xbin/perl"
}

# rm_then_gate PATH: an rm wrapper on $T/xbin runs the real rm, then writes $T/rm-ran if its last
# argument is PATH; a perl wrapper ends each lstat of PATH with status 2 once $T/rm-ran exists. So
# the rm removes PATH, and the lookup after it fails.
rm_then_gate() {
  mkdir -p "$T/xbin"
  # shellcheck disable=SC2016 # shell text for the wrapper
  printf '#!/bin/sh\nfor a; do last=$a; done\n%s "$@" || exit $?\nif [ "$last" = %s ]; then : >%s; fi\n' \
    "$(command -v rm)" "'$1'" "'$T/rm-ran'" >"$T/xbin/rm"
  chmod +x "$T/xbin/rm"
  probe_wrapper "$1" "[ -e '$T/rm-ran' ] && exit 2"
}
# A stop marker removal that a check cannot confirm. tests/fixtures/README.md gives each case's
# setup and expected result.
t_removal_unconfirmed() {
  local name where how want obs
  for where in rollback cleanup; do
    for how in gone kept other; do
      if [[ $where-$how == rollback-other ]]; then continue; fi
      name="removal_unconfirmed: $where $how"
      move_env
      if [[ $where == rollback ]]; then
        write_metric 0 0
        metric_fails_once_marked
      fi
      case $how in
      gone) rm_then_gate "$MARK/run-A" ;;
      kept) lookup_fails_after_rm "$MARK/run-A" ;;
      other)
        touch "$MARK/run-B"
        lookup_fails_after_rm "$MARK/run-B"
        ;;
      esac
      if [[ $how == other ]]; then
        # shellcheck disable=SC2016 # shell text for move_direct
        PATH="$T/xbin:$PATH" move_direct "$(at_cmd move_cleanup 'publish_metric after' 'rm -f "$METRIC.lock" && mkdir "$METRIC.lock"')"
        chk_true "$name: the hook ran" test -e "$T/at-cmd"
      else
        PATH="$T/xbin:$PATH" move_direct :
      fi
      unset STUB_MLOCK_PRE
      chmod 0700 "$T/metric"
      chk_true "$name: the rm ran" test -e "$T/rm-ran"
      case $where-$how in
      rollback-gone) want="cannot publish the stop metric; the final listing does not show the stop marker $MARK/run-A, but the lookup after its rm failed, so the script stops" ;;
      rollback-kept) want="cannot publish the stop metric, and the stop marker $MARK/run-A stays" ;;
      cleanup-gone) want="moved and recorded; the final listing shows no stop marker in $MARK, but the lookup after the rm of the stop marker of run run-A failed, so the script stops" ;;
      cleanup-kept | cleanup-other) want="moved and recorded, but a stop marker stays in $MARK" ;;
      esac
      if [[ $where == rollback ]]; then
        expect_result "$name" 20 stop marker-present
        chk "$name: step, takeover calls" "move-metric 0" "$(field step) $(takeover_calls)"
      else
        expect_result "$name" 20 stop marker-not-removed
        chk "$name: step" cleanup "$(field step)"
      fi
      chk "$name: the reason" "$want" "$(field_reason)"
      chk "$name: marker" "$(if [[ $how == gone ]]; then echo absent; else echo kept; fi)" "$(own_marker)"
      if [[ $how == other ]]; then chk_true "$name: run-B stays" test -e "$MARK/run-B"; fi
    done
  done
  name="removal_unconfirmed: the cleanup listing fails"
  move_env
  list_wrappers tail "$T/at-cmd"
  # shellcheck disable=SC2016 # shell text for move_direct
  PATH="$T/xbin:$PATH" move_direct "$(at_cmd move_cleanup list_markers 'rm -f "$MARK/run-A"')"
  chk_true "$name: the hook ran, the wrapper broke the list" test -e "$T/at-cmd" -a -e "$T/list-broken"
  expect_result "$name" 20 stop marker-not-removed
  expect_two_records "$name"
  chk "$name: the reason" "moved and recorded; the final listing shows no stop marker in $MARK, but the cleanup listing failed, so the script stops" "$(field_reason)"
  chk_true "$name: the log names the failed listing" grep -qF "cannot list $MARK, so the cleanup removes no stop marker" "$T/log/runs/run-A.log"
  chk "$name: no log line says that a marker stays" 0 "$(count stays "$T/log/runs/run-A.log")"
  for how in listed unlisted; do
    name="removal_unconfirmed: rollback, the lookup shows the marker after its rm, $how"
    move_env
    write_metric 0 0
    metric_fails_once_marked
    rm_leaves "$MARK/run-A"
    # shellcheck disable=SC2016 # shell text for move_direct
    if [[ $how == listed ]]; then
      PATH="$T/xbin:$PATH" move_direct "$(at_cmd move_publish 'publish_metric after' '"$REAL_PERL" -e "unlink shift or exit 1" "$MARK/run-A"')"
      want="cannot publish the stop metric; the final listing does not show the stop marker $MARK/run-A, but the lookup after its rm shows the marker, so the script stops"
    else
      # The read-only metric directory keeps a hook from replacing the lock file, so the gated
      # wrapper breaks the final listing instead.
      list_wrappers tail "$T/at-cmd"
      PATH="$T/xbin:$PATH" move_direct "$(at_cmd move_publish 'publish_metric after' :)"
      chk_true "$name: the wrapper broke the final listing" test -e "$T/list-broken"
      want="cannot publish the stop metric, and the stop marker $MARK/run-A stays"
    fi
    unset STUB_MLOCK_PRE
    chmod 0700 "$T/metric"
    chk_true "$name: the hook ran, the rm ran" test -e "$T/at-cmd" -a -e "$T/rm-ran"
    expect_result "$name" 20 stop marker-present
    chk "$name: step, takeover calls, marker" "move-metric 0 $(if [[ $how == listed ]]; then echo absent; else echo kept; fi)" \
      "$(field step) $(takeover_calls) $(own_marker)"
    chk "$name: the reason" "$want" "$(field_reason)"
  done
  name="removal_unconfirmed: cleanup other, this run's marker unlisted"
  move_env
  touch "$MARK/run-B"
  lookup_fails_after_rm "$MARK/run-B"
  # shellcheck disable=SC2016 # shell text for move_direct
  PATH="$T/xbin:$PATH" move_direct "$(at_cmd move_cleanup list_markers 'rm -f "$MARK/run-A"')"
  chk_true "$name: the hook ran, the rm ran" test -e "$T/at-cmd" -a -e "$T/rm-ran"
  expect_result "$name" 20 stop marker-not-removed
  chk "$name: the reason" "moved and recorded, but a stop marker stays in $MARK" "$(field_reason)"
  chk_true "$name: the log names the failed lookup" \
    grep -qF "cannot look up the stop marker of run run-B after its rm" "$T/log/runs/run-A.log"
  chk "$name: no log line says that this run's marker stays" 0 "$(count "this run's marker stays" "$T/log/runs/run-A.log")"
  for obs in other own; do
    for how in listed unlisted; do
      name="removal_unconfirmed: cleanup, the lookup shows the $obs marker after its rm, $how"
      move_env
      if [[ $obs == other ]]; then
        touch "$MARK/run-B"
        rm_leaves "$MARK/run-B"
        want="the lookup after the rm of the stop marker of run run-B shows it"
      else
        rm_leaves "$MARK/run-A"
        want="the lookup after the rm of the stop marker of run run-A shows it"
      fi
      # shellcheck disable=SC2016 # shell text for move_direct
      if [[ $how == listed ]]; then
        PATH="$T/xbin:$PATH" move_direct "$(at_cmd move_cleanup 'publish_metric after' '"$REAL_PERL" -e "unlink @ARGV" "$MARK/run-A" "$MARK/run-B"')"
        want="moved and recorded; the final listing shows no stop marker in $MARK, but $want, so the script stops"
      else
        list_wrappers tail "$T/at-cmd"
        PATH="$T/xbin:$PATH" move_direct "$(at_cmd move_cleanup 'publish_metric after' :)"
        chk_true "$name: the wrapper broke the final listing" test -e "$T/list-broken"
        want="moved and recorded, but a stop marker stays in $MARK"
      fi
      chk_true "$name: the hook ran, the rm ran" test -e "$T/at-cmd" -a -e "$T/rm-ran"
      expect_result "$name" 20 stop marker-not-removed
      chk "$name: step" cleanup "$(field step)"
      chk "$name: the reason" "$want" "$(field_reason)"
      chk_true "$name: the log says that the lookup after its rm shows the marker" \
        grep -qF "cannot remove the stop marker of run run-$(if [[ $obs == other ]]; then echo B; else echo A; fi): the lookup after its rm shows it" "$T/log/runs/run-A.log"
    done
  done
}
# A marker that an rm left behind, with a lookup that fails other than with ENOENT, counts as
# present at every removal and in the guard.
t_marker_lookup_fails() {
  local name
  name="marker_lookup_fails: the step 5.6 rollback"
  move_env
  write_metric 0 0
  metric_fails_once_marked
  lookup_fails_after_rm "$MARK/$NM_RUN_ID"
  PATH="$T/xbin:$PATH" run_sw mysql-move "$W"
  chmod 0700 "$T/metric"
  expect_result "$name" 20 stop marker-present
  chk "$name: step, takeover calls, marker" "move-metric 0 kept" "$(field step) $(takeover_calls) $(own_marker)"
  # The final listing names the marker, so the line says that it stays.
  chk "$name: the reason" "cannot publish the stop metric, and the stop marker $MARK/run-A stays" "$(field_reason)"
  name="marker_lookup_fails: cleanup, this run's marker"
  move_env
  lookup_fails_after_rm "$MARK/$NM_RUN_ID"
  PATH="$T/xbin:$PATH" run_sw mysql-move "$W"
  expect_result "$name" 20 stop marker-not-removed
  expect_two_records "$name"
  chk "$name: the marker" kept "$(own_marker)"
  name="marker_lookup_fails: cleanup, another run's marker"
  move_env
  touch "$MARK/run-B"
  lookup_fails_after_rm "$MARK/run-B"
  PATH="$T/xbin:$PATH" run_sw mysql-move "$W"
  expect_result "$name" 20 stop marker-not-removed
  expect_two_records "$name"
  chk "$name: both markers" "kept yes" "$(own_marker) $(if [[ -e $MARK/run-B ]]; then echo yes; fi)"
  # The cleanup listing showed this run's marker, and the loop ended before its rm.
  chk "$name: the reason" "moved and recorded, but a stop marker stays in $MARK" "$(field_reason)"
  # The probe exits 1 and prints nothing: only the printed word counts, so this is unknown too.
  name="marker_lookup_fails: probe exits 1, the step 5.6 rollback"
  move_env
  write_metric 0 0
  metric_fails_once_marked
  lookup_fails_after_rm "$MARK/$NM_RUN_ID" 1
  PATH="$T/xbin:$PATH" run_sw mysql-move "$W"
  chmod 0700 "$T/metric"
  expect_result "$name" 20 stop marker-present
  chk "$name: marker" kept "$(own_marker)"
  name="marker_lookup_fails: probe exits 1, cleanup"
  move_env
  lookup_fails_after_rm "$MARK/$NM_RUN_ID" 1
  PATH="$T/xbin:$PATH" run_sw mysql-move "$W"
  expect_result "$name" 20 stop marker-not-removed
  expect_two_records "$name"
  chk "$name: marker" kept "$(own_marker)"
  name="marker_lookup_fails: probe exits 1, clear-stop"
  new_env
  touch "$MARK/A"
  lookup_fails_after_rm "$MARK/A" 1
  PATH="$T/xbin:$PATH" run_sw clear-stop A
  chk "$name: exit 3, A kept" "3 yes" "$RC $(if [[ -e $MARK/A ]]; then echo yes; fi)"
  name="marker_lookup_fails: the guard after the cleanup rm"
  move_env
  lookup_fails_after_rm "$MARK/$NM_RUN_ID"
  PATH="$T/xbin:$PATH" move_direct "$(at_cmd move_cleanup "$AT_OWN_LOOKUP" 'exit 3')"
  chk_true "$name: the hook ran" test -e "$T/at-cmd"
  expect_result "$name" 20 stop unplanned-exit
  expect_last_record "$name"
  chk "$name: step, marker" "cleanup kept" "$(field step) $(own_marker)"
}

# A marker probe stalls and the standalone caller is SIGKILLed: unlocked replaces the substitution
# shell with the probe, so no shell is left holding the lock fd.
t_probe_stalled_caller_killed() {
  local name="probe_stalled_caller_killed" pid reader
  new_env
  touch "$MARK/A"
  probe_wrapper "$MARK/A" "$(stall_sh perl)"
  mkfifo "$T/pipe"
  (
    cat "$T/pipe" >"$T/out"
    : >"$T/eof"
  ) &
  reader=$!
  PATH="$T/xbin:$PATH" "$SCRIPT" clear-stop A >"$T/pipe" 2>"$T/err" &
  pid=$!
  chk_true "$name: the probe stalls" wait_for 60 test -e "$T/perl.stalled"
  kill -KILL "$pid"
  wait "$pid" 2>/dev/null
  # clear-stop points fd 1 at /dev/null, so EOF shows only that no process keeps the caller's
  # stdout; the lock check is the one that catches a nested probe shell.
  chk_true "$name: no process keeps the caller's stdout" wait_for 30 test -e "$T/eof"
  chk_true "$name: the lock is free while the probe runs" lock_free "$DBSW_LOCK_FILE"
  chk_true "$name: the probe still runs" alive perl
  release_stalls
  chk_true "$name: no stall watchdog fired" test ! -e "$T/k/sync-failed"
  wait "$reader" 2>/dev/null
}

# stall_sh ROLE: shell text for a wrapper that records "ROLE <pid>", writes $T/ROLE.stalled and
# waits for the release file. Only the release ends the wait normally. If it never comes within
# STALL_TICKS tenths of a second (default 1200), the wrapper writes $T/k/sync-failed and exits 1
# without running the real command, so a lost synchronization fails the test instead of passing.
stall_sh() {
  # shellcheck disable=SC2016 # shell text for the wrapper
  printf 'echo "%s $$" >>%s; : >%s; i=0; while [ ! -e %s ]; do if [ $i -ge %s ]; then : >%s; exit 1; fi; sleep 0.1; i=$((i + 1)); done' \
    "$1" "'$T/k/stall.pids'" "'$T/$1.stalled'" "'$T/k/release'" "${STALL_TICKS:-1200}" "'$T/k/sync-failed'"
}
# rm_stall PATH: an rm wrapper on $T/xbin that stalls (stall_sh rm) for PATH, then runs the real rm.
rm_stall() {
  mkdir -p "$T/xbin"
  # shellcheck disable=SC2016 # shell text for the wrapper
  printf '#!/bin/sh\nfor a; do last=$a; done\nif [ "$last" = %s ]; then %s; fi\nexec %s "$@"\n' \
    "'$1'" "$(stall_sh rm)" "$(command -v rm)" >"$T/xbin/rm"
  chmod +x "$T/xbin/rm"
}
# link_stall: a perl wrapper on $T/xbin that stalls (stall_sh link) for the marker link, then runs
# the real perl. Every other perl call passes through.
link_stall() {
  mkdir -p "$T/xbin"
  # shellcheck disable=SC2016 # shell text for the wrapper
  printf '#!/bin/sh\ncase "$*" in *"link("*) %s ;; esac\nexec %s "$@"\n' "$(stall_sh link)" "'$REAL_PERL'" >"$T/xbin/perl"
  chmod +x "$T/xbin/perl"
}
# stalled_child_killed NAME ROLE ARGS...: runs the standalone script with ARGS, stdout to a FIFO,
# until the stalled ROLE child runs, then SIGKILLs the script. The child must not keep the
# caller's stdout, and it must keep the lock until it ends. If RETRY is set, a same-ID call made
# while the child runs must wait at check 6 and refuse "lock busy" once the test releases its
# flock (STUB_FLOCK_RELEASE), so the clock does not decide where it ends.
stalled_child_killed() {
  local name=$1 role=$2 pid reader blocked rpid
  shift 2
  mkfifo "$T/pipe"
  (
    cat "$T/pipe" >"$T/out"
    : >"$T/eof"
  ) &
  reader=$!
  PATH="$T/xbin:$PATH" "$SCRIPT" "$@" >"$T/pipe" 2>"$T/err" &
  pid=$!
  chk_true "$name: the $role stalls" wait_for 120 test -e "$T/$role.stalled"
  kill -KILL "$pid"
  wait "$pid" 2>/dev/null
  chk_true "$name: the caller's stdout reaches EOF while the $role runs" wait_for 30 test -e "$T/eof"
  chk_true "$name: the $role still runs" alive "$role"
  chk_true "$name: the stalled $role keeps the lock" lock_held "$DBSW_LOCK_FILE"
  chk "$name: no stdout bytes" 0 "$(wc -c <"$T/out" | tr -d ' ')"
  if [[ -n ${RETRY:-} ]]; then
    blocked=$(count '^flock-blocked ' "$STUB_LOG")
    DBSW_DEADLINE_AT=$(($(now) + 600)) STUB_FLOCK_RELEASE="$T/k/retry-release" STUB_SYNC_FAILED="$T/k/sync-failed" \
      "$SCRIPT" "$@" >"$T/out" 2>"$T/err" &
    rpid=$!
    chk_true "$name: the retry waits at check 6" wait_for 120 blocked_more "$blocked"
    chk_true "$name: the $role still runs while the retry waits" alive "$role"
    chk_true "$name: the $role still keeps the lock while the retry waits" lock_held "$DBSW_LOCK_FILE"
    : >"$T/k/retry-release"
    wait "$rpid"
    RC=$?
    expect_refusal "$name: the retry refuses lock busy at check 6" 2 "lock busy"
  fi
  release_stalls
  chk_true "$name: the $role has ended" wait_for 60 all_gone "$role"
  chk_true "$name: the lock is free once the $role has ended" wait_for 30 lock_free "$DBSW_LOCK_FILE"
  chk_true "$name: no wrapper watchdog fired" test ! -e "$T/k/sync-failed"
  wait "$reader" 2>/dev/null
}
# blocked_more N: the stub log holds more than N flock-blocked lines.
blocked_more() { (($(count '^flock-blocked ' "$STUB_LOG") > $1)); }
# A marker rm stalls and the standalone caller is SIGKILLed, at each of the four rm sites (this
# run's marker, clear-stop, another run's marker, the rollback): fd 1 points at /dev/null, so the rm
# holds no copy of the caller's stdout, and it keeps the lock, so no later call reuses the path.
t_cleanup_rm_stalled_caller_killed() {
  new_env
  rm_stall "$MARK/$NM_RUN_ID"
  stalled_child_killed "cleanup_rm_stalled_caller_killed: mysql-move" rm mysql-move "$W"
  new_env
  touch "$MARK/A"
  rm_stall "$MARK/A"
  stalled_child_killed "cleanup_rm_stalled_caller_killed: clear-stop" rm clear-stop A
  # new_env, not move_env: the standalone call must take the lock itself.
  new_env
  touch "$MARK/run-B"
  rm_stall "$MARK/run-B"
  stalled_child_killed "cleanup_rm_stalled_caller_killed: other run's marker" rm mysql-move "$W"
  new_env
  write_metric 0 0
  metric_fails_once_marked
  rm_stall "$MARK/$NM_RUN_ID"
  stalled_child_killed "cleanup_rm_stalled_caller_killed: rollback" rm mysql-move "$W"
  chmod 0700 "$T/metric"
}
# The marker link stalls and the standalone caller is SIGKILLed: the link keeps the lock, so a
# same-ID retry cannot pass check 6 while the link can still create the marker.
t_marker_link_stalled_caller_killed() {
  new_env
  # Between the stall and the release the harness waits up to 30 s and 120 s, and the retry's
  # flock up to its 300 s watchdog: the link's watchdog must outlast all three.
  STALL_TICKS=6000 link_stall
  RETRY=1 stalled_child_killed "marker_link_stalled_caller_killed" link mysql-move "$W"
}
# sync_check [REPORT]: for each sync-failed file a stub, wrapper or holder watchdog wrote in any
# test directory, calls REPORT (default bad) with a message that names the test that made the
# directory, then renames the file to sync-failed.seen so it is reported once. The main loop runs
# it after each test, so a watchdog that fires after its test ended fails the next check.
sync_check() {
  local f d
  for f in "$ROOT"/t.*/sync-failed "$ROOT"/t.*/k/sync-failed; do
    if [[ ! -e $f ]]; then continue; fi
    d=${f%/sync-failed}
    d=${d%/k}
    mv -f "$f" "$f.seen"
    "${1:-bad}" "${ENV_TEST[$d]:-?}: a watchdog wrote $f, possibly after the test ended"
  done
}
# A watchdog file in an earlier test's directory is reported once, under that test's name.
t_sync_check() {
  local name="sync_check" d reports=()
  # shellcheck disable=SC2329 # called through sync_check
  note_hit() { reports+=("$1"); }
  new_env
  d=$T
  chk "$name: new_env records the test that made the directory" t_sync_check "${ENV_TEST[$d]}"
  ENV_TEST[$d]=t_earlier
  new_env
  : >"$d/k/sync-failed"
  sync_check note_hit
  sync_check note_hit
  chk "$name: one report, under the earlier test's name" "1 t_earlier" "${#reports[@]} ${reports[0]%%:*}"
  chk_true "$name: the file is renamed" test -e "$d/k/sync-failed.seen" -a ! -e "$d/k/sync-failed"
}
# The stall wrappers' watchdog: without a release, the wrapper writes sync-failed, exits non-zero
# and leaves the file in place.
t_stall_watchdog() {
  local name="stall_watchdog" rc
  new_env
  : >"$T/victim"
  STALL_TICKS=3 rm_stall "$T/victim"
  "$T/xbin/rm" -f -- "$T/victim" 2>/dev/null
  rc=$?
  chk "$name: exit, sync-failed, the file" "1 yes yes" \
    "$rc $(if [[ -e $T/k/sync-failed ]]; then echo yes; fi) $(if [[ -e $T/victim ]]; then echo yes; fi)"
  # This watchdog fired on purpose; sync_check must not report it.
  mv -f "$T/k/sync-failed" "$T/k/sync-failed.seen"
}

# The maintenance lock is busy and the standalone caller is SIGKILLed while its flock waits: the
# waiting flock must not keep the caller's stdout. The flock stub is a perl process, the direct
# child of the script. STUB_FLOCK_RELEASE makes the test's release end its wait, so its -w cannot
# end it before the checks; its watchdog writes sync-failed.
t_lock_wait_caller_killed() {
  local name="lock_wait_caller_killed" pid reader child
  new_env
  hold_lock "$DBSW_LOCK_FILE" release
  mkfifo "$T/pipe"
  (
    cat "$T/pipe" >"$T/out"
    : >"$T/eof"
  ) &
  reader=$!
  STUB_FLOCK_RELEASE="$T/k/release" STUB_SYNC_FAILED="$T/k/sync-failed" "$SCRIPT" mysql-move "$W" >"$T/pipe" 2>"$T/err" &
  pid=$!
  chk_true "$name: the flock waits" wait_for 60 grep -q '^flock-blocked ' "$STUB_LOG"
  child=$(pgrep -P "$pid" -f flock | head -n 1)
  echo "flock $child" >>"$T/k/stall.pids"
  kill -KILL "$pid"
  wait "$pid" 2>/dev/null
  chk_true "$name: the caller's stdout reaches EOF while the flock waits" wait_for 30 test -e "$T/eof"
  chk_true "$name: the flock still waits" alive flock
  release_stalls
  chk_true "$name: the release ends the flock" wait_for 60 gone_pid "${child:-0}"
  chk_true "$name: the holder still keeps the lock" lock_held "$DBSW_LOCK_FILE"
  chk "$name: the waiter never took the lock" 0 "$(grep -cxF "flock-acquired @$DBSW_LOCK_FILE" "$STUB_LOG")"
  chk_true "$name: no watchdog fired" test ! -e "$T/k/sync-failed"
  : >"$T/release-lock"
  wait "$reader" 2>/dev/null
}

# guard_exit takes its line from the recorded row-5 line, else from the phase and a probe of this
# run's marker. Each case aborts with exit 3 (or a signal before a checkpoint) at a phase boundary.
# shellcheck disable=SC2016 # shell text for move_direct
t_guard_phases() {
  local name how abort="the call exited with status 3 outside its result line"
  for how in 'exit 3' 'kill -TERM $BASHPID'; do
    name="guard_phases: after the marker link, $how"
    move_env
    move_direct "$(at_cmd write_marker 'WM_LINKED=1' "$how")"
    chk_true "$name: the hook ran" test -e "$T/at-cmd"
    expect_result "$name" 20 stop unplanned-exit
    expect_last_record "$name"
    chk "$name: step, marker, takeover calls" "move-marker kept 0" "$(field step) $(own_marker) $(takeover_calls)"
  done
  chk "guard_phases: after the marker link, the TERM reason" "the call received SIGTERM" "$(field_reason)"
  name="guard_phases: exit at the step 5.6 finish, marker gone"
  move_env
  export STUB_MLOCK_PRE="rm -f '$MARK/run-A'"
  move_direct "$(at_cmd move_publish 'finish ' 'exit 3')"
  chk_true "$name: the hook ran" test -e "$T/at-cmd"
  expect_result "$name" 21 stop marker-unpersisted
  expect_last_record "$name"
  chk "$name: step, from=, reason" "move-metric main-mysql-mysql-0 the stop marker of run run-A is absent: $abort" \
    "$(field step) $(field from) $(field_reason)"
  # field prints nothing for a missing field too, so the line must hold the empty field itself.
  chk_true "$name: an empty to= field before the takeover" grep -q ' from=main-mysql-mysql-0 to= step=' "$T/out"
  chk "$name: marker, takeover calls" "absent 0" "$(own_marker) $(takeover_calls)"
  name="guard_phases: TERM before the cleanup listing, marker gone"
  move_env
  move_direct "$(at_cmd move_cleanup list_markers 'rm -f "$MARK/run-A"; kill -TERM $BASHPID')"
  chk_true "$name: the hook ran" test -e "$T/at-cmd"
  expect_moved "$name"
  chk "$name: publication attempts" 3 "$(pub_attempts)"
  chk_true "$name: the log names the missing marker" grep -qF "the cleanup listing does not show this run's marker" "$T/log/runs/run-A.log"
  name="guard_phases: exit after the row-5 append"
  move_env
  mkdir "$MARK/run-B"
  move_direct "$(at_cmd finish_recorded 'finish ' 'exit 3')"
  chk_true "$name: the hook ran" test -e "$T/at-cmd"
  expect_result "$name" 20 stop marker-not-removed
  expect_two_records "$name"
  name="guard_phases: exit before the row-5 append"
  move_env
  mkdir "$MARK/run-B"
  move_direct "$(at_cmd finish_recorded append_result 'exit 3')"
  chk_true "$name: the hook ran" test -e "$T/at-cmd"
  expect_result "$name" 20 stop marker-not-removed
  expect_two_records "$name"
  expect_last_record "$name"
  chk "$name: the guard logs the recorded stop" 1 \
    "$(grep -cE ' step=cleanup decision=stop reason="marker-not-removed: .+; the call exited with status 3 outside its result line"$' "$T/err")"
  name="guard_phases: exit after a failed row-5 append"
  move_env
  mkdir "$MARK/run-B"
  move_direct 'set -o functrace
  AT_TOP=$BASHPID
  trap '"'"'if [[ $BASHPID == "$AT_TOP" && ${FUNCNAME[0]:-} == finish_recorded ]]; then
      case $BASH_COMMAND in
      append_result*) chmod 0400 "$RESULTS_FILE" ;;
      "finish "*) : >"$T/at-cmd"; exit 3 ;;
      esac
    fi'"'"' DEBUG'
  chmod 0600 "$(results_file)"
  chk_true "$name: the hook ran" test -e "$T/at-cmd"
  expect_result "$name" 20 stop marker-not-removed
  chk "$name: the results file holds only the moved line" 1 "$(wc -l <"$(results_file)" | tr -d ' ')"
  chk_true "$name: the log names the failed append" grep -qF "cannot append the stop line" "$T/log/runs/run-A.log"
  for how in 'finish moved' 'finish skip'; do
    name="guard_phases: exit at the planned $how, after its publication"
    move_env
    if [[ $how == 'finish skip' ]]; then
      export STUB_MLOCK_PRE="if [ -e '$MARK/run-A' ]; then chmod 0500 '$T/metric'; else chmod 0700 '$T/metric'; fi"
      move_direct "$(at_cmd move_publish "$how" 'exit 3')"
      chmod 0700 "$T/metric"
      expect_result "$name" 10 skip metric-unpublished
    else
      move_direct "$(at_cmd move_cleanup "$how" 'exit 3')"
      expect_moved "$name"
    fi
    chk_true "$name: the hook ran" test -e "$T/at-cmd"
    chk "$name: publication attempts, metric" "3 0" "$(pub_attempts) $(metric active)"
  done
  name="guard_phases: the planned finish's own print fails"
  move_env
  move_direct "$(at_cmd finish printf 'exec {RESULT_FD}>&-')"
  chk_true "$name: the hook ran" test -e "$T/at-cmd"
  chk "$name: exit 1, no stdout" "1 0" "$RC $(wc -c <"$T/out" | tr -d ' ')"
  name="guard_phases: listing omits this run's marker, run-B stays, exit before the publication"
  move_env
  touch "$MARK/run-B"
  lookup_fails_after_rm "$MARK/run-B"
  PATH="$T/xbin:$PATH" move_direct 'set -o functrace
  AT_TOP=$BASHPID
  trap '"'"'if [[ $BASHPID == "$AT_TOP" && ${FUNCNAME[0]:-} == move_cleanup ]]; then
      case $BASH_COMMAND in
      list_markers) rm -f "$MARK/$NM_RUN_ID" ;;
      "publish_metric after") : >"$T/at-cmd"; exit 3 ;;
      esac
    fi'"'"' DEBUG'
  chk_true "$name: the hook ran" test -e "$T/at-cmd"
  expect_result "$name" 20 stop unplanned-exit
  expect_last_record "$name"
  chk "$name: run-B kept, this run's marker absent" "yes absent" "$(if [[ -e $MARK/run-B ]]; then echo yes; fi) $(own_marker)"
  # The cleanup removed this run's marker, then the guard's own probe of it fails: the guard
  # cannot tell, so it stops. The wrapper fires only after the hook's gate file exists.
  name="guard_phases: cleaned, the guard's probe fails"
  move_env
  probe_wrapper "$MARK/$NM_RUN_ID" "[ -e '$T/gate' ] && exit 2"
  PATH="$T/xbin:$PATH" move_direct "$(at_cmd move_cleanup 'publish_metric after' ': >"$T/gate"; exit 3')"
  chk_true "$name: the hook ran" test -e "$T/at-cmd"
  expect_result "$name" 20 stop unplanned-exit
  expect_two_records "$name"
  chk "$name: this run's marker" absent "$(own_marker)"
  name="guard_phases: exit before the cleanup's publication"
  move_env
  move_direct "$(at_cmd move_cleanup 'publish_metric after' 'exit 3')"
  chk_true "$name: the hook ran" test -e "$T/at-cmd"
  expect_moved "$name"
  chk "$name: publication attempts" 3 "$(pub_attempts)"
  name="guard_phases: exit before the rollback's publication"
  move_env
  export STUB_MLOCK_PRE="if [ -e '$MARK/run-A' ]; then chmod 0700 '$T/metric'; printf 'node_maintenance_db_switchover_stop_active 1\n' >'$METRIC'; chmod 0500 '$T/metric'; else chmod 0700 '$T/metric'; fi"
  move_direct "$(at_cmd move_publish 'publish_metric after' 'exit 3')"
  chmod 0700 "$T/metric"
  chk_true "$name: the hook ran" test -e "$T/at-cmd"
  expect_result "$name" 10 skip metric-unpublished
  chk "$name: marker, metric, publication attempts" "absent 0 3" "$(own_marker) $(metric active) $(pub_attempts)"
  name="guard_phases: exit after the cleanup rm"
  move_env
  move_direct "$(at_cmd move_cleanup "$AT_OWN_LOOKUP" 'exit 3')"
  chk_true "$name: the hook ran" test -e "$T/at-cmd"
  expect_moved "$name"
  chk "$name: publication attempts" 3 "$(pub_attempts)"
  name="guard_phases: exit after the rollback rm"
  move_env
  # Step 5.6 finds the metric at 1 and fails; once the marker is gone, a publication succeeds.
  export STUB_MLOCK_PRE="if [ -e '$MARK/run-A' ]; then chmod 0700 '$T/metric'; printf 'node_maintenance_db_switchover_stop_active 1\n' >'$METRIC'; chmod 0500 '$T/metric'; else chmod 0700 '$T/metric'; fi"
  move_direct "$(at_cmd move_publish "$AT_ROLLBACK_LOOKUP" 'exit 3')"
  chmod 0700 "$T/metric"
  chk_true "$name: the hook ran" test -e "$T/at-cmd"
  expect_result "$name" 10 skip metric-unpublished
  chk "$name: step, marker, takeover calls, results file" "move-metric absent 0 none" \
    "$(field step) $(own_marker) $(takeover_calls) $(if [[ -s $(results_file) ]]; then echo some; else echo none; fi)"
  chk "$name: metric 0, publication attempts" "0 3" "$(metric active) $(pub_attempts)"
  name="guard_phases: the print fails after the cleanup rm"
  move_env
  move_direct "$(at_cmd move_cleanup "$AT_OWN_LOOKUP" 'exec {RESULT_FD}>&-; exit 3')"
  chk_true "$name: the hook ran" test -e "$T/at-cmd"
  chk "$name: exit 1, no stdout, marker" "1 0 absent" "$RC $(wc -c <"$T/out" | tr -d ' ') $(own_marker)"
  chk "$name: the guard still publishes: attempts, metric" "3 0" "$(pub_attempts) $(metric active)"
}

# Two signals before one checkpoint: the stop names the first.
t_first_signal_kept() {
  local name="first_signal_kept"
  move_env
  # shellcheck disable=SC2016 # the command's text, not an expansion
  sig_direct "$(at_cmd move_takeover 'started=$(epoch)' 'kill -HUP $BASHPID; kill -TERM $BASHPID')"
  chk_true "$name: the hook ran" test -e "$T/at-cmd"
  expect_result "$name" 20 stop unplanned-exit
  chk "$name: step, takeover calls" "takeover 0" "$(field step) $(takeover_calls)"
  chk_true "$name: the reason names SIGHUP" grep -qF 'reason="the call received SIGHUP"' "$T/out"
  chk_true "$name: the marker is kept" test -e "$MARK/$NM_RUN_ID"
}
# After this run's marker is unlinked, a failed diagnostic write does not replace the planned
# outcome. The hook runs right after the rm returns, before the lookup, and closes stderr, so
# every later log write to stderr fails.
t_abort_after_unlink() {
  local name
  name="abort_after_unlink: cleanup, stderr closed"
  move_env
  move_direct "$(at_cmd move_cleanup "$AT_OWN_LOOKUP" 'exec 2>&-')"
  chk_true "$name: the hook ran" test -e "$T/at-cmd"
  expect_moved "$name"
  chk_true "$name: the log goes on after the failed writes" grep -qF 'removed the stop marker of run run-A' "$T/log/runs/run-A.log"
  name="abort_after_unlink: rollback, stderr closed"
  move_env
  write_metric 0 0
  metric_fails_once_marked
  move_direct "$(at_cmd move_publish "$AT_ROLLBACK_LOOKUP" 'exec 2>&-')"
  chmod 0700 "$T/metric"
  chk_true "$name: the hook ran" test -e "$T/at-cmd"
  expect_result "$name" 10 skip metric-unpublished
  chk_true "$name: the log goes on after the failed writes" grep -qF 'removed the stop marker' "$T/log/runs/run-A.log"
  # The same exit before the unlink: the marker still exists, so the guard's stop applies.
  name="abort_after_unlink: cleanup, exit before the rm"
  move_env
  # shellcheck disable=SC2016 # the command's text, not an expansion
  move_direct "$(at_cmd move_cleanup 'withlock rm -- "$dir/$NM_RUN_ID"' 'exit 3')"
  chk_true "$name: the hook ran" test -e "$T/at-cmd"
  expect_result "$name" 20 stop unplanned-exit
  chk_true "$name: the marker is kept" test -e "$MARK/$NM_RUN_ID"
}

# The signal comes while hap_delete's jq writes the DeleteOptions with fd 1 redirected to a file.
# The stop line must still reach the caller's stdout.
t_signal_in_redirected_helper() {
  local name="signal_in_redirected_helper"
  move_env
  trace_on
  wd_wrap
  sig_wrap
  kill_on TERM any
  # shellcheck disable=SC2016 # shell text for the wrapper
  pre_wrap jq 'case "$*" in *DeleteOptions*) true ;; *) false ;; esac'
  PATH="$T/xbin:$PATH" SCRIPT="$T/sw" run_sw mysql-move "$W"
  expect_unplanned "$name" haproxy main-mysql-mysql-1 "the call received SIGTERM" 1
  chk "$name: no delete" 0 "$(delete_calls)"
}

# Step 5.6 must see this run's marker before the takeover: a failed listing, or a listing without
# the marker, exits 21 with no takeover.
t_marker_unconfirmed_at_publish() {
  local name="marker_unconfirmed_at_publish: the listing fails"
  move_env
  export STUB_MLOCK_PRE="if [ -e '$MARK/run-A' ] && [ ! -e '$T/mlock-once' ]; then : >'$T/mlock-once'; chmod 0000 '$MARK'; fi"
  run_sw mysql-move "$W"
  chmod 0700 "$MARK"
  expect_result "$name" 21 stop marker-unpersisted
  chk "$name: step, from=, takeover calls" "move-metric main-mysql-mysql-0 0" "$(field step) $(field from) $(takeover_calls)"
  chk_true "$name: the reason" grep -qF 'could not list the marker directory' "$T/out"
  chk_true "$name: the marker is kept" test -f "$MARK/run-A"
  chk "$name: metric 1" 1 "$(metric active)"
  name="marker_unconfirmed_at_publish: the marker is gone at the listing"
  move_env
  export STUB_MLOCK_PRE="rm -f '$MARK/run-A'"
  run_sw mysql-move "$W"
  expect_result "$name" 21 stop marker-unpersisted
  chk "$name: step, from=, takeover calls" "move-metric main-mysql-mysql-0 0" "$(field step) $(field from) $(takeover_calls)"
  chk_true "$name: the reason" grep -qF 'did not list the stop marker of run run-A' "$T/out"
  chk "$name: metric 0" 0 "$(metric active)"
  # A signal after the listing that missed the marker: during the metric rename, and right before
  # the exit-21 finish. The planned 21 stands.
  # Check 3 publishes before the marker exists, so the wrapper fires only after step 5.6's lock
  # call has removed the marker.
  name="marker_unconfirmed_at_publish: SIGTERM during the rename"
  move_env
  export STUB_MLOCK_PRE="if [ -e '$MARK/run-A' ]; then rm -f '$MARK/run-A'; : >'$T/marker-gone'; fi"
  sig_wrap
  kill_on TERM any
  pre_wrap perl "[ -e '$T/marker-gone' ] && case \"\$*\" in *rename*) true ;; *) false ;; esac"
  PATH="$T/xbin:$PATH" SCRIPT="$T/sw" run_sw mysql-move "$W"
  chk_true "$name: the signal was sent" test -e "$T/kill-sent"
  expect_unconfirmed_21 "$name"
  name="marker_unconfirmed_at_publish: SIGTERM before the finish"
  move_env
  export STUB_MLOCK_PRE="rm -f '$MARK/run-A'"
  move_direct "$(fin_sig before move_publish 'finish ')"
  chk_true "$name: the signal was sent" test -e "$T/fin-sig"
  expect_unconfirmed_21 "$name"
}
# expect_unconfirmed_21 NAME: exit 21 marker-unpersisted at step 5.6 with one stdout line; no
# result in the results file, no marker, no takeover, metric 0.
expect_unconfirmed_21() {
  expect_result "$1" 21 stop marker-unpersisted
  chk "$1: one stdout line, step, from=" "1 move-metric main-mysql-mysql-0" "$(wc -l <"$T/out" | tr -d ' ') $(field step) $(field from)"
  chk_true "$1: the reason" grep -qF 'did not list the stop marker of run run-A' "$T/out"
  chk_true "$1: no line in the results file" test ! -s "$(results_file)"
  chk "$1: no marker, no takeover, metric 0" "absent 0 0" \
    "$(if [[ -e $MARK/$NM_RUN_ID ]]; then echo kept; else echo absent; fi) $(takeover_calls) $(metric active)"
}

# If a signal arrives after the row-5 append, the planned finish consumes it: the results file
# holds the moved line and one stop.
t_signal_in_row5() {
  local name="signal_in_row5"
  move_env
  mkdir "$MARK/run-B"
  move_direct "$(fin_sig before finish_recorded 'finish ')"
  expect_result "$name" 20 stop marker-not-removed
  chk_true "$name: SIGTERM was sent between the append and finish" test -e "$T/fin-sig"
  expect_two_records "$name"
}

# A snapshot that names one pod twice is invalid, so the move never selects one HAProxy pod twice.
t_snapshot_duplicate_pod() {
  local name kind pod other
  while read -r kind pod other; do
    name="snapshot_duplicate_pod: $kind"
    move_env
    # shellcheck disable=SC2016 # a jq program, not shell
    jq_fx pods "" '(.items | map(select(.metadata.name == $p))[0]) as $e
      | .items |= map(if .metadata.name == $o then $e else . end)' --arg p "$pod" --arg o "$other"
    run_sw mysql-move "$W"
    expect_skip "$name" cannot-read
    chk_true "$name: the reason names the pod" grep -qF "names the $kind pod $pod twice" "$T/out"
    chk "$name: no takeover" 0 "$(takeover_calls)"
  done <<'CASES'
HAProxy main-mysql-haproxy-0 main-mysql-haproxy-1
MySQL main-mysql-mysql-0 main-mysql-mysql-1
CASES
}

# snap_ip POD: the pod's IP in the default snapshot.
# shellcheck disable=SC2016 # a jq program, not shell
snap_ip() { jq -r --arg p "$1" '.items[] | select(.metadata.name == $p) | .status.podIP' "$FIX/pods.json"; }

# The final pod list shows a MySQL pod with an IP other than the snapshot's, while the
# EndpointSlice and HAProxy reads still match the snapshot IPs.
t_final_check_pod_ip() {
  local name pod
  for pod in main-mysql-mysql-1 main-mysql-mysql-0; do
    name="final_check_pod_ip: $pod"
    move_env
    trace_on
    st_pod del2 "" "$pod" '.status.podIP = "10.42.9.99"'
    run_sw mysql-move "$W"
    expect_post_stop "$name" final-check main-mysql-mysql-0 main-mysql-mysql-1 1 2
    chk "$name: the reason names the pod and both IPs" \
      "the pod IP of $pod is '10.42.9.99', not the snapshot IP '$(snap_ip "$pod")'" "$(field_reason)"
  done
  pod=main-mysql-mysql-1
  name="final_check_pod_ip: $pod absent"
  move_env
  trace_on
  # shellcheck disable=SC2016 # a jq program, not shell
  st_jq del2 pods "" 'del(.items[] | select(.metadata.name == $p))' --arg p "$pod"
  run_sw mysql-move "$W"
  expect_post_stop "$name" final-check main-mysql-mysql-0 main-mysql-mysql-1 1 2
  chk "$name: the reason says absent" "the pod IP of $pod is 'absent', not the snapshot IP '$(snap_ip "$pod")'" "$(field_reason)"
}

dup_attempts() { count ' step=read note="attempt [1-3] of the pod list started_at=[0-9]+ failed: status 0: invalid reply' "$T/log/runs/run-A.log"; }
# A pod list that names a MySQL or HAProxy pod twice is an invalid reply, so read_cmd retries it,
# whichever entry comes first. The final check's pod list is call 2 in stage del2, and its
# retries are calls 3 and 4. The pod list before the first delete names the other HAProxy pod
# Ready and not Ready in every call.
# shellcheck disable=SC2016 # jq programs, not shell
t_pod_list_duplicate() {
  local name order prog call
  for order in changed-first snapshot-first; do
    prog='[.items[] | select(.metadata.name == $p) | .status.podIP = "10.42.9.99"]'
    if [[ $order == changed-first ]]; then prog=".items = $prog + .items"; else prog=".items += $prog"; fi
    name="pod_list_duplicate: final check, one reply, $order"
    move_env
    st_jq del2 pods 2 "$prog" --arg p main-mysql-mysql-1
    run_sw mysql-move "$W"
    expect_moved "$name"
    chk "$name: one failed attempt" 1 "$(dup_attempts)"
    name="pod_list_duplicate: final check, every reply, $order"
    move_env
    trace_on
    for call in 2 3 4; do st_jq del2 pods "$call" "$prog" --arg p main-mysql-mysql-1; done
    run_sw mysql-move "$W"
    expect_post_stop "$name" final-check main-mysql-mysql-0 main-mysql-mysql-1 1 2
    chk "$name: the reason" "cannot read the pod list" "$(field_reason)"
    chk "$name: three failed attempts" 3 "$(dup_attempts)"
  done
  for order in ready-first not-ready-first; do
    name="pod_list_duplicate: other HAProxy pod, $order"
    move_env
    trace_on
    prog='[.items[] | select(.metadata.name == $p) | (.status.conditions[] | select(.type == "Ready") | .status) = "False"]'
    if [[ $order == not-ready-first ]]; then prog=".items = $prog + .items"; else prog=".items += $prog"; fi
    st_jq taken pods "" "$prog" --arg p main-mysql-haproxy-1
    run_past_bound haproxy
    expect_haproxy_stop "$name" 0 "before the delete of main-mysql-haproxy-0: cannot read the pod list"
    chk "$name: three failed attempts" 3 "$(dup_attempts)"
  done
}

# ---------------------------------------------------------------- logging

t_log_mode() {
  move_env
  run_sw mysql-move "$W"
  expect_moved "log_mode: the move completes"
  chk_true "log_mode: runs log is 0640" test "$(find "$T/log/runs/run-A.log" -perm 0640 | wc -l | tr -d ' ')" = 1
  chk_true "log_mode: results file is 0640" test "$(find "$T/log/results/run-A.log" -perm 0640 | wc -l | tr -d ' ')" = 1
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
  chk "$1: 0 downtime calls" 0 "$(downtime_calls)"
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
  expect_moved "raft reads: Leader and the highest port are valid"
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
  expect_moved "orc_http_error: HTTP 200 with body [] is valid"
  move_env
  printf '[]\n' >"$(fx orc-blocked).out"
  printf '203\n' >"$T/k/orc-blocked.http"
  run_sw mysql-move "$W"
  expect_moved "orc_http_error: HTTP 203 with body [] is valid"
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
  expect_moved "recovery_completed_ours: proceeds"
  move_env
  jq_fx orc-audit "" '.[0].IsActive = true | .[0].AnalysisEntry.ClusterDetails.ClusterAlias = "other.databases"'
  run_sw mysql-move "$W"
  expect_moved "recovery_active_other_cluster: proceeds"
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
  expect_moved "blocked_other_name: proceeds"
  move_env
  blocked "\"ClusterName\":\"$FQ1:3306x\","
  run_sw mysql-move "$W"
  expect_moved "blocked_other_name: a name that only starts like ours"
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
  expect_moved "term 6: a cordoned node that hosts no HAProxy pod and no replica"
  # The replica on a node that hosts no HAProxy pod: only the replica-node part of term 6 sees it.
  move_env
  pod_set "" main-mysql-mysql-1 '.spec.nodeName = "immich-vm"'
  run_sw mysql-move "$W"
  expect_moved "term 6: the replica alone on immich-vm, schedulable"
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
  ended_after_bound "$1"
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
  export DBSW_CATCHUP_WAIT=300
  for p in 1 2 3; do
    sql_fx 1 "$p" io=CONNECTING
    pod_set "$p" main-mysql-mysql-1 '(.status.conditions[] | select(.type == "Ready") | .status) = "False"'
  done
  run_sw mysql-move "$W"
  expect_moved "replica_rejoins: reaches the move after the replica rejoins"
  chk "replica_rejoins: 4 snapshots" 4 "$(snapshots)"
  chk "replica_rejoins: 3 waiting polls" 3 "$(count 'decision=wait' "$T/log/runs/run-A.log")"
}

t_replica_pod_starting() {
  local p
  move_env
  export DBSW_CATCHUP_WAIT=300
  # A Pending pod has no IP, so no HAProxy list can name it yet.
  for p in 1 2 3; do pod_set "$p" main-mysql-mysql-1 '.spec.nodeName = "" | del(.status.podIP)'; done
  lag 1 7
  run_sw mysql-move "$W"
  expect_moved "replica_pod_starting: reaches the move once the replica reads"
  chk "replica_pod_starting: the starting poll logs the lag it read" 1 "$(count 'decision=wait reason="poll 1: term 7 failed, part=starting lag=7;' "$T/log/runs/run-A.log")"
  chk "replica_pod_starting: 4 snapshots" 4 "$(snapshots)"
  chk "replica_pod_starting: no SQL read of the unscheduled pod" 1 "$(count_pre '^kubectl -n databases exec main-mysql-mysql-1 ')"
  chk "replica_pod_starting: 3 waiting polls" 3 "$(count 'decision=wait reason="poll [0-9]: term 7 failed, part=starting' "$T/log/runs/run-A.log")"
  # Past the bound: the catch-up bound stays 300 s ahead until the poll 1 wait is in the log. Only
  # then does the wrapper record it and move it to the current second, before the pause's sleep.
  move_env
  export DBSW_CATCHUP_WAIT=300
  pod_set "" main-mysql-mysql-1 '.spec.nodeName = ""'
  # shellcheck disable=SC2016 # shell text for catchup_direct
  catchup_direct 'nolock() {
      if [[ $1 == sleep && ${FUNCNAME[1]} == mysql_catchup && ! -e $T/bound ]] &&
        grep -q "decision=wait reason=\"poll 1: term 7 failed, part=starting" "$T/err"; then
        printf "%s\n" "$bound" >"$T/cut-in"
        bound=$(epoch)
        printf "%s\n" "$bound" >"$T/bound"
      fi
      (unlocked "$@")
    }'
  expect_skip "replica_pod_starting: past DBSW_CATCHUP_WAIT" replica-unhealthy
  chk_true "replica_pod_starting: past the bound, the result names the bound" grep -qF 'the catch-up bound of 300s ended; last snapshot: term 7' "$T/out"
  chk "replica_pod_starting: past the bound, one wait, on part starting" "1 1" \
    "$(count 'decision=wait' "$T/err") $(count 'decision=wait reason="poll 1: term 7 failed, part=starting' "$T/err")"
  chk "replica_pod_starting: past the bound, the bound the wrapper found is the logged one" "$(bound_at "$T/err")" "$(cat "$T/cut-in" 2>/dev/null)"
  chk_true "replica_pod_starting: past the bound, ended at or after the moved bound" \
    test -s "$T/bound" -a "$END_US" -ge $(($(cat "$T/bound" 2>/dev/null || echo 0) * 1000000))
  # The container is not running, then the SQL read fails: both count as starting.
  move_env
  export DBSW_CATCHUP_WAIT=300
  pod_set 1 main-mysql-mysql-1 '.status.containerStatuses |= map(if .name == "mysql" then .state = {"waiting": {"reason": "PodInitializing"}} else . end)'
  printf '1\n' >"$(fx sql1 1).rc"
  printf '1\n' >"$(fx sql1 2).rc"
  printf '1\n' >"$(fx sql1 3).rc"
  run_sw mysql-move "$W"
  expect_moved "replica_pod_starting: container not running, then a failed SQL read"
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
  export DBSW_CATCHUP_WAIT=300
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
  expect_moved "orc_pod_on_worker_uses_other: proceeds"
  chk "orc_pod_on_worker_uses_other: no exec into main-mysql-orc-0 on $W" 0 "$(count '^kubectl -n databases exec main-mysql-orc-0 ' "$STUB_LOG")"
  chk "orc_pod_on_worker_uses_other: 7 reads and the downtime through main-mysql-orc-1" 8 "$(count_pre '^kubectl -n databases exec main-mysql-orc-1 ')"
  chk "orc_pod_on_worker_uses_other: then the takeover and two master reads through main-mysql-orc-1" 11 "$(count '^kubectl -n databases exec main-mysql-orc-1 ' "$STUB_LOG")"
  move_env
  pod_set "" main-mysql-orc-1 '(.status.conditions[] | select(.type == "Ready") | .status) = "False"'
  run_sw mysql-move "$W"
  expect_moved "orc_pod_on_worker_uses_other: a not-Ready pod is skipped"
  chk "orc_pod_on_worker_uses_other: 7 reads and the downtime through main-mysql-orc-2" 8 "$(count_pre '^kubectl -n databases exec main-mysql-orc-2 ')"
  chk "orc_pod_on_worker_uses_other: the takeover through main-mysql-orc-2" 1 "$(count '^kubectl -n databases exec main-mysql-orc-2 .*graceful-master-takeover-auto' "$STUB_LOG")"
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
  expect_moved "read_error_is_skip: proceeds after one failed pod-list read"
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
  move_env
  touch "$(fx orc-raft-leader).stall"
  export DBSW_DEADLINE_AT=$(($(now) + 600))
  move_direct "$(dl_cut /api/raft-leader)" mysql-move "$W"
  expect_skip "read_uses_remaining_deadline (snapshot): deadline, not cannot-read" deadline
  expect_dl_cut "read_uses_remaining_deadline (snapshot)"
  chk "read_uses_remaining_deadline (snapshot): no retry after the deadline" 1 "$(count '^kubectl .*/api/raft-leader$' "$STUB_LOG")"
  chk "read_uses_remaining_deadline (snapshot): no read after it" 0 "$(count '^kubectl .*/api/raft-state$' "$STUB_LOG")"
  release_stalls
  move_env
  touch "$(fx orc-raft-leader).stall"
  export DBSW_DEADLINE_AT=$(($(now) + 600))
  move_direct "$(dl_cut /api/raft-leader)" mysql-check "$W"
  expect_result "read_uses_remaining_deadline (snapshot): mysql-check" 10 skip deadline
  expect_dl_cut "read_uses_remaining_deadline (snapshot): mysql-check"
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
  export DBSW_CATCHUP_WAIT=300
  lag 1 12
  run_sw mysql-move "$W"
  expect_moved "replica_catches_up"
  chk "replica_catches_up: 2 snapshots" 2 "$(snapshots)"
  chk_true "replica_catches_up: the wait logs lag 12" grep -q 'decision=wait reason="poll 1: term 8 failed, part=lag lag=12' "$T/log/runs/run-A.log"
}

t_writer_moves_during_catchup() {
  move_env
  export DBSW_CATCHUP_WAIT=300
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
  export DBSW_CATCHUP_WAIT=300
  lag "" 12
  jq_fx orc-audit 2 '.[0].IsActive = true'
  run_sw mysql-move "$W"
  expect_skip "state_changes_during_catchup: a recovery" recovery-in-progress
  chk "state_changes_during_catchup: a recovery, on snapshot 2" 2 "$(snapshots)"
  move_env
  export DBSW_CATCHUP_WAIT=300
  lag "" 12
  cordon "$W" 2
  run_sw mysql-move "$W"
  expect_skip "state_changes_during_catchup: a HAProxy node cordoned" node-cordoned
  chk "state_changes_during_catchup: cordoned, on snapshot 2" 2 "$(snapshots)"
  move_env
  export DBSW_CATCHUP_WAIT=300
  lag "" 12
  printf '1\n' >"$T/k/orc-raft-health.2.rc"
  printf '1\n' >"$T/k/orc-raft-health.3.rc"
  printf '1\n' >"$T/k/orc-raft-health.4.rc"
  run_sw mysql-move "$W"
  expect_skip "state_changes_during_catchup: a read fails in poll 2" cannot-read
}

# A 300 s catch-up budget leaves poll 2 time to start its stalled read, and cut_checks asserts that
# the read started. cut_read then sets the bound that cuts the read.
t_catchup_bound_cuts_a_poll() {
  move_env
  export DBSW_CATCHUP_WAIT=300
  lag "" 12
  touch "$T/k/orc-raft-leader.2.stall"
  catchup_direct "$(cut_read /api/raft-leader)"
  expect_skip "catchup_bound_cuts_a_poll: the last complete snapshot's code" replica-unhealthy
  cut_checks "catchup_bound_cuts_a_poll"
  cut_read_limits "catchup_bound_cuts_a_poll"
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
  cut_read_limits "catchup_bound_cuts_a_poll: the writer's SQL read"
  release_stalls
  # Attempts 1 and 2 fail at once. The wrapper records the limit that attempt 3 receives, then
  # moves the bound and that attempt's limit 1 s ahead and runs the attempt with cut_run.
  move_env
  export DBSW_CATCHUP_WAIT=300
  lag "" 12
  printf '1\n' >"$T/k/orc-raft-leader.2.rc"
  printf '1\n' >"$T/k/orc-raft-leader.3.rc"
  touch "$T/k/orc-raft-leader.4.stall"
  # shellcheck disable=SC2016 # shell text for catchup_direct
  catchup_direct "$CUT_RUN"'
    run_bounded() {
      if [[ -n ${bound_at:-} && " $* " == *" /api/raft-leader "* ]]; then
        CUT_SEEN=$((${CUT_SEEN:-0} + 1))
        if ((CUT_SEEN == 3)); then
          printf "%s %s\n" "$1" "$DBSW_DEADLINE_AT" >"$T/cut-in"
          bound=$(($(epoch) + 1))
          SNAP_BOUND=$bound
          bound_at=$bound
          limit=$bound
          printf "%s\n" "$bound" >"$T/bound"
          cut_run "$limit" "${@:2}"
          return 0
        fi
      fi
      real_run_bounded "$@"
    }'
  expect_skip "catchup_bound_cuts_a_poll: attempt 3 cut" replica-unhealthy
  cut_checks "catchup_bound_cuts_a_poll: attempt 3"
  cut_in_is_bound "catchup_bound_cuts_a_poll: attempt 3"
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
# cut_checks NAME: the stalled read of poll 2 started, cut_run's watcher ended it, the result names
# the cut, and the call ended at or after the bound the wrapper set.
cut_checks() {
  local b
  b=$(cat "$T/bound" 2>/dev/null)
  chk_true "$1: the stalled read started" test -e "$T/k/stall.ready"
  chk_true "$1: the watcher ended the stalled read" test -e "$T/cut-fired"
  chk_true "$1: the result says the bound ended poll 2" grep -q 'ended during poll 2' "$T/out"
  chk_true "$1: ended at or after the bound ${b:-none}" test -n "$b" -a "$END_US" -ge $((${b:-0} * 1000000))
}
# cut_in_is_bound NAME: before the wrapper moved the bound, the cut read received the logged
# catch-up bound as its limit, and that bound comes before the overall deadline, so the check can
# tell the two apart. $T/cut-in holds "<limit received> <deadline>".
cut_in_is_bound() {
  local b got='' dl=''
  b=$(bound_at "$T/err")
  { read -r got dl <"$T/cut-in"; } 2>/dev/null || true
  chk "$1: the limit received is the catch-up bound" "${b:-none}" "${got:-missing}"
  chk_true "$1: the bound ${b:-none} comes before the deadline ${dl:-none}" test "${b:-0}" -lt "${dl:-0}"
}
# cut_read_limits NAME: cut_in_is_bound, and the cut read's limit is the bound the wrapper set.
cut_read_limits() {
  cut_in_is_bound "$1"
  chk "$1: the cut read's limit is the bound the wrapper set" "$(cat "$T/bound" 2>/dev/null || echo none)" "$(cat "$T/cut-limit" 2>/dev/null || echo missing)"
}
# CUT_RUN: shell text for a subshell that sourced the script. cut_run LIMIT OUT ERR CMD... calls
# run_bounded with a 600 s timeout. The watcher first closes the lock and result fds it inherits,
# as the script's own children do, and writes $T/cut-closed, so a test can wait until the watcher
# holds no copy of the lock. Then it waits until the stub has written stall.ready and the clock
# has reached LIMIT, then sends SIGALRM to the stub's timeout process, which ends the read with
# its own timeout status, 124. A real 1 s timeout starts before the stub writes stall.ready, so on
# a slow machine it could end the read before the read stalls. If CUT_GATE names a file, the
# watcher also waits for it, so a test can inspect the stalled read first. The watcher writes
# $T/cut-fired when it signals. It gives up after 600 polls of 0.1 s, about 60 s plus scheduling
# time, and writes $T/cut-hung; the 600 s timeout then ends the command by itself.
# shellcheck disable=SC2016 # shell text that runs in the sourced script
CUT_RUN='
  eval "real_$(declare -f run_bounded)"
  eval "real_$(declare -f seconds_left)"
  seconds_left() { if [[ -n ${CUT_TIMER:-} ]]; then printf 600.000000; else real_seconds_left "$1"; fi; }
  cut_run() {
    local w
    (
      if [[ -n ${LOCK_FD:-} ]]; then exec {LOCK_FD}>&-; fi
      if ((RESULT_FD != 1)); then exec {RESULT_FD}>&-; fi
      : >"$T/cut-closed"
      i=0
      while [[ ! -e $T/k/stall.ready ]] || (($(epoch) < $1)) || [[ -n ${CUT_GATE:-} && ! -e $CUT_GATE ]]; do
        if ((i++ >= 600)); then
          : >"$T/cut-hung"
          exit 0
        fi
        sleep 0.1
      done
      p=$(sed -n "s/^timeout //p" "$T/k/stall.pids" | tail -n 1)
      if [[ -n $p ]] && kill -ALRM "$p"; then : >"$T/cut-fired"; else : >"$T/cut-hung"; fi
      exit 0
    ) &
    w=$!
    CUT_TIMER=1
    real_run_bounded "$@"
    CUT_TIMER=""
    wait "$w" || true
  }'
# cut_read PATTERN [DEADLINE-GAP]: shell text for catchup_direct. When poll 2 starts the read whose
# arguments hold PATTERN, the wrapper records the limit it received and the deadline in
# $T/cut-in, sets the catch-up bound 1 s ahead, and runs the read with cut_run, so the read stalls
# and the bound has passed when its timeout ends it. The script still chooses the read's limit;
# $T/cut-limit records it. With DEADLINE-GAP, the overall deadline moves to that many seconds
# after the bound, and the wrapper resumes after it.
cut_read() {
  local pat=$1 gap=${2:-}
  # shellcheck disable=SC2016 # shell text for catchup_direct
  printf '%s' "$CUT_RUN"'
    eval "real_$(declare -f read_cmd)"
    run_bounded() {
      if [[ -z ${CUT_READ:-} ]]; then
        real_run_bounded "$@"
        return 0
      fi
      printf "%s\n" "$1" >"$T/cut-limit"
      cut_run "$@"
      if [[ -n "'"$gap"'" ]]; then
        while (($(epoch) < DBSW_DEADLINE_AT)); do sleep 0.2; done
      fi
    }
    read_cmd() {
      if [[ -n $1 && ! -e $T/bound && " $* " == *"'"$pat"'"* ]]; then
        printf "%s %s\n" "$1" "$DBSW_DEADLINE_AT" >"$T/cut-in"
        bound=$(($(epoch) + 1))
        SNAP_BOUND=$bound
        if [[ -n "'"$gap"'" ]]; then DBSW_DEADLINE_AT=$((bound + '"${gap:-0}"')); fi
        printf "%s\n" "$bound" >"$T/bound"
        CUT_READ=1
        real_read_cmd "$bound" "${@:2}"
        CUT_READ=""
        return 0
      fi
      real_read_cmd "$@"
    }'
}

# dl_cut PATTERN [GATE]: shell text for move_direct or direct_bg, with CUT_RUN. When the first
# run_bounded call whose arguments hold PATTERN starts, the wrapper writes "<the limit it received>
# <deadline>" to $T/cut-in. Only then does it move the overall deadline 1 s ahead ($T/dl-moved)
# and run the command with cut_run, which ends it through its real timeout once it has stalled
# (and GATE exists, if given) and the moved deadline has passed.
dl_cut() {
  # shellcheck disable=SC2016 # shell text that runs in the sourced script
  printf '%s' "$CUT_RUN"'
  CUT_GATE="'"${2:-}"'"
  run_bounded() {
    if [[ -e $T/dl-moved || " $* " != *"'"$1"'"* ]]; then
      real_run_bounded "$@"
      return 0
    fi
    printf "%s %s\n" "$1" "$DBSW_DEADLINE_AT" >"$T/cut-in"
    DBSW_DEADLINE_AT=$(($(epoch) + 1))
    printf "%s\n" "$DBSW_DEADLINE_AT" >"$T/dl-moved"
    cut_run "$DBSW_DEADLINE_AT" "${@:2}"
  }'
}
# expect_dl_cut NAME: the cut command got the test's deadline as its limit before the wrapper moved
# it, and the watcher ended it through its timeout.
expect_dl_cut() {
  local got='' dl=''
  { read -r got dl <"$T/cut-in"; } 2>/dev/null || true
  chk "$1: the stalled command got the overall deadline as its limit" "$DBSW_DEADLINE_AT $DBSW_DEADLINE_AT" \
    "${got:-missing} ${dl:-missing}"
  chk_true "$1: the watcher ended it through its timeout" test -e "$T/cut-fired"
}

# PAUSE_TRACE: shell text for a subshell that sourced the script. When read_attempts or
# mysql_catchup asks how much time a pause has left until a limit, the answer is the microseconds
# in $T/pause-left, and "pause <limit> <us>" goes to $T/pauses. Each sleep the script starts adds
# "sleep <requested seconds>". The test writes the limit it expects to $T/want-limit; pause_want
# builds the expected trace from it.
# shellcheck disable=SC2016 # shell text that runs in the sourced script
PAUSE_TRACE='
  eval "real_$(declare -f usec_left)"
  usec_left() {
    local v
    case ${FUNCNAME[1]} in
    read_attempts | mysql_catchup)
      v=$(<"$T/pause-left")
      printf "pause %s %s\n" "$1" "$v" >>"$T/pauses"
      ;;
    *) v=$(real_usec_left "$1") ;;
    esac
    printf "%s" "$v"
  }
  nolock() {
    if [[ $1 == sleep ]]; then printf "sleep %s\n" "$2" >>"$T/pauses"; fi
    (unlocked "$@")
  }'
trace_is() { chk "$1" "$2" "$(tr '\n' '|' 2>/dev/null <"$T/pauses")"; }
# pause_want LEFT: the trace of one pause with LEFT us left until the limit in $T/want-limit, and
# its sleep if LEFT is above 0. LEFT stays below the 2 s interval, so the sleep is LEFT itself.
pause_want() {
  local want
  want="pause $(cat "$T/want-limit" 2>/dev/null || echo none) $1|"
  if (($1 > 0)); then want+="sleep $(printf '%d.%06d' $(($1 / 1000000)) $(($1 % 1000000)))|"; fi
  printf '%s' "$want"
}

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

# After poll 1 the wrapper sets the overall deadline GAP s after the current second and the catch-up
# bound 100 s after the deadline, so the pause's limit must be the deadline. The pause gets a fixed
# time left below the 2 s interval. mysql_catchup's clock stays at that second until the sleep line
# is in $T/pauses, and reads the deadline after it. With 1.234567 s left, GAP is 100, so only the
# sleep crosses the deadline. With 0 s left, GAP is 0: the clock is at the deadline, and the
# script requests no sleep.
t_catchup_deadline_in_sleep() {
  local left gap
  for left in 1234567 0; do
    gap=100
    if ((left == 0)); then gap=0; fi
    move_env
    export DBSW_POLL_INTERVAL=2
    lag "" 12
    printf '%s\n' "$left" >"$T/pause-left"
    # shellcheck disable=SC2016 # shell text for catchup_direct
    catchup_direct "$PAUSE_TRACE"'
      eval "real_$(declare -f epoch)"
      epoch() {
        if [[ ${FUNCNAME[1]} != mysql_catchup ]]; then
          real_epoch
        elif grep -q "^sleep " "$T/pauses" 2>/dev/null; then
          printf "%s" "$DBSW_DEADLINE_AT"
        elif [[ -e $T/frozen ]]; then
          cat "$T/frozen"
        else
          real_epoch
        fi
      }
      eval "real_$(declare -f read_snapshot)"
      read_snapshot() {
        real_read_snapshot "$@"
        if [[ -z $1 ]]; then
          real_epoch >"$T/frozen"
          DBSW_DEADLINE_AT=$(($(<"$T/frozen") + '"$gap"'))
          bound=$((DBSW_DEADLINE_AT + 100))
          printf "%s\n" "$DBSW_DEADLINE_AT" >"$T/want-limit"
        fi
      }'
    expect_skip "catchup_deadline_in_sleep ($left us left)" deadline
    chk_true "catchup_deadline_in_sleep ($left us left): the deadline ends the wait" grep -q 'during the catch-up wait' "$T/out"
    chk "catchup_deadline_in_sleep ($left us left): one snapshot" 1 "$(snapshots)"
    trace_is "catchup_deadline_in_sleep ($left us left): the pause, its limit and its sleep" "$(pause_want "$left")"
  done
}

# mysql_catchup's bound is its start, in whole seconds, plus DBSW_CATCHUP_WAIT. The wrapper records
# the second that mysql_catchup's first epoch call returns.
t_catchup_bound_computed() {
  local b started
  move_env
  export DBSW_CATCHUP_WAIT=300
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
  chk "catchup_bound_computed: bound_at is the start ${started:-none} plus 300" "$((${started:-0} + 300))" "${b:-none}"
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
  cut_read_limits "catchup_late_resume: the killed read"
  chk_true "catchup_late_resume: the killed read counts as stopped at the deadline" grep -q 'raft-leader from main-mysql-orc-1: stopped at the overall deadline' "$T/err"
  chk_true "catchup_late_resume: the stalled read started" test -e "$T/k/stall.ready"
  chk_true "catchup_late_resume: the watcher ended the stalled read" test -e "$T/cut-fired"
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
  export DBSW_CATCHUP_WAIT=300
  orc_inst 1 "$FQ1" '.IsDowntimed = true | .DowntimeReason = "lost-in-recovery"'
  orc_inst 2 "$FQ1" '.IsDowntimed = true | .DowntimeReason = "lost-in-recovery"'
  run_sw mysql-move "$W"
  expect_moved "catchup_poll_logs_term: reaches the move"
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
  # The wrapper reads the clock once at step 5.3, sets the deadline 330 s after it, and step 5.3
  # reads that same frozen clock, so no pause can shrink the margin over the 320 s headroom.
  move_env
  export DBSW_MOVE_HEADROOM=320
  # shellcheck disable=SC2016 # shell text for move_direct
  move_direct 'eval "real_$(declare -f check_headroom)"
    eval "real_$(declare -f usec_left)"
    HR_T=""
    check_headroom() {
      HR_T=$EPOCHREALTIME
      DBSW_DEADLINE_AT=$((${HR_T%[.,]*} + 330))
      real_check_headroom
      HR_T=""
    }
    usec_left() {
      if [[ -n $HR_T ]]; then
        printf "%s %s\n" "$HR_T" "$1" >>"$T/headroom-clock"
        (unset EPOCHREALTIME; EPOCHREALTIME=$HR_T; real_usec_left "$@")
      else
        real_usec_left "$@"
      fi
    }'
  expect_moved "move_headroom: enough time left"
  chk "move_headroom: step 5.3 read the frozen clock once, with the deadline 330 s after it" 1 \
    "$(awk '{ split($1, t, /[.,]/) } $2 == t[1] + 330 { n++ } END { print n + 0 }' "$T/headroom-clock" 2>/dev/null)"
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
  expect_moved "move_state_block: the move completes"
  chk_true "move_state_block: logs the writer" grep -q 'note="state: mysql pod=main-mysql-mysql-0 node=worker-node-2 ip=10.42.2.103 ready read_only=0 super_read_only=0' "$T/log/runs/run-A.log"
  chk_true "move_state_block: logs the orchestrator" grep -q 'note="state: mysql orchestrator pod=main-mysql-orc-1 .* master=main-mysql-mysql-0 ' "$T/log/runs/run-A.log"
  chk_true "move_state_block: logs a HAProxy list" grep -q 'note="state: mysql haproxy pod=main-mysql-haproxy-1 node=worker-node mysql-replicas=10-42-1-172"' "$T/log/runs/run-A.log"
  chk "move_state_block: the state block precedes the marker write" "state marker" \
    "$(awk '/note="state: mysql pod=main-mysql-mysql-0 / && !s { s = 1; printf "state " } /note="wrote the stop marker / && s { printf "marker"; exit }' "$T/log/runs/run-A.log")"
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
  expect_moved "log_has_no_password: the move reads"
  cp "$T/out" "$T/out.move"
  cp "$T/err" "$T/err.move"
  run_sw mysql-check "$W"
  expect_result "log_has_no_password: mysql-check reads the moved primary" 0 no-op no-op
  cp "$T/out" "$T/out.check"
  cp "$T/err" "$T/err.check"
  run_sw report
  chk "log_has_no_password: report reads" 0 "$RC"
  chk_true "log_has_no_password: the in-pod mysql ran" grep -q '^pod-mysql ' "$T/k/pod-argv"
  chk_true "log_has_no_password: the in-pod orchestrator-client ran" grep -q '^pod-orchestrator-client ' "$T/k/pod-argv"
  chk_true "log_has_no_password: the takeover ran in the pod" grep -q '^pod-orchestrator-client -c graceful-master-takeover-auto ' "$T/k/pod-argv"
  for f in "$T/out" "$T/err" "$T/out.move" "$T/err.move" "$T/out.check" "$T/err.check" "$STUB_LOG" "$T/k/kubectl.argv" "$T"/log/runs/* "$T"/log/results/*; do
    if [[ -f $f ]] && grep -qF -e "$MYSQL_PW" -e "$ORC_PW" "$f"; then hits=$((hits + 1)); fi
  done
  chk "log_has_no_password: no password in stdout, stderr, logs, the results file or kubectl argv" 0 "$hits"
  chk "log_has_no_password: the MySQL password is in no in-pod argv" 0 "$(count "$MYSQL_PW" "$T/k/pod-argv")"
}

# Pod 0's row reads writable, then pod 1's SQL read reaches the deadline.
t_deadline_keeps_writer() {
  local c
  for c in mysql-check mysql-move; do
    move_env
    touch "$(fx sql1).stall"
    # shellcheck disable=SC2031 # headroom_at sets its own copy in a subshell; this is the test's
    export DBSW_DEADLINE_AT=$(($(now) + 600))
    move_direct "$(dl_cut ' main-mysql-mysql-1 -c mysql ')" "$c" "$W"
    expect_result "deadline_keeps_writer: $c" 10 skip deadline
    expect_dl_cut "deadline_keeps_writer: $c"
    chk "deadline_keeps_writer: $c from= the writer read so far" main-mysql-mysql-0 "$(field from)"
    release_stalls
  done
}

# Each first reply passes the dispatch validator but not the snapshot's; the retry is valid.
t_snapshot_pod_list_retry() {
  local name prog
  while IFS='|' read -r name prog; do
    move_env
    export DBSW_CATCHUP_WAIT=300
    jq "(.items[] | select(.metadata.name == \"main-mysql-mysql-1\")) |= ($prog)" "$FIX/pods.json" >"$(fx pods 1).out"
    run_sw mysql-move "$W"
    expect_moved "snapshot_pod_list_retry: $name"
    chk "snapshot_pod_list_retry: $name, read again" 3 "$(count_pre '^kubectl -n databases get pods')"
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
  expect_moved "orc_master_lines: the line without a newline"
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
  chk "reply_trailing_newlines: valid at the first read, then the body's one pod list" 2 "$(count '^kubectl -n databases get pods' "$STUB_LOG")"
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

events() {
  awk '/graceful-master-takeover-auto/ { exit }
    $1 == "sleep" { printf "P" }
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
    chk "poll_interval ($iv): read, pause, read, pause, read, then the body's pod list" LPLPLL "$(events)"
    if [[ $iv == default ]]; then
      chk_true "poll_interval (default): 4 s of pauses ($ELAPSED s)" test "$ELAPSED" -ge 4
    fi
    move_env
    if [[ $iv == default ]]; then unset DBSW_POLL_INTERVAL; fi
    lag 1 12
    PATH="$STUBS/log-sleep:$PATH" run_sw mysql-move "$W"
    expect_moved "poll_interval ($iv): poll 2 holds"
    chk "poll_interval ($iv): the pause between polls" "$want|" "$(sleeps)"
    # Dispatch's pod list, then poll 1 from its pod list to its two SQL reads, the pause, poll 2.
    chk "poll_interval ($iv): poll 1, pause, poll 2" LLSSPLSS "$(events)"
    if [[ $iv == default ]]; then
      chk_true "poll_interval (default): 2 s between polls ($ELAPSED s)" test "$ELAPSED" -ge 2
    fi
  done
  local left gap first result
  for left in 1234567 0; do
    gap=1
    if ((left == 0)); then gap=0; fi
    # Every pod-list read fails. The read starts with a step bound 300 s after the deadline. After
    # attempt 1 the wrapper moves the limit that FIRST names to at most GAP s ahead, so it comes
    # first; the pause before attempt 2 gets LEFT us left.
    for first in deadline bound; do
      result="deadline 0"
      if [[ $first == bound ]]; then result="cannot-read 1"; fi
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
          if [[ ! -e $T/want-limit ]]; then
            if [[ $first == deadline ]]; then
              # shellcheck disable=SC2030 # the script reads this copy, in this subshell only
              DBSW_DEADLINE_AT=$(($(epoch) + gap))
              printf '%s\n' "$DBSW_DEADLINE_AT" >"$T/want-limit"
            else
              # This sets read_attempts' local bound_at: a bash local is visible to every function its function calls.
              bound_at=$(($(epoch) + gap))
              printf '%s\n' "$bound_at" >"$T/want-limit"
            fi
          fi
        }
        read_cmd "$((DBSW_DEADLINE_AT + 300))" valid_pod_list kubectl -n databases get pods -o json
        printf '%s %s' "$READ_RESULT" "$READ_CUT" >"$T/result"
      ) 2>"$T/err"
      chk "poll_interval: a read retry, the $first first, $left us left: result and cut" "$result" "$(cat "$T/result" 2>/dev/null)"
      trace_is "poll_interval: a read retry, the $first first, $left us left: the pause, its limit and its sleep" "$(pause_want "$left")"
    done
    # The replica always lags. After poll 1 the wrapper sets the catch-up bound at most GAP s ahead,
    # before the deadline 600 s ahead; the pause before poll 2 gets LEFT us left.
    move_env
    unset DBSW_POLL_INTERVAL
    lag "" 12
    printf '%s\n' "$left" >"$T/pause-left"
    # shellcheck disable=SC2016 # shell text for catchup_direct
    catchup_direct "$PAUSE_TRACE"'
      eval "real_$(declare -f read_snapshot)"
      read_snapshot() {
        real_read_snapshot "$@"
        if [[ -z $1 ]]; then
          bound=$(($(epoch) + '"$gap"'))
          printf "%s\n" "$bound" >"$T/want-limit"
        fi
      }'
    expect_skip "poll_interval: a catch-up poll, $left us left" replica-unhealthy
    trace_is "poll_interval: a catch-up poll, $left us left: the pause, its limit and its sleep" "$(pause_want "$left")"
  done
}

t_report_mysql() {
  new_env
  run_sw report
  chk "report_mysql: exit 0" 0 "$RC"
  chk_true "report_mysql: the writer line" grep -q '^mysql pod=main-mysql-mysql-0 node=worker-node-2 .* read_only=0 super_read_only=0 ' "$T/out"
  chk_true "report_mysql: the replica's lag and downtime" grep -q '^mysql pod=main-mysql-mysql-1 .* io=ON sql=ON downtimed=false lag=0$' "$T/out"
  chk_true "report_mysql: terms 1-4" grep -q '^mysql terms 1-4: ok ' "$T/out"
  new_env
  printf '1\n' >"$(fx orc-audit).rc"
  run_sw report
  chk "report_mysql: a failed read exits 3" 3 "$RC"
  chk_true "report_mysql: a failed read is named" grep -q '^mysql terms 1-4: cannot-read ' "$T/out"
  new_env
  touch "$(fx sql0).stall"
  # shellcheck disable=SC2031 # t_poll_interval sets its own copy in a subshell; this is the test's
  export DBSW_DEADLINE_AT=$(($(now) + 600))
  move_direct "$(dl_cut ' main-mysql-mysql-0 -c mysql ')" report
  chk "report_mysql: the deadline during a read exits 3" 3 "$RC"
  expect_dl_cut "report_mysql"
  chk_true "report_mysql: the deadline is named" grep -q '^mysql: deadline' "$T/out"
  release_stalls
  new_env
  sql_fx 1 "" ro=0 sro=0
  run_sw report
  chk "report_mysql: a bad state still reads, exit 0" 0 "$RC"
  chk_true "report_mysql: the bad state is named" grep -q '^mysql terms 1-4: bad-start-state ' "$T/out"
}

# ---------------------------------------------------------------- Postgres (Task 2)

# The default Postgres state (new_env): the live capture of 2026-12-07. The primary
# main-postgres-12 runs on worker-node, the replica main-postgres-11 on worker-node-2 ($W), and
# the primary's pg_stat_replication row names main-postgres-11 as streaming.
PG_P=main-postgres-12
PG_R=main-postgres-11
PG_PNODE=worker-node

# pg_cluster_fx JQ [SUFFIX]: the Cluster answer, edited by JQ, as pgcluster[.SUFFIX].out.
pg_cluster_fx() {
  jq "$1" "$FIX/pg-cluster.json" >"$T/k/pgcluster${2:+.$2}.out"
}
# pg_moved_fx: the state after CNPG moved the primary to main-postgres-11, captured 2026-12-07.
pg_moved_fx() {
  cp "$FIX/pg-cluster-moved.json" "$T/k/pgcluster.out"
  cp "$FIX/pg-repl-moved.txt" "$T/k/pg11.out"
}
# pg_cut_in_is_bound NAME: cut_in_is_bound for pg_poll, whose log line names the bound "poll".
pg_cut_in_is_bound() {
  local b got='' dl=''
  b=$(sed -n 's/.*note="poll bound_at=\([0-9]*\)"$/\1/p' "$T/err" | head -n 1)
  { read -r got dl <"$T/cut-in"; } 2>/dev/null || true
  chk "$1: the limit received is the poll bound" "${b:-none}" "${got:-missing}"
  chk_true "$1: the bound ${b:-none} comes before the deadline ${dl:-none}" test "${b:-0}" -lt "${dl:-0}"
}
pg_execs() { count '^kubectl -n databases exec main-postgres-[0-9]+ -c postgres -- psql ' "$STUB_LOG"; }
pg_cluster_reads() { count '^kubectl -n databases get clusters.postgresql.cnpg.io main-postgres -o json$' "$STUB_LOG"; }
# pg_ended_after_bound NAME: the last run_sw ended at or after the poll bound it logged.
pg_ended_after_bound() {
  local b
  b=$(sed -n 's/.*note="poll bound_at=\([0-9]*\)"$/\1/p' "$T/log/runs/run-A.log" | head -n 1)
  chk_true "$1: the poll bound is logged (${b:-none})" test -n "$b"
  chk_true "$1: ended at or after the bound" test "$END_US" -ge $((${b:-0} * 1000000))
}

t_pg_ready_primary_here() {
  new_env
  run_sw pg-ready "$PG_PNODE"
  expect_result "pg_ready_primary_here: the primary on <worker> is ready" 0 no-op no-op
  chk "pg_ready_primary_here: from= the primary" "$PG_P" "$(field from)"
  chk "pg_ready_primary_here: one exec, in the primary" 1 "$(count "^kubectl -n databases exec $PG_P -c postgres -- psql " "$STUB_LOG")"
  chk_true "pg_ready_primary_here: the state block is logged" grep -q "state: postgres pod=$PG_P node=$PG_PNODE role=primary" "$T/log/runs/run-A.log"
}

t_pg_ready_primary_elsewhere() {
  new_env
  run_sw pg-ready "$W"
  expect_result "pg_ready_primary_elsewhere: ready" 0 no-op no-op
  chk "pg_ready_primary_elsewhere: from= the primary" "$PG_P" "$(field from)"
}

t_pg_ready_replica_rejoins() {
  new_env
  cp "$FIX/pg-repl-none.txt" "$T/k/pg12.1.out"
  printf 'main-postgres-11|catchup\n' >"$T/k/pg12.2.out"
  run_sw pg-ready "$W"
  expect_result "pg_ready_replica_rejoins: ready once the replica streams" 0 no-op no-op
  chk "pg_ready_replica_rejoins: three polls" 3 "$(pg_execs)"
  chk "pg_ready_replica_rejoins: two waits logged" 2 "$(count 'step=ready decision=wait ' "$T/log/runs/run-A.log")"
}

t_pg_ready_replica_not_streaming() {
  local row
  for row in '' 'main-postgres-11|catchup'; do
    new_env
    export DBSW_PG_REJOIN_WAIT=1
    printf '%s' "${row:+$row$'\n'}" >"$T/k/pg12.out"
    run_sw pg-ready "$W"
    expect_result "pg_ready_replica_not_streaming: '$row' past the rejoin wait" 10 skip replica-unhealthy
    pg_ended_after_bound "pg_ready_replica_not_streaming: '$row'"
    chk "pg_ready_replica_not_streaming: '$row' from= the primary" "$PG_P" "$(field from)"
  done
}

t_pg_ready_wrong_peer() {
  new_env
  export DBSW_PG_REJOIN_WAIT=1
  printf 'main-postgres-13|streaming\n' >"$T/k/pg12.out"
  run_sw pg-ready "$W"
  expect_result "pg_ready_wrong_peer: another application_name" 10 skip replica-unhealthy
  chk_true "pg_ready_wrong_peer: the name is logged" grep -q 'main-postgres-13' "$T/log/runs/run-A.log"
}

t_pg_empty_node_name() {
  new_env
  jq --arg r "$PG_R" '.items |= map(if .metadata.name == $r then .spec.nodeName = "" else . end)' "$FIX/pods.json" >"$T/k/pods.out"
  run_sw pg-check "$PG_PNODE"
  expect_result "pg_empty_node_name: an instance pod without a node" 10 skip cannot-read
  chk "pg_empty_node_name: no exec" 0 "$(pg_execs)"
}

t_pg_terms() {
  local jqf
  new_env
  jq --arg r "$PG_R" '.items |= map(select(.metadata.name != $r))' "$FIX/pods.json" >"$T/k/pods.out"
  run_sw pg-check "$PG_PNODE"
  expect_result "pg_terms: one instance pod listed" 10 skip cannot-read
  for jqf in '.status.phase = "Switchover in progress"' '.status.targetPrimary = "main-postgres-11"' \
    '.status.currentPrimary = "" | .status.targetPrimary = ""' '.status.readyInstances = 1' \
    '.status.instancesStatus.healthy = ["main-postgres-12"]' \
    '.status.currentPrimary = "main-postgres-13" | .status.targetPrimary = "main-postgres-13"'; do
    new_env
    pg_cluster_fx "$jqf"
    run_sw pg-check "$W"
    expect_result "pg_terms: $jqf" 10 skip replica-unhealthy
  done
  chk "pg_terms: an unlisted currentPrimary gets no exec" 0 "$(pg_execs)"
  new_env
  pg_cluster_fx '.status.instancesStatus.healthy = ["main-postgres-12", "main-postgres-11"]'
  run_sw pg-check "$W"
  expect_result "pg_terms: the healthy list in another order" 0 no-op no-op
  new_env
  jq '.items |= reverse' "$FIX/pods.json" >"$T/k/pods.out"
  run_sw pg-check "$W"
  expect_result "pg_terms: the pod list names the instance pods in reverse order" 0 no-op no-op
  for jqf in '.status.readyInstances = "2"' '.status.instancesStatus.healthy = "main-postgres-11"' '.status = []' \
    '.status.instancesStatus.healthy = ["main-postgres-11\n", "main-postgres-12"]'; do
    new_env
    pg_cluster_fx "$jqf"
    run_sw pg-check "$W"
    expect_result "pg_terms: an invalid Cluster reply: $jqf" 10 skip cannot-read
    chk "pg_terms: an invalid Cluster reply is retried: $jqf" 3 "$(pg_cluster_reads)"
  done
  new_env
  printf 'main-postgres-11 streaming\n' >"$T/k/pg12.out"
  run_sw pg-check "$W"
  expect_result "pg_terms: a malformed replication row" 10 skip cannot-read
  new_env
  pg_cluster_fx '.status.instancesStatus.healthy = ["main-postgres-11,main-postgres-12"]'
  run_sw pg-check "$W"
  expect_result "pg_terms: a comma inside one healthy name" 10 skip cannot-read
  new_env
  printf 'backup client|streaming\n' >"$T/k/pg12.out"
  run_sw pg-check "$W"
  expect_result "pg_terms: a replication row that names another client" 10 skip replica-unhealthy
  chk_true "pg_terms: the other client is named" grep -q "names 'backup client'" "$T/out"
  # A jq that fails only the first sort of the pod names: a later sort must not hide the failure.
  new_env
  mkdir -p "$T/xbin"
  printf '#!/usr/bin/env bash\nif [[ " $* " == *ARGS.positional* && ! -e %q ]]; then : >%q; exit 5; fi\nexec %q "$@"\n' \
    "$T/jq-failed" "$T/jq-failed" "$(PATH=$HARNESS_PATH command -v jq)" >"$T/xbin/jq"
  chmod +x "$T/xbin/jq"
  PATH="$T/xbin:$PATH" run_sw pg-check "$W"
  expect_result "pg_terms: the expected healthy list cannot be built" 10 skip cannot-read
  chk_true "pg_terms: the sort failure is named as term 1" grep -q 'term 1: cannot sort the instance pod names' "$T/out"
  chk "pg_terms: the sort failure runs no exec" 0 "$(pg_execs)"
  chk "pg_terms: the sort failure reads no Cluster" 0 "$(pg_cluster_reads)"
}

t_pg_wait_already_moved() {
  new_env
  pg_moved_fx
  run_sw pg-wait "$PG_PNODE" --before "$PG_P"
  expect_result "pg_wait_already_moved: moved" 0 moved moved
  chk "pg_wait_already_moved: from= --before, to= the new primary" "$PG_P $PG_R" "$(field from) $(field to)"
  chk_true "pg_wait_already_moved: the results file holds the stdout bytes" cmp -s "$T/out" "$T/log/results/run-A.log"
  chk "pg_wait_already_moved: one poll" 1 "$(pg_cluster_reads)"
  chk "pg_wait_already_moved: the results file is the only change" 1 "$(changes)"
}

t_pg_wait_primary_elsewhere() {
  new_env
  run_sw pg-wait "$W"
  expect_result "pg_wait_primary_elsewhere: no-op" 0 no-op no-op
  chk "pg_wait_primary_elsewhere: from= the primary, to= empty" "$PG_P " "$(field from) $(field to)"
  chk "pg_wait_primary_elsewhere: the results file stays empty" 0 "$(wc -l <"$T/log/results/run-A.log" | tr -d ' ')"
  new_env
  run_sw pg-wait "$W" --before "$PG_P"
  expect_result "pg_wait_primary_elsewhere: --before the current primary is a no-op" 0 no-op no-op
}

t_pg_wait_elsewhere_but_disconnected() {
  new_env
  export DBSW_PG_WAIT=1
  cp "$FIX/pg-repl-none.txt" "$T/k/pg12.out"
  run_sw pg-wait "$W"
  expect_result "pg_wait_elsewhere_but_disconnected: replica-unhealthy at the bound" 10 skip replica-unhealthy
  pg_ended_after_bound "pg_wait_elsewhere_but_disconnected"
  chk "pg_wait_elsewhere_but_disconnected: from= the primary" "$PG_P" "$(field from)"
}

# The Cluster states of a real switchover in capture order: the old primary refuses connections while
# the Cluster still reports it healthy, then targetPrimary moves, then a replica drops out, then
# currentPrimary moves, then the Cluster is healthy again.
t_pg_wait_pending_promotion() {
  local n
  new_env
  for n in 1 2 3; do
    printf '2\n' >"$T/k/pg12.$n.rc"
    cp "$FIX/pg-exec-closed.err" "$T/k/pg12.$n.err"
  done
  cp "$FIX/pg-cluster.json" "$T/k/pgcluster.1.out"
  cp "$FIX/pg-cluster-switching.json" "$T/k/pgcluster.2.out"
  cp "$FIX/pg-cluster-demoted.json" "$T/k/pgcluster.3.out"
  cp "$FIX/pg-cluster-promoted.json" "$T/k/pgcluster.4.out"
  pg_moved_fx
  run_sw pg-wait "$PG_PNODE" --before "$PG_P"
  expect_result "pg_wait_pending_promotion: moved after the promotion" 0 moved moved
  chk "pg_wait_pending_promotion: from= and to=" "$PG_P $PG_R" "$(field from) $(field to)"
  chk "pg_wait_pending_promotion: five polls" 5 "$(pg_cluster_reads)"
  chk "pg_wait_pending_promotion: no exec while the switchover runs" 3 "$(count "^kubectl -n databases exec $PG_P " "$STUB_LOG")"
  chk "pg_wait_pending_promotion: four Postgres execs in total" 4 "$(pg_execs)"
  chk_true "pg_wait_pending_promotion: the new primary's exec follows the fifth Cluster read" test \
    "$(grep -n "^kubectl -n databases exec $PG_R " "$STUB_LOG" | head -n 1 | cut -d: -f1)" -gt \
    "$(grep -n ' clusters\.postgresql\.cnpg\.io main-postgres -o json$' "$STUB_LOG" | sed -n 5p | cut -d: -f1)"
}

t_pg_wait_timeout() {
  new_env
  # 4 s: a mutant that ends a second early must end before the logged bound even if a poll is slow.
  export DBSW_PG_WAIT=4
  run_sw pg-wait "$PG_PNODE" --before "$PG_P"
  expect_result "pg_wait_timeout: primary-on-worker at the bound" 10 skip primary-on-worker
  chk "pg_wait_timeout: from= the primary, to= empty" "$PG_P " "$(field from) $(field to)"
  pg_ended_after_bound "pg_wait_timeout"
  chk_true "pg_wait_timeout: the result names the bound" grep -q 'the bound of 4s ended' "$T/out"
}

t_pg_wait_from_tracks_last_read() {
  new_env
  pg_cluster_fx '.status.currentPrimary = "" | .status.targetPrimary = ""'
  cp "$FIX/pg-cluster.json" "$T/k/pgcluster.1.out"
  # The deadline passes right after poll 2's snapshot, so the call ends during the wait after it.
  # shellcheck disable=SC2016 # shell text for move_direct
  move_direct '
    eval "real_$(declare -f pg_snapshot)"
    pg_snapshot() {
      real_pg_snapshot "$@"
      if [[ -n $1 ]]; then DBSW_DEADLINE_AT=$(epoch); fi
    }' pg-wait "$PG_PNODE" --before "$PG_P"
  expect_result "pg_wait_from_tracks_last_read: the deadline after poll 2" 10 skip deadline
  chk "pg_wait_from_tracks_last_read: two polls" 2 "$(pg_cluster_reads)"
  chk_true "pg_wait_from_tracks_last_read: the deadline ends the wait" grep -q 'the overall deadline passed during the wait' "$T/out"
  chk "pg_wait_from_tracks_last_read: from= empty, as the last read" "" "$(field from)"
  chk_true "pg_wait_from_tracks_last_read: poll 1 saw the primary" grep -q 'primary-on-worker' "$T/err"
}

t_pg_read_error_is_skip() {
  new_env
  rm "$T/k/pgcluster.out"
  printf '1\n' >"$T/k/pgcluster.rc"
  run_sw pg-check "$W"
  expect_result "pg_read_error_is_skip: the Cluster read fails" 10 skip cannot-read
  chk "pg_read_error_is_skip: three attempts" 3 "$(pg_cluster_reads)"
  chk "pg_read_error_is_skip: from= empty" "" "$(field from)"
  new_env
  printf '2\n' >"$T/k/pg12.rc"
  cp "$FIX/pg-exec-closed.err" "$T/k/pg12.err"
  run_sw pg-check "$W"
  expect_result "pg_read_error_is_skip: the exec fails" 10 skip cannot-read
  chk "pg_read_error_is_skip: the exec fails, from= the primary" "$PG_P" "$(field from)"
}

t_pg_pod_lookup_fails() {
  local n
  new_env
  for n in 2 3 4; do printf '1\n' >"$T/k/pods.$n.rc"; done
  run_sw pg-check "$W"
  expect_result "pg_pod_lookup_fails: the body's pod list fails" 10 skip cannot-read
  chk "pg_pod_lookup_fails: no Cluster read" 0 "$(pg_cluster_reads)"
}

t_pg_wait_reads_fail_during_switch() {
  local n
  new_env
  pg_moved_fx
  for n in 1 2 3; do printf '1\n' >"$T/k/pg11.$n.rc"; done
  run_sw pg-wait "$PG_PNODE" --before "$PG_P"
  expect_result "pg_wait_reads_fail_during_switch: moved once the exec answers" 0 moved moved
  chk "pg_wait_reads_fail_during_switch: two polls" 2 "$(pg_cluster_reads)"
}

t_pg_wait_moved_onto_worker() {
  new_env
  export DBSW_PG_WAIT=1
  run_sw pg-wait "$PG_PNODE" --before "$PG_R"
  expect_result "pg_wait_moved_onto_worker: the new primary on <worker> is not a move" 10 skip primary-on-worker
  chk "pg_wait_moved_onto_worker: from= the primary, to= empty" "$PG_P " "$(field from) $(field to)"
  chk "pg_wait_moved_onto_worker: no moved line recorded" 0 "$(wc -l <"$T/log/results/run-A.log" | tr -d ' ')"
}

t_pg_wait_record_fails() {
  new_env
  printf 'chmod 444 %q\n' "$T/log/results/run-A.log" >"$T/k/pgcluster.post"
  run_sw pg-wait "$W" --before "$PG_R"
  expect_result "pg_wait_record_fails: event-unrecorded" 10 skip event-unrecorded
  chk "pg_wait_record_fails: from= and to=" "$PG_R $PG_P" "$(field from) $(field to)"
}

t_pg_wait_record_unwritable() {
  local how
  for how in dir-mode directory; do
    new_env
    if [[ $how == dir-mode ]]; then chmod 0500 "$T/log/results"; else mkdir "$T/log/results/run-A.log"; fi
    run_sw pg-wait "$W"
    chmod 0700 "$T/log/results"
    expect_result "pg_wait_record_unwritable ($how): record-unwritable" 10 skip record-unwritable
    chk "pg_wait_record_unwritable ($how): step, no Postgres read" "wait-record-check 0 1" \
      "$(field step) $(pg_cluster_reads) $(count '^kubectl -n databases get pods' "$STUB_LOG")"
  done
}

t_pg_check_on_worker_and_not_streaming() {
  new_env
  cp "$FIX/pg-repl-none.txt" "$T/k/pg12.out"
  run_sw pg-check "$PG_PNODE"
  expect_result "pg_check_on_worker_and_not_streaming: term 3 before term 4" 10 skip replica-unhealthy
  new_env
  printf '%s|catchup\n' "$PG_R" >"$T/k/pg12.out"
  run_sw pg-check "$PG_PNODE"
  expect_result "pg_check_on_worker_and_not_streaming: a catchup row, term 3 before term 4" 10 skip replica-unhealthy
}

t_pg_check_primary_on_worker() {
  new_env
  run_sw pg-check "$PG_PNODE"
  expect_result "pg_check_primary_on_worker" 10 skip primary-on-worker
  chk "pg_check_primary_on_worker: from= the primary" "$PG_P" "$(field from)"
}

t_pg_check_primary_elsewhere() {
  new_env
  run_sw pg-check "$W"
  expect_result "pg_check_primary_elsewhere" 0 no-op no-op
  chk "pg_check_primary_elsewhere: from= the primary, to= empty" "$PG_P " "$(field from) $(field to)"
  chk "pg_check_primary_elsewhere: one poll" "1 1" "$(pg_cluster_reads) $(pg_execs)"
  chk "pg_check_primary_elsewhere: only allowed reads, no change" 0 "$(changes)"
}

t_report_pg() {
  new_env
  run_sw report
  chk "report_pg: exit 0" 0 "$RC"
  chk_true "report_pg: the primary line" grep -qx "postgres pod=$PG_P node=$PG_PNODE role=primary" "$T/out"
  chk_true "report_pg: the terms line" grep -qx 'postgres terms 1-3: ok (terms 1-3 hold)' "$T/out"
  new_env
  printf '1\n' >"$T/k/pg12.rc"
  run_sw report
  chk "report_pg: a failed Postgres read exits 3" 3 "$RC"
  chk_true "report_pg: the failure is named" grep -q '^postgres terms 1-3: cannot-read' "$T/out"
}

t_pg_deadline() {
  # The overall deadline cuts a read: pg-check, and the first poll of pg-wait.
  new_env
  touch "$T/k/pgcluster.stall"
  export DBSW_DEADLINE_AT=$(($(now) + 600))
  move_direct "$(dl_cut ' clusters.postgresql.cnpg.io ')" pg-check "$W"
  expect_result "pg_deadline: pg-check, the deadline cuts a read" 10 skip deadline
  expect_dl_cut "pg_deadline: pg-check"
  chk "pg_deadline: pg-check, no retry after the deadline" 1 "$(pg_cluster_reads)"
  chk "pg_deadline: pg-check, from= empty" "" "$(field from)"
  release_stalls
  new_env
  touch "$T/k/pgcluster.stall"
  export DBSW_DEADLINE_AT=$(($(now) + 600))
  move_direct "$(dl_cut ' clusters.postgresql.cnpg.io ')" pg-wait "$PG_PNODE" --before "$PG_P"
  expect_result "pg_deadline: pg-wait, the deadline cuts a read" 10 skip deadline
  chk_true "pg_deadline: pg-wait, the result names the cut read" grep -q 'cannot read the Postgres cluster: the overall deadline passed"' "$T/out"
  expect_dl_cut "pg_deadline: pg-wait"
  chk "pg_deadline: pg-wait, no retry after the deadline" 1 "$(pg_cluster_reads)"
  release_stalls
  # The deadline passes during the pause after poll 1: the wrapper moves it to now, so the pause
  # has no time left and the check after it ends the call.
  new_env
  # shellcheck disable=SC2016 # shell text for move_direct
  move_direct '
    eval "real_$(declare -f pg_snapshot)"
    pg_snapshot() {
      real_pg_snapshot "$@"
      DBSW_DEADLINE_AT=$(epoch)
    }' pg-wait "$PG_PNODE"
  expect_result "pg_deadline: the deadline passes during the wait" 10 skip deadline
  chk_true "pg_deadline: the result names the wait" grep -q 'during the wait' "$T/out"
  chk "pg_deadline: one poll, from= the primary" "1 $PG_P" "$(pg_cluster_reads) $(field from)"
}

# The poll bound cuts poll 2's Cluster read; the result keeps poll 1's code.
t_pg_wait_bound_cuts_a_poll() {
  new_env
  export DBSW_PG_WAIT=300
  touch "$T/k/pgcluster.2.stall"
  move_direct "$(cut_read ' clusters.postgresql.cnpg.io ')" pg-wait "$PG_PNODE"
  expect_result "pg_wait_bound_cuts_a_poll: poll 1's code" 10 skip primary-on-worker
  cut_checks "pg_wait_bound_cuts_a_poll"
  pg_cut_in_is_bound "pg_wait_bound_cuts_a_poll"
  chk "pg_wait_bound_cuts_a_poll: from= the primary" "$PG_P" "$(field from)"
  release_stalls
}

t_pg_pod_list_shape() {
  local n
  # The body's first pod list names main-postgres-11 twice; check 8's list is the default.
  new_env
  jq --arg r "$PG_R" '.items += [.items[] | select(.metadata.name == $r)]' "$FIX/pods.json" >"$T/k/pods.2.out"
  run_sw pg-check "$W"
  expect_result "pg_pod_list_shape: a duplicate instance pod" 10 skip cannot-read
  chk_true "pg_pod_list_shape: the duplicate is named" grep -q "names $PG_R twice" "$T/out"
  chk "pg_pod_list_shape: no Cluster read" 0 "$(pg_cluster_reads)"
  new_env
  jq --arg r "$PG_R" '.items += [.items[] | select(.metadata.name == $r) | .metadata.name = "main-postgres-13"]' \
    "$FIX/pods.json" >"$T/k/pods.out"
  run_sw pg-check "$W"
  expect_result "pg_pod_list_shape: three instance pods" 10 skip cannot-read
  chk_true "pg_pod_list_shape: the count is named" grep -q '3 instance pods, not 2' "$T/out"
  new_env
  jq --arg r "$PG_R" '.items |= map(if .metadata.name == $r then .metadata.name = "main-postgres-x" else . end)' \
    "$FIX/pods.json" >"$T/k/pods.out"
  run_sw pg-check "$W"
  expect_result "pg_pod_list_shape: an instance pod name outside the pattern" 10 skip cannot-read
  # The pooler pods share the cluster label; they are not instance pods.
  chk "pg_pod_list_shape: the fixture holds pooler pods" 2 \
    "$(jq '[.items[] | select(.metadata.labels["cnpg.io/cluster"] == "main-postgres" and .metadata.labels["cnpg.io/podRole"] != "instance")] | length' "$FIX/pods.json")"
  new_env
  printf '%s|streaming\n' "$PG_R" "$PG_R" >"$T/k/pg12.out"
  run_sw pg-check "$W"
  expect_result "pg_pod_list_shape: two replication rows" 10 skip replica-unhealthy
  chk_true "pg_pod_list_shape: the row count is named" grep -q 'has 2 rows, not 1' "$T/out"
  # A term-2 failure skips the exec, so a failing exec cannot hide it.
  new_env
  pg_cluster_fx '.status.phase = "Switchover in progress"'
  for n in 1 2 3; do printf '1\n' >"$T/k/pg12.$n.rc"; done
  run_sw pg-check "$W"
  expect_result "pg_pod_list_shape: term 2 fails, the exec is not run" 10 skip replica-unhealthy
  chk "pg_pod_list_shape: term 2 fails, no exec" 0 "$(pg_execs)"
}

t_pg_env() {
  local v
  new_env
  DBSW_PG_WAIT=08 DBSW_PG_REJOIN_WAIT=09 run_sw pg-check "$W"
  expect_result "pg_env: 08 and 09 accepted" 0 no-op no-op
  chk_true "pg_env: DBSW_PG_WAIT=08 normalized to 8" grep -q ' pg_wait=8 ' "$T/err"
  chk_true "pg_env: DBSW_PG_REJOIN_WAIT=09 normalized to 9" grep -q ' pg_rejoin_wait=9"' "$T/err"
  for v in DBSW_PG_WAIT=1.5 DBSW_PG_WAIT=x DBSW_PG_REJOIN_WAIT=-1 DBSW_PG_REJOIN_WAIT=x1; do
    new_env
    env "$v" "$SCRIPT" pg-check "$W" >"$T/out" 2>"$T/err"
    RC=$?
    expect_refusal "pg_env: $v refused" 2 "${v%%=*}"
  done
  new_env
  unset DBSW_PG_WAIT DBSW_PG_REJOIN_WAIT
  run_sw pg-check "$W"
  chk_true "pg_env: the defaults" grep -q ' pg_wait=180 pg_rejoin_wait=300"' "$T/err"
}

t_report_pg_terms() {
  new_env
  jq --arg r "$PG_R" '.items |= map(select(.metadata.name != $r))' "$FIX/pods.json" >"$T/k/pods.out"
  run_sw report
  chk "report_pg_terms: one instance pod exits 3" 3 "$RC"
  chk_true "report_pg_terms: term 1 is named" grep -q '^postgres terms 1-3: cannot-read (term 1: ' "$T/out"
  new_env
  cp "$FIX/pg-repl-none.txt" "$T/k/pg12.out"
  run_sw report
  chk "report_pg_terms: a replica that does not stream still reads, exit 0" 0 "$RC"
  chk_true "report_pg_terms: term 3 is named" grep -q '^postgres terms 1-3: replica-unhealthy (term 3: ' "$T/out"
  chk_true "report_pg_terms: no row is named" grep -qx "postgres replication on $PG_P: none" "$T/out"
  new_env
  pg_cluster_fx '.status.phase = "Switchover in progress"'
  run_sw report
  chk_true "report_pg_terms: a replication state not read is named" grep -qx "postgres replication on $PG_P: not read" "$T/out"
  new_env
  rm "$T/k/pgcluster.out"
  printf '1\n' >"$T/k/pgcluster.rc"
  run_sw report
  chk_true "report_pg_terms: an unread Cluster leaves the roles unknown" grep -qx "postgres pod=$PG_P node=$PG_PNODE role=?" "$T/out"
  new_env
  pg_cluster_fx '.status.currentPrimary = "" | .status.targetPrimary = ""'
  run_sw report
  chk "report_pg_terms: a Cluster with no primary still reads, exit 0" 0 "$RC"
  chk_true "report_pg_terms: the empty primary fails term 2" grep -q '^postgres terms 1-3: replica-unhealthy (term 2: ' "$T/out"
  chk_true "report_pg_terms: a Cluster with no primary leaves the roles unknown" grep -qx "postgres pod=$PG_R node=$W role=?" "$T/out"
  new_env
  touch "$T/k/pgcluster.stall"
  export DBSW_DEADLINE_AT=$(($(now) + 600))
  move_direct "$(dl_cut ' clusters.postgresql.cnpg.io ')" report
  chk "report_pg_terms: the deadline during a read exits 3" 3 "$RC"
  expect_dl_cut "report_pg_terms"
  chk_true "report_pg_terms: the deadline is named" grep -q '^postgres: deadline' "$T/out"
  release_stalls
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
  t_move_ok t_move_back t_move_downtime_and_compare t_downtime_fails t_writer_downtimed t_lost_transactions t_guard_reverse_fields t_takeover_times_out t_takeover_reports_old_writer t_takeover_reply_malformed
  t_takeover_hides_reply t_results_unwritable_before_move t_marker_write_fails
  t_move_metric_publish_fails t_move_metric_publish_fails_keeps_other_marker
  t_rollback_publication_count t_metric_lock_held_before_takeover t_results_append_fails
  t_marker_removal_fails t_marker_back_in_final_listing t_marker_back_aborts t_marker_back_unlisted t_removal_unconfirmed t_rollback_marker_back t_rollback_back_aborts t_final_publication_unlisted t_partial_cleanup_keeps_own_marker t_final_metric_publish_fails
  t_cleanup_publication_count t_marker_other_run_move_removes t_run_ids_do_not_collide
  t_post_old_disconnected t_post_old_wrong_source t_new_master_read_only t_takeover_lands_wrong
  t_post_two_writers t_primary_service_lags t_state_changes_during_second_replacement
  t_read_fails_during_endpoint_poll t_deadline_during_haproxy_wait t_final_check_orc_invalid
  t_haproxy_other_not_ready t_haproxy_other_terminating t_haproxy_other_ready_later
  t_haproxy_replaced_before_delete t_haproxy_new_terminating t_haproxy_not_ready t_haproxy_list_wrong
  t_haproxy_restarted_before_delete t_haproxy_pod_notfound_then_ready t_hung_kubectl_after_marker
  t_step_bound_shorter_than_deadline t_endpoint_slice_rule
  t_unplanned_exit_after_marker t_unplanned_exit_on_abort t_signal_in_finish t_killed_after_takeover
  t_killed_after_first_haproxy_delete t_result_before_marker_removed t_signal_around_marker_write
  t_signal_after_own_marker_removed t_signal_in_redirected_helper t_marker_unconfirmed_at_publish
  t_signal_in_row5 t_snapshot_duplicate_pod t_final_check_pod_ip t_orphan_does_not_hold_caller_stdout
  t_signal_sweep t_pod_list_duplicate t_unlink_then_child_dies t_abort_after_unlink t_first_signal_kept
  t_marker_lookup_fails t_guard_phases t_real_deadline_expiry t_usec_left t_abort_sweep t_probe_stalled_caller_killed
  t_cleanup_rm_stalled_caller_killed t_marker_link_stalled_caller_killed t_stall_watchdog t_sync_check t_list_open_fails t_list_read_fails t_run_bound t_sup_bounds t_run_group t_wait_or_kill t_harness_exit_kills_run t_marker_name_utf8 t_lock_wait_caller_killed
  t_sweep_shard t_run_parallel t_harness_setup_fails t_harness_loop_abort
  t_pg_ready_primary_here t_pg_ready_primary_elsewhere t_pg_ready_replica_rejoins
  t_pg_ready_replica_not_streaming t_pg_ready_wrong_peer t_pg_empty_node_name t_pg_terms
  t_pg_wait_already_moved t_pg_wait_primary_elsewhere t_pg_wait_elsewhere_but_disconnected
  t_pg_wait_pending_promotion t_pg_wait_timeout t_pg_wait_from_tracks_last_read t_pg_read_error_is_skip t_pg_pod_lookup_fails
  t_pg_wait_reads_fail_during_switch t_pg_wait_moved_onto_worker t_pg_wait_record_fails
  t_pg_wait_record_unwritable t_pg_check_on_worker_and_not_streaming t_pg_check_primary_on_worker
  t_pg_check_primary_elsewhere t_report_pg t_pg_deadline t_pg_wait_bound_cuts_a_poll t_pg_pod_list_shape
  t_pg_env t_report_pg_terms
)

# run-parallel.sh reads the registered names from --list.
if (($# == 1)) && [[ $1 == --list ]]; then
  printf '%s\n' "${TESTS[@]}"
  exit 0
fi
# t_harness_exit_kills_run starts a second harness with this one argument; it never returns there.
if (($# == 1)) && [[ $1 == exit_fixture ]]; then
  exit_fixture
  exit 1
fi
# HARNESS_EXTRA_TESTS: test only; t_run_parallel registers a name that has no function.
if [[ -n ${HARNESS_EXTRA_TESTS:-} ]]; then read -ra extra <<<"$HARNESS_EXTRA_TESTS" && TESTS+=("${extra[@]}"); fi
# A name outside TESTS fails the run: any other shell function, such as a helper, would run no
# test and leave the counts at zero.
if (($#)); then
  declare -A REGISTERED=()
  for t in "${TESTS[@]}"; do REGISTERED[$t]=1; done
  TESTS=()
  for t; do
    if [[ -n ${REGISTERED[$t]:-} ]]; then TESTS+=("$t"); else bad "no registered test named $t"; fi
  done
fi
# A registered name without its function would run nothing and pass. A shell error in a test, such
# as `$((08))`, ends this whole loop, not only the test, and the summary still runs (bash 5.2.21
# and 5.3.20), so the harness counts the finished tests and checks the count after the loop.
finished=0
for t in "${TESTS[@]}"; do
  if declare -F "$t" >/dev/null; then
    "$t"
    sync_check
  else
    bad "the registered test $t has no function"
  fi
  finished=$((finished + 1))
done
if ((finished != ${#TESTS[@]})); then
  bad "only $finished of ${#TESTS[@]} tests finished: a shell error ended the test loop (see its message above)"
fi

echo "---- $pass passed, $fail failed ----"
for f in "${FAILED[@]}"; do echo "  failed: $f"; done
[[ $fail -eq 0 ]]
