#!/usr/bin/env bash
# Offline harness for db-switchover.sh and maintenance-state.sh. Stubs kubectl, flock, timeout, id
# and systemctl on PATH (tests/stubs) and sets KUBECONFIG=/nonexistent, so no call reaches a
# cluster. Each test gets its own temp tree, passed to the script through the DBSW_* variables.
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

STUB_REAL_PERL=$REAL_PERL
export PATH="$STUBS:$ROOT/bin:$PATH" KUBECONFIG=/nonexistent STUB_REAL_TIMEOUT STUB_REAL_PERL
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
  unset DBSW_LOCK_HELD DBSW_DEADLINE_AT STUB_FLOCK_MODE STUB_FLOCK_PRE STUB_FLOCK_STATUS
  : >"$STUB_LOG"
  cp "$FIX/pods.json" "$T/k/pods.out"
}

# run_sw ARGS...: runs db-switchover.sh; sets RC and ELAPSED, stdout in $T/out, stderr in $T/err.
run_sw() {
  local t0
  t0=$(now)
  "$SCRIPT" "$@" >"$T/out" 2>"$T/err"
  RC=$?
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
# The script passed dispatch and reached a database command body, which batch 1 leaves unbuilt.
expect_proceeds() { # NAME
  if [[ $RC == 2 && ! -s $T/out ]] && grep -qF 'not implemented' "$T/err"; then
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
  export DBSW_DEADLINE_AT=$(($(now) + 4))
  run_sw mysql-check worker-node
  expect_result "read_uses_remaining_deadline: deadline, not cannot-read" 10 skip deadline
  chk_true "read_uses_remaining_deadline: ended within 5 s of the deadline ($ELAPSED s)" test "$ELAPSED" -le 10
  n=$(sed -n 's/^timeout --foreground -k 5 \([0-9.]*\) kubectl .*/\1/p' "$STUB_LOG" | head -n1)
  chk_true "read_uses_remaining_deadline: timeout bound ${n:-none} <= 4" awk -v n="${n:-99}" 'BEGIN { exit !(n > 0 && n <= 4) }'
  chk "read_uses_remaining_deadline: no retry after the deadline" 1 "$(kcalls)"
}

t_worker_read_retry() {
  new_env
  printf '1\n' >"$T/k/pods.1.rc"
  echo "Unable to connect to the server" >"$T/k/pods.1.err"
  run_sw mysql-check worker-node
  expect_proceeds "worker_read_retry: proceeds after one failed read"
  chk "worker_read_retry: 2 kubectl calls" 2 "$(kcalls)"
  chk_true "worker_read_retry: failure logged with stderr" grep -q 'Unable to connect' "$T/log/runs/run-A.log"
  new_env
  printf '{"items":[1]}\n' >"$T/k/pods.1.out"
  run_sw mysql-check worker-node
  expect_proceeds "worker_read_retry: a malformed first reply is retried"
  chk "worker_read_retry: malformed reply, 2 kubectl calls" 2 "$(kcalls)"
  # A multiline nodeName holding the worker would admit immich-vm; the fixture refuses it.
  new_env
  jq '.items |= map(if .metadata.name == "main-mysql-mysql-1" then .spec.nodeName = "junk\nimmich-vm" else . end)' "$FIX/pods.json" >"$T/k/pods.1.out"
  run_sw mysql-check immich-vm
  expect_refusal "worker_read_retry: a multiline nodeName is retried, then the fixture refuses" 2 "unknown worker"
  chk "worker_read_retry: multiline nodeName, 2 kubectl calls" 2 "$(kcalls)"
  # A numeric component label would hide the only database pod on worker-node; the fixture admits it.
  new_env
  jq '.items |= map(select(.metadata.name != "main-postgres-12") | if .metadata.name == "main-mysql-mysql-1" then .metadata.labels["app.kubernetes.io/component"] = 5 else . end)' "$FIX/pods.json" >"$T/k/pods.1.out"
  run_sw mysql-check worker-node
  expect_proceeds "worker_read_retry: a non-string label is retried, then the fixture admits"
  chk "worker_read_retry: non-string label, 2 kubectl calls" 2 "$(kcalls)"
  # Bash would drop the NUL and read immich-vm; the fixture refuses that worker.
  new_env
  jq '.items |= map(if .metadata.name == "main-mysql-mysql-1" then .spec.nodeName = "immich-QQvm" else . end)' "$FIX/pods.json" |
    "$REAL_PERL" -pe 's/QQ/\0/' >"$T/k/pods.1.out"
  run_sw mysql-check immich-vm
  expect_refusal "worker_read_retry: a reply with a NUL byte is retried, then the fixture refuses" 2 "unknown worker"
  chk "worker_read_retry: NUL byte, 2 kubectl calls" 2 "$(kcalls)"
  # A second document would make the membership query answer twice; its last answer refuses.
  new_env
  {
    cat "$FIX/pods.json"
    printf '{"items":[]}\n'
  } >"$T/k/pods.1.out"
  run_sw mysql-check worker-node
  expect_proceeds "worker_read_retry: a two-document reply is retried, then the fixture admits"
  chk "worker_read_retry: two documents, 2 kubectl calls" 2 "$(kcalls)"
}

# A Pending replica (empty nodeName) leaves the pod list valid, so the catch-up loop can see it.
t_pending_replica() {
  new_env
  jq '.items |= map(if .metadata.name == "main-mysql-mysql-0" then .spec.nodeName = "" else . end)' "$FIX/pods.json" >"$T/k/pods.out"
  export DBSW_LOCK_HELD=1
  run_sw mysql-move worker-node
  expect_proceeds "pending_replica: dispatch reaches the body"
  chk "pending_replica: one read, no retry" 1 "$(kcalls)"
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
  chk_true "worker_read_fails: attempt 2 starts >= 2 s after attempt 1 (${at[*]})" test $((${at[1]:-0} - ${at[0]:-0})) -ge 2
  chk_true "worker_read_fails: attempt 3 starts >= 2 s after attempt 2 (${at[*]})" test $((${at[2]:-0} - ${at[1]:-0})) -ge 2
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
      chk "second_caller_waits (no-marker): both calls read pods" 2 "$(kcalls)"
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
  export DBSW_DEADLINE_AT=$(($(now) + 3))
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
  run_sw mysql-check worker-node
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
)

if (($#)); then TESTS=("$@"); fi
for t in "${TESTS[@]}"; do "$t"; done

echo "---- $pass passed, $fail failed ----"
for f in "${FAILED[@]}"; do echo "  failed: $f"; done
[[ $fail -eq 0 ]]
