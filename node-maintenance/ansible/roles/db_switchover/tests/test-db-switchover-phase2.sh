#!/usr/bin/env bash
# Offline harness for db-switchover-phase2.sh. stubs/phase2 serves kubectl and a scenario-driven
# db-switchover.sh; stubs/ serves id, flock and timeout (the timeout stub logs its argv, then runs
# GNU timeout). KUBECONFIG=/nonexistent, so no call reaches a cluster. Each case gets its own temp
# tree, passed to the driver through the DBSW_PHASE2_* and DBSW_STATE_DIR variables.
# Needs: bash 5.2+, jq, perl, GNU timeout (`gnutimeout`, `gtimeout` or `timeout`). Run as a normal
# user: the unreadable-directory cases mean nothing as root.
# Run: bash node-maintenance/ansible/roles/db_switchover/tests/test-db-switchover-phase2.sh [CASE...]
#      ... --list prints the case names.
set -uo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
DRIVER="$HERE/../files/db-switchover-phase2.sh"
STUBS="$HERE/stubs"

if [ "${BASH_VERSINFO[0]:-0}" -lt 5 ] || { [ "${BASH_VERSINFO[0]}" -eq 5 ] && [ "${BASH_VERSINFO[1]:-0}" -lt 2 ]; }; then
  echo "the harness needs bash 5.2 or later, not ${BASH_VERSION:-unknown}" >&2
  exit 1
fi
if [[ $EUID -eq 0 ]]; then
  echo "run as a non-root user: root ignores the file modes the unreadable-directory cases set" >&2
  exit 1
fi
# The nodes run GNU timeout. uutils timeout, the default `timeout` on Ubuntu 26.04, exits 124 on a
# SIGINT instead of dying from it.
STUB_REAL_TIMEOUT="$(command -v gnutimeout || command -v gtimeout || command -v timeout)" || {
  echo "GNU timeout (gnutimeout, gtimeout or timeout) is required" >&2
  exit 1
}
if [[ $("$STUB_REAL_TIMEOUT" --version 2>/dev/null) != *"GNU coreutils"* ]]; then
  echo "$STUB_REAL_TIMEOUT is not GNU timeout" >&2
  exit 1
fi
for tool in jq perl; do
  command -v "$tool" >/dev/null || {
    echo "$tool is required" >&2
    exit 1
  }
done

if ! tmp_root="$(mktemp -d "${TMPDIR:-/tmp}/db-switchover-phase2-test.XXXXXX")"; then
  echo "mktemp -d failed" >&2
  exit 1
fi
if ! ROOT="$(cd -P "$tmp_root" && pwd)" || [[ -z $ROOT || $ROOT == / ]]; then
  echo "cannot resolve the physical path of $tmp_root" >&2
  rm -rf "$tmp_root"
  exit 1
fi
# Background jobs: the lock holder; the stub's sleep children are killed by PID.
cleanup() {
  local p pids
  for p in "$ROOT"/c/*/scen/child.pid; do
    if [[ -f $p ]]; then kill "$(<"$p")" 2>/dev/null; fi
  done
  mapfile -t pids < <(jobs -p)
  if ((${#pids[@]})); then kill "${pids[@]}" 2>/dev/null; fi
  wait 2>/dev/null
  chmod -R u+rwx "$ROOT" 2>/dev/null
  rm -rf "$ROOT"
}
trap cleanup EXIT

export PATH="$STUBS/phase2:$STUBS:$PATH" KUBECONFIG=/nonexistent STUB_REAL_TIMEOUT

RUN=nm-1765500000
W=worker-node
P1=main-postgres-11
P2=main-postgres-12
M0=main-mysql-mysql-0
M1=main-mysql-mysql-1
T=''
RC=''
START=0
ELAPSED_US=0
CASE_FAILS=()
PASSED=0
FAILED=0

epoch() { printf '%(%s)T' -1; }
now_us() { printf '%s' "${EPOCHREALTIME/[.,]/}"; }

# ---------------------------------------------------------------- set-up

# setup NAME: a fresh tree with the run directory present and the Node schedulable.
setup() {
  T="$ROOT/c/$1"
  mkdir -p "$T/runs/$RUN" "$T/log" "$T/state/db-switchover-stop" "$T/metric" "$T/scen" "$T/k"
  : >"$T/k/kubectl.log"
  : >"$T/k/cordon.log"
  : >"$T/scen/calls.log"
  : >"$T/stub.log"
  export DBSW_PHASE2_RUN_ROOT="$T/runs" DBSW_PHASE2_LOG_DIR="$T/log" DBSW_STATE_DIR="$T/state" \
    DBSW_PHASE2_METRIC_FILE="$T/metric/node_maintenance_db_switchover_phase2.prom" \
    DBSW_PHASE2_LOCK_FILE="$T/lock" DBSW_PHASE2_SCRIPT="$STUBS/phase2/db-switchover.sh" \
    DBSW_PHASE2_READYZ_SLEEP=0 SCEN_DIR="$T/scen" K="$T/k" STUB_LOG="$T/stub.log" NM_RUN_ID="$RUN"
  unset STUB_FLOCK_RELEASE
}

node_cordoned() { echo true >"$T/k/node_unsched"; }

# L RESULT DB FROM TO STEP CODE: a result line for the stub; @RUN@ and @W@ expand in the stub.
L() { printf 'result=%s run=@RUN@ db=%s worker=@W@ from=%s to=%s step=%s reason_code=%s reason="stub %s"' "$@" "$6"; }

# scen N KEY=VALUE...: the scenario for the stub's Nth database call.
scen() {
  local n=$1
  shift
  printf '%s\n' "$@" >"$T/scen/$n"
}

# state_file KEY=VALUE...: this run's state file for the worker, as an earlier step left it.
state_file() { printf '%s\n' "$@" >"$T/runs/$RUN/$W"; }

post_state() {
  POST_DEADLINE=$(($(epoch) + 800))
  state_file was_cordoned="${1:-0}" "pg_before=$P1" "deadline1=$POST_DEADLINE" "moves=mysql:$M0>$M1"
}

run_drv() {
  local t0
  START=$(epoch)
  t0=$(now_us)
  "$STUB_REAL_TIMEOUT" -k 5 300 "$BASH" "$DRIVER" "$@" >"$T/out" 2>"$T/err" </dev/null
  RC=$?
  END=$(epoch)
  ELAPSED_US=$(($(now_us) - t0))
}

# run_drv_piped: as Ansible runs the driver, with stdout and stderr on a pipe the caller reads to
# its end, so a child that holds either one keeps the caller waiting.
run_drv_piped() {
  START=$(epoch)
  "$STUB_REAL_TIMEOUT" -k 5 300 "$BASH" "$DRIVER" "$@" </dev/null 2>&1 | cat >"$T/err"
  RC=${PIPESTATUS[0]}
  END=$(epoch)
}

run_drv_norun() {
  local t0
  t0=$(now_us)
  env -u NM_RUN_ID "$STUB_REAL_TIMEOUT" -k 5 300 "$BASH" "$DRIVER" "$@" >"$T/out" 2>"$T/err" </dev/null
  RC=$?
  END=$(epoch)
  ELAPSED_US=$(($(now_us) - t0))
}

# ---------------------------------------------------------------- assertions

fail() { CASE_FAILS+=("$1"); }

expect_rc() {
  if [[ $RC != "$1" ]]; then fail "exit $RC, want $1 (stderr tail: $(tail -n 3 "$T/err" 2>/dev/null | tr '\n' '|'))"; fi
}

# calls_argv: the stub's argv lines, without the env part.
calls_argv() { sed 's/ | NM_RUN_ID=.*$//' "$T/scen/calls.log"; }

expect_calls() {
  local want got
  if (($#)); then want=$(printf '%s\n' "$@"); else want=''; fi
  got=$(calls_argv)
  if [[ $got != "$want" ]]; then fail "calls: got [${got//$'\n'/; }], want [${want//$'\n'/; }]"; fi
}

expect_cordon() {
  local want got
  if (($#)); then want=$(printf '%s\n' "$@"); else want=''; fi
  got=$(<"$T/k/cordon.log")
  if [[ $got != "$want" ]]; then fail "cordon log: got [${got//$'\n'/; }], want [${want//$'\n'/; }]"; fi
}

expect_node() {
  local got
  got=$(cat "$T/k/node_unsched" 2>/dev/null || echo false)
  if [[ $got != "$1" ]]; then fail "node unschedulable=$got, want $1"; fi
}

# expect_env OFFSET|=DEADLINE: every database call receives NM_RUN_ID=$RUN, DBSW_LOCK_HELD=1 and the
# same DBSW_DEADLINE_AT. OFFSET: the driver sets its window during the run, so the deadline lies
# between START + OFFSET and END + OFFSET whatever the machine's speed. =DEADLINE: exactly that.
expect_env() {
  local lo hi line d first='' n=0
  if [[ $1 == =* ]]; then
    lo=${1#=}
    hi=$lo
  else
    lo=$((START + $1))
    hi=$((END + $1))
  fi
  while IFS= read -r line; do
    [[ $line == publish-metric* ]] && continue
    n=$((n + 1))
    if [[ ! $line =~ \|\ NM_RUN_ID=$RUN\ DBSW_LOCK_HELD=1\ DBSW_DEADLINE_AT=([0-9]+)$ ]]; then
      fail "env triple wrong: $line"
      continue
    fi
    d=${BASH_REMATCH[1]}
    if [[ -z $first ]]; then first=$d; elif ((d != first)); then fail "calls carry different deadlines: $first and $d"; fi
    if ((d < lo || d > hi)); then fail "DBSW_DEADLINE_AT=$d, want $lo to $hi: $line"; fi
  done <"$T/scen/calls.log"
  if ((n == 0)); then fail "expect_env: no database call"; fi
}

# The last verdict line of this run's log; VERDICT, MOVES and REASON from it.
read_verdict() {
  local f="$T/log/$RUN.log" line=''
  VERDICT='' MOVES='' REASON='' VLINE=''
  if [[ -f $f ]]; then line=$(grep ' verdict=' "$f" | tail -n 1); fi
  VLINE=$line
  local re='^[0-9]{4}-[0-9]{2}-[0-9]{2}T[0-9]{2}:[0-9]{2}:[0-9]{2}Z run=([^ ]+) worker=([^ ]+) step=([^ ]+) verdict=([a-z-]+) moves="([^"]*)" reason="([^"]*)"$'
  if [[ $line =~ $re ]]; then
    VSTEP=${BASH_REMATCH[3]}
    VERDICT=${BASH_REMATCH[4]}
    MOVES=${BASH_REMATCH[5]}
    REASON=${BASH_REMATCH[6]}
    if [[ ${BASH_REMATCH[1]} != "$RUN" || ${BASH_REMATCH[2]} != "$W" ]]; then fail "verdict line names another run or worker: $line"; fi
  fi
}

expect_verdict() { # VERDICT STEP [MOVES]
  read_verdict
  if [[ $VERDICT != "$1" ]]; then fail "verdict '$VERDICT', want '$1' (line: $VLINE)"; fi
  if [[ ${VSTEP:-} != "$2" ]]; then fail "verdict step '${VSTEP:-}', want '$2'"; fi
  if (($# >= 3)) && [[ $MOVES != "$3" ]]; then fail "moves '$MOVES', want '$3'"; fi
  if [[ $(tail -n 1 "$T/err") != "$VLINE" ]]; then fail "the verdict line is not the last stderr line"; fi
}

expect_reason_has() {
  read_verdict
  if [[ $REASON != *"$1"* ]]; then fail "reason '$REASON' lacks '$1'"; fi
}

expect_stop() { # ORIGIN STEP
  local f="$T/runs/$RUN/STOP"
  if [[ ! -f $f ]]; then
    fail "no STOP file"
    return
  fi
  grep -qx "run=$RUN" "$f" || fail "STOP lacks run=$RUN: $(tr '\n' '|' <"$f")"
  grep -qx "worker=$1" "$f" || fail "STOP origin is not $1: $(tr '\n' '|' <"$f")"
  grep -qx "step=$2" "$f" || fail "STOP step is not $2: $(tr '\n' '|' <"$f")"
  grep -q '^reason=.' "$f" || fail "STOP has no reason"
}

expect_no_stop() { if [[ -e $T/runs/$RUN/STOP ]]; then fail "STOP written: $(tr '\n' '|' <"$T/runs/$RUN/STOP")"; fi; }

MARKER() { printf '%s' "$T/state/db-switchover-stop/$RUN"; }

expect_driver_marker() {
  local m
  m=$(MARKER)
  if [[ ! -f $m ]]; then
    fail "no script marker"
    return
  fi
  grep -qx "run=$RUN" "$m" || fail "marker lacks run=$RUN"
  grep -qx "worker=$W" "$m" || fail "marker lacks worker=$W"
  grep -qx 'writer=db-switchover-phase2.sh' "$m" || fail "marker not written by the driver"
  grep -q '^step=pre\|^step=final' "$m" || fail "marker lacks the step"
  if ! grep -q '^publish-metric' "$T/scen/calls.log"; then fail "publish-metric not called"; fi
}

expect_no_marker() {
  if [[ -e $(MARKER) ]]; then fail "a script marker exists"; fi
  if grep -q '^publish-metric' "$T/scen/calls.log"; then fail "publish-metric called"; fi
}

expect_state() { # KEY VALUE
  if ! grep -qx "$1=$2" "$T/runs/$RUN/$W" 2>/dev/null; then
    fail "state file lacks $1=$2: $(tr '\n' '|' <"$T/runs/$RUN/$W" 2>/dev/null)"
  fi
}

expect_readyz_calls() {
  local n
  n=$(grep -c '^get --raw=/readyz' "$T/k/kubectl.log")
  if ((n != $1)); then fail "readyz calls: $n, want $1"; fi
}

expect_no_kubectl_fault() {
  if grep -q NO-REQUEST-TIMEOUT "$T/k/kubectl.log"; then fail "a kubectl call without --request-timeout=20s"; fi
  if grep -q NO-SCENARIO "$T/scen/calls.log"; then fail "a script call with no scenario"; fi
}

# ---------------------------------------------------------------- pre

pg_ready_ok() { scen "$1" rc=0 "line=$(L no-op postgres "$P1" '' ready no-op)"; }
mysql_moved() { scen "$1" rc=0 "line=$(L moved mysql "$M0" "$M1" move moved)"; }

t_pre_clean() {
  setup pre_clean
  pg_ready_ok 1
  mysql_moved 2
  run_drv pre "$W"
  expect_rc 0
  expect_calls "pg-ready $W" "mysql-move $W"
  expect_env 900
  expect_verdict proceed pre "mysql:$M0>$M1"
  expect_state was_cordoned 0
  expect_state pg_before "$P1"
  expect_state moves "mysql:$M0>$M1"
  expect_no_stop
  expect_no_marker
  expect_cordon
  expect_no_kubectl_fault
  if ! grep -q -- "-k 10 " "$T/stub.log"; then fail "no timeout -k 10 call"; fi
}

t_pre_no_run_dir() {
  setup pre_no_run_dir
  rmdir "$T/runs/$RUN"
  pg_ready_ok 1
  mysql_moved 2
  run_drv pre "$W"
  expect_rc 0
  [[ -d $T/runs/$RUN ]] || fail "the run directory was not created"
  expect_calls "pg-ready $W" "mysql-move $W"
  expect_verdict proceed pre "mysql:$M0>$M1"
  expect_state was_cordoned 0
}

t_pre_pg_skip() {
  setup pre_pg_skip
  scen 1 rc=10 "line=$(L skip postgres "$P1" '' check replica-unhealthy)"
  run_drv pre "$W"
  expect_rc 10
  expect_calls "pg-ready $W"
  expect_verdict skip pre ''
  expect_no_stop
}

t_pre_mysql_skip() {
  setup pre_mysql_skip
  pg_ready_ok 1
  scen 2 rc=10 "line=$(L skip mysql "$M0" '' check node-cordoned)"
  run_drv pre "$W"
  expect_rc 10
  expect_calls "pg-ready $W" "mysql-move $W"
  expect_verdict skip pre ''
  expect_no_stop
  expect_no_marker
}

t_pre_pg_invalid() {
  setup pre_pg_invalid
  scen 1 rc=0 "line=$(L no-op postgres "$P1" '' ready no-op | sed 's/run=@RUN@/run=nm-1/')"
  run_drv pre "$W"
  expect_rc 10
  expect_calls "pg-ready $W"
  expect_verdict skip pre
}

t_pre_pg_rc2() {
  setup pre_pg_rc2
  scen 1 rc=2
  run_drv pre "$W"
  expect_rc 10
  expect_calls "pg-ready $W"
  expect_verdict skip pre
}

t_pre_pg_137() {
  setup pre_pg_137
  scen 1 rc=137
  run_drv pre "$W"
  expect_rc 10
  expect_calls "pg-ready $W"
  expect_verdict skip pre
  expect_no_stop
}

t_pre_pg_20() {
  setup pre_pg_20
  scen 1 rc=20 "line=$(L stop postgres "$P1" '' check unplanned-exit)"
  run_drv pre "$W"
  expect_rc 20
  expect_calls "pg-ready $W"
  expect_verdict stop pre ''
  expect_stop "$W" pre
  expect_no_marker
}

t_pre_mysql_21() {
  setup pre_mysql_21
  pg_ready_ok 1
  scen 2 rc=21 "line=$(L stop mysql "$M0" '' move-marker marker-unpersisted)"
  run_drv pre "$W"
  expect_rc 20
  expect_calls "pg-ready $W" "mysql-move $W" publish-metric
  expect_verdict stop pre ''
  expect_driver_marker
  grep -q "^result_line=result=stop run=$RUN db=mysql" "$(MARKER)" || fail "marker lacks the result line"
  expect_stop "$W" pre
}

t_pre_mysql_137() {
  setup pre_mysql_137
  pg_ready_ok 1
  scen 2 rc=137
  run_drv pre "$W"
  expect_rc 20
  expect_calls "pg-ready $W" "mysql-move $W" publish-metric
  expect_driver_marker
  expect_stop "$W" pre
}

t_pre_mysql_3() {
  setup pre_mysql_3
  pg_ready_ok 1
  scen 2 rc=3
  run_drv pre "$W"
  expect_rc 20
  expect_driver_marker
  expect_stop "$W" pre
}

t_pre_mysql_invalid_rc0() {
  setup pre_mysql_invalid_rc0
  pg_ready_ok 1
  scen 2 rc=0 "line=$(L moved mysql "$M0" "$M1" move moved | sed 's/worker=@W@/worker=worker-node-2/')"
  run_drv pre "$W"
  expect_rc 10
  expect_verdict skip pre ''
  expect_no_marker
  expect_no_stop
}

t_pre_mysql_rc2() {
  setup pre_mysql_rc2
  pg_ready_ok 1
  scen 2 rc=2
  run_drv pre "$W"
  expect_rc 10
  expect_verdict skip pre
  expect_no_marker
  expect_no_stop
}

t_pre_marker_present() {
  setup pre_marker_present
  printf 'run=%s\nworker=%s\n' "$RUN" "$W" >"$(MARKER)"
  run_drv pre "$W"
  expect_rc 22
  expect_calls
  expect_verdict blocked pre ''
  expect_stop "$W" pre
}

t_pre_stop_file_present() {
  setup pre_stop_file_present
  printf 'run=%s\nworker=worker-node-2\nstep=final\nreason=earlier\n' "$RUN" >"$T/runs/$RUN/STOP"
  run_drv pre "$W"
  expect_rc 22
  expect_calls
  expect_verdict blocked pre
  expect_stop worker-node-2 final
}

t_pre_marker_dir_unreadable() {
  setup pre_marker_dir_unreadable
  chmod 000 "$T/state/db-switchover-stop"
  run_drv pre "$W"
  chmod 755 "$T/state/db-switchover-stop"
  expect_rc 22
  expect_calls
  expect_verdict blocked pre
  expect_stop unknown pre
}

t_pre_run_dir_unreadable() {
  setup pre_run_dir_unreadable
  chmod 000 "$T/runs/$RUN"
  run_drv pre "$W"
  chmod 755 "$T/runs/$RUN"
  expect_rc 22
  expect_calls
  expect_verdict blocked pre
}

t_pre_marker_present_no_stop() {
  setup pre_marker_present_no_stop
  printf 'run=%s\nworker=worker-node-2\nstate\n' "$RUN" >"$(MARKER)"
  run_drv pre "$W"
  expect_rc 22
  expect_calls
  expect_stop worker-node-2 pre
}

t_pre_marker_unparsable_no_stop() {
  setup pre_marker_unparsable_no_stop
  printf 'garbage\nworker=Not A Node\n' >"$(MARKER)"
  run_drv pre "$W"
  expect_rc 22
  expect_calls
  expect_stop unknown pre
}

t_pre_pg_dispatch_marker_present() {
  setup pre_pg_dispatch_marker_present
  scen 1 rc=20 "line=$(L stop postgres '' '' dispatch-marker marker-present)" marker=worker-node-2
  run_drv pre "$W"
  expect_rc 22
  expect_calls "pg-ready $W"
  expect_verdict blocked pre ''
  expect_stop worker-node-2 pre
}

t_pre_mysql_move_metric_marker_present() {
  setup pre_mysql_move_metric_marker_present
  pg_ready_ok 1
  scen 2 rc=20 "line=$(L stop mysql "$M0" '' move-metric marker-present)" "marker=$W"
  run_drv pre "$W"
  expect_rc 20
  expect_calls "pg-ready $W" "mysql-move $W"
  expect_verdict stop pre
  expect_stop "$W" pre
}

t_pre_state_path_dir() {
  setup pre_state_path_dir
  mkdir -p "$T/runs/$RUN/$W"
  run_drv pre "$W"
  expect_rc 10
  expect_calls
  expect_verdict skip pre
  expect_reason_has state-unwritable
}

t_post_skip_uncordon_fails() {
  setup post_skip_uncordon_fails
  post_state
  node_cordoned
  : >"$T/k/cordon_fail"
  scen 1 rc=10 "line=$(L skip postgres "$P1" '' wait replica-unhealthy)"
  run_drv post-cordon "$W"
  expect_rc 10
  expect_verdict skip post-cordon
  expect_reason_has "uncordon failed"
  expect_node true
}

t_pre_pg_21() {
  setup pre_pg_21
  scen 1 rc=21 "line=$(L stop postgres "$P1" '' check marker-unpersisted)"
  run_drv pre "$W"
  expect_rc 20
  expect_calls "pg-ready $W"
  expect_verdict stop pre ''
  expect_stop "$W" pre
}

t_pre_marker_present_other_step() {
  setup pre_marker_present_other_step
  scen 1 rc=20 "line=$(L stop postgres '' '' check marker-present)"
  run_drv pre "$W"
  expect_rc 20
  expect_calls "pg-ready $W"
  expect_verdict stop pre ''
  expect_stop "$W" pre
}

t_pre_dispatch_marker_invalid_line() {
  setup pre_dispatch_marker_invalid_line
  scen 1 rc=20 "line=$(L stop postgres '' '' dispatch-marker marker-present | sed 's/run=@RUN@/run=nm-1/')" marker=worker-node-2
  run_drv pre "$W"
  expect_rc 20
  expect_verdict stop pre
  expect_stop "$W" pre
}

t_pre_node_unreadable() {
  setup pre_node_unreadable
  echo fail >"$T/k/node_mode"
  run_drv pre "$W"
  expect_rc 10
  expect_calls
  expect_verdict skip pre ''
  expect_reason_has node-unreadable
  expect_no_kubectl_fault
}

t_pre_node_malformed() {
  setup pre_node_malformed
  echo malformed >"$T/k/node_mode"
  run_drv pre "$W"
  expect_rc 10
  expect_calls
  expect_verdict skip pre
  expect_reason_has node-unreadable
}

t_pre_retry_cordoned() {
  setup pre_retry_cordoned
  state_file was_cordoned=0 "pg_before=$P2" deadline1=1 moves=
  node_cordoned
  pg_ready_ok 1
  mysql_moved 2
  run_drv pre "$W"
  expect_rc 0
  expect_state was_cordoned 1
  expect_state pg_before "$P1"
  expect_cordon
}

t_pre_prune() {
  setup pre_prune
  mkdir -p "$T/runs/nm-1000" "$T/runs/nm-2000"
  printf 'x\n' >"$T/log/nm-1000.log"
  printf 'x\n' >"$T/log/nm-2000.log"
  touch -t 202001010000 "$T/runs/nm-1000" "$T/log/nm-1000.log" "$T/runs/$RUN"
  pg_ready_ok 1
  mysql_moved 2
  run_drv pre "$W"
  expect_rc 0
  [[ ! -e $T/runs/nm-1000 && ! -e $T/log/nm-1000.log ]] || fail "an old run directory or log stayed"
  [[ -d $T/runs/nm-2000 && -f $T/log/nm-2000.log ]] || fail "a recent run directory or log was pruned"
  [[ -d $T/runs/$RUN ]] || fail "the current run directory was pruned"
}

# ---------------------------------------------------------------- post-cordon

t_post_moved() {
  setup post_moved
  post_state
  node_cordoned
  scen 1 rc=0 "line=$(L moved postgres "$P1" "$P2" wait moved)"
  run_drv post-cordon "$W"
  expect_rc 0
  expect_calls "pg-wait $W --before $P1"
  expect_env "=$POST_DEADLINE"
  expect_verdict proceed post-cordon "mysql:$M0>$M1 postgres:$P1>$P2"
  expect_state moves "mysql:$M0>$M1 postgres:$P1>$P2"
  expect_cordon
}

t_post_noop_before_equal() {
  setup post_noop_before_equal
  post_state
  node_cordoned
  scen 1 rc=0 "line=$(L no-op postgres "$P1" '' wait no-op)"
  run_drv post-cordon "$W"
  expect_rc 0
  expect_verdict proceed post-cordon "mysql:$M0>$M1"
  expect_cordon
}

t_post_noop_before_differs() {
  setup post_noop_before_differs
  post_state
  node_cordoned
  scen 1 rc=0 "line=$(L no-op postgres "$P2" '' wait no-op)"
  run_drv post-cordon "$W"
  expect_rc 10
  expect_verdict skip post-cordon "mysql:$M0>$M1"
  expect_cordon "uncordon $W"
  expect_node false
}

t_post_skip_owned() {
  setup post_skip_owned
  post_state 0
  node_cordoned
  scen 1 rc=10 "line=$(L skip postgres "$P1" '' wait replica-unhealthy)"
  run_drv post-cordon "$W"
  expect_rc 10
  expect_verdict skip post-cordon
  expect_cordon "uncordon $W"
  expect_node false
  # After the uncordon the driver reads the Node again.
  [[ $(grep -c "^get node $W -o json" "$T/k/kubectl.log") -ge 1 ]] || fail "no Node read after the uncordon"
}

t_post_skip_foreign() {
  setup post_skip_foreign
  post_state 1
  node_cordoned
  scen 1 rc=10 "line=$(L skip postgres "$P1" '' wait replica-unhealthy)"
  run_drv post-cordon "$W"
  expect_rc 10
  expect_verdict skip post-cordon
  expect_cordon
  expect_node true
}

t_post_stop_owned() {
  setup post_stop_owned
  post_state 0
  node_cordoned
  scen 1 rc=20 "line=$(L stop postgres "$P1" '' wait unplanned-exit)"
  run_drv post-cordon "$W"
  expect_rc 20
  expect_verdict stop post-cordon
  expect_cordon "uncordon $W"
  expect_node false
  expect_stop "$W" post-cordon
  expect_no_marker
}

t_post_dispatch_marker() {
  setup post_dispatch_marker
  post_state 0
  node_cordoned
  scen 1 rc=20 "line=$(L stop postgres '' '' dispatch-marker marker-present)" marker=worker-node-2
  run_drv post-cordon "$W"
  expect_rc 22
  expect_verdict blocked post-cordon
  expect_cordon "uncordon $W"
  expect_stop worker-node-2 post-cordon
}

t_post_state_unreadable() {
  setup post_state_unreadable
  node_cordoned
  run_drv post-cordon "$W"
  expect_rc 20
  expect_calls
  expect_verdict stop post-cordon
  expect_stop "$W" post-cordon
  expect_cordon
}

# ---------------------------------------------------------------- final

mc_ok() { scen "$1" rc=0 "line=$(L no-op mysql "$M1" '' check no-op)"; }
pc_ok() { scen "$1" rc=0 "line=$(L no-op postgres "$P2" '' check no-op)"; }
mc_pow() { scen "$1" rc=10 "line=$(L skip mysql "$M0" '' check primary-on-worker)"; }
pc_pow() { scen "$1" rc=10 "line=$(L skip postgres "$P1" '' check primary-on-worker)"; }

final_setup() {
  setup "$1"
  post_state "${2:-0}"
  node_cordoned
}

t_final_f2() {
  final_setup final_f2
  mc_ok 1
  pc_ok 2
  run_drv final "$W"
  expect_rc 0
  expect_calls "mysql-check $W" "pg-check $W"
  expect_env 600
  expect_verdict proceed final "mysql:$M0>$M1"
  expect_cordon
  expect_no_stop
  expect_readyz_calls 0
}

t_final_f1() {
  final_setup final_f1
  scen 1 rc=20 "line=$(L stop mysql "$M1" '' check unplanned-exit)"
  run_drv final "$W"
  expect_rc 20
  expect_verdict stop final
  expect_stop "$W" final
  expect_cordon "uncordon $W"
  expect_no_marker
}

t_final_mysql_check_dispatch_marker() {
  final_setup final_mysql_check_dispatch_marker
  scen 1 rc=20 "line=$(L stop mysql '' '' dispatch-marker marker-present)" marker=worker-node-2
  run_drv final "$W"
  expect_rc 22
  expect_calls "mysql-check $W"
  expect_verdict blocked final
  expect_stop worker-node-2 final
  expect_cordon "uncordon $W"
}

t_final_r2_dispatch_marker() {
  final_setup final_r2_dispatch_marker
  mc_pow 1
  pc_ok 2
  scen 3 rc=20 "line=$(L stop mysql '' '' dispatch-marker marker-unreadable)"
  run_drv final "$W"
  expect_rc 22
  expect_calls "mysql-check $W" "pg-check $W" "mysql-move $W"
  expect_verdict blocked final
  expect_stop unknown final
  expect_node false
  expect_no_marker
}

t_final_f3_foreign_cordon() {
  final_setup final_f3_foreign_cordon 1
  mc_pow 1
  pc_pow 2
  run_drv final "$W"
  expect_rc 10
  expect_calls "mysql-check $W" "pg-check $W"
  expect_verdict awaiting-reboot final
  expect_cordon
  expect_node true
}

t_final_f3_mysql_retry() {
  final_setup final_f3_mysql_retry
  mc_pow 1
  pc_ok 2
  scen 3 rc=0 "line=$(L moved mysql "$M0" "$M1" move moved)"
  mc_ok 4
  pc_ok 5
  run_drv final "$W"
  expect_rc 0
  expect_calls "mysql-check $W" "pg-check $W" "mysql-move $W" "mysql-check $W" "pg-check $W"
  expect_env 600
  expect_cordon "uncordon $W" "cordon $W"
  expect_node true
  expect_readyz_calls 1
  expect_verdict proceed final "mysql:$M0>$M1 mysql:$M0>$M1"
}

t_final_f3_pg_retry() {
  final_setup final_f3_pg_retry
  mc_ok 1
  pc_pow 2
  scen 3 rc=0 "line=$(L moved postgres "$P1" "$P2" wait moved)"
  mc_ok 4
  pc_ok 5
  run_drv final "$W"
  expect_rc 0
  expect_calls "mysql-check $W" "pg-check $W" "pg-wait $W --before $P1" "mysql-check $W" "pg-check $W"
  expect_cordon "uncordon $W" "cordon $W"
  expect_node true
  expect_verdict proceed final "mysql:$M0>$M1 postgres:$P1>$P2"
}

t_final_r4_noop() {
  final_setup final_r4_noop
  mc_ok 1
  pc_pow 2
  scen 3 rc=0 "line=$(L no-op postgres "$P1" '' wait no-op)"
  run_drv final "$W"
  expect_rc 10
  expect_calls "mysql-check $W" "pg-check $W" "pg-wait $W --before $P1"
  expect_readyz_calls 0
  expect_verdict awaiting-reboot final
  expect_cordon "uncordon $W" "cordon $W" "uncordon $W"
  expect_node false
}

t_final_r2_stop() {
  final_setup final_r2_stop
  mc_pow 1
  pc_ok 2
  scen 3 rc=20 "line=$(L stop mysql "$M0" "$M1" move-final postcondition)"
  run_drv final "$W"
  expect_rc 20
  expect_verdict stop final
  expect_stop "$W" final
  expect_node false
  expect_no_marker
}

t_final_r4_stop() {
  final_setup final_r4_stop
  mc_ok 1
  pc_pow 2
  scen 3 rc=20 "line=$(L stop postgres "$P1" '' wait unplanned-exit)"
  run_drv final "$W"
  expect_rc 20
  expect_verdict stop final
  expect_stop "$W" final
  expect_cordon "uncordon $W" "cordon $W" "uncordon $W"
  expect_node false
}

t_final_r2_wrong_run() {
  final_setup final_r2_wrong_run
  mc_pow 1
  pc_ok 2
  scen 3 rc=0 "line=$(L moved mysql "$M0" "$M1" move moved | sed 's/run=@RUN@/run=nm-1/')"
  run_drv final "$W"
  expect_rc 10
  expect_verdict awaiting-reboot final "mysql:$M0>$M1"
  expect_no_marker
  expect_no_stop
  expect_node false
}

t_final_f2_wrong_run() {
  final_setup final_f2_wrong_run
  scen 1 rc=0 "line=$(L no-op mysql "$M1" '' check no-op | sed 's/run=@RUN@/run=nm-1/')"
  pc_ok 2
  run_drv final "$W"
  expect_rc 10
  expect_calls "mysql-check $W" "pg-check $W"
  expect_verdict awaiting-reboot final
}

t_final_f2_empty_stdout() {
  final_setup final_f2_empty_stdout
  scen 1 rc=0
  scen 2 rc=0
  run_drv final "$W"
  expect_rc 10
  expect_calls "mysql-check $W" "pg-check $W"
  expect_verdict awaiting-reboot final
  expect_cordon "uncordon $W"
}

t_final_pg_check_137() {
  final_setup final_pg_check_137
  mc_ok 1
  scen 2 rc=137
  run_drv final "$W"
  expect_rc 10
  expect_verdict awaiting-reboot final
  expect_no_stop
}

t_final_r4_event_unrecorded() {
  final_setup final_r4_event_unrecorded
  mc_ok 1
  pc_pow 2
  scen 3 rc=10 "line=$(L skip postgres "$P1" "$P2" wait event-unrecorded)"
  run_drv final "$W"
  expect_rc 10
  expect_readyz_calls 0
  expect_verdict awaiting-reboot final
}

t_final_r5_guard_exhausted() {
  final_setup final_r5_guard_exhausted
  echo fail >"$T/k/readyz"
  mc_pow 1
  pc_ok 2
  scen 3 rc=0 "line=$(L moved mysql "$M0" "$M1" move moved)"
  run_drv final "$W"
  expect_rc 30
  expect_calls "mysql-check $W" "pg-check $W" "mysql-move $W"
  expect_readyz_calls 18
  expect_cordon "uncordon $W" "cordon $W"
  expect_node true
  expect_verdict abort final "mysql:$M0>$M1 mysql:$M0>$M1"
  expect_no_stop
}

t_final_r6_primary_back() {
  final_setup final_r6_primary_back
  mc_pow 1
  pc_ok 2
  scen 3 rc=0 "line=$(L moved mysql "$M0" "$M1" move moved)"
  mc_pow 4
  pc_ok 5
  run_drv final "$W"
  expect_rc 10
  expect_calls "mysql-check $W" "pg-check $W" "mysql-move $W" "mysql-check $W" "pg-check $W"
  expect_verdict awaiting-reboot final
  expect_node false
}

t_final_f4_check_to_set() {
  final_setup final_f4_check_to_set
  scen 1 rc=0 "line=$(L no-op mysql "$M1" "$M0" check no-op)"
  pc_ok 2
  run_drv final "$W"
  expect_rc 10
  expect_calls "mysql-check $W" "pg-check $W"
  expect_verdict awaiting-reboot final
}

t_final_f4_pg_check_no_from() {
  final_setup final_f4_pg_check_no_from
  mc_ok 1
  scen 2 rc=10 "line=$(L skip postgres '' '' check primary-on-worker)"
  run_drv final "$W"
  expect_rc 10
  expect_calls "mysql-check $W" "pg-check $W"
  expect_verdict awaiting-reboot final
}

# ---------------------------------------------------------------- the validator

# validate CMD RC BEFORE LINE: runs the driver's valid_result on LINE (one line, newline added)
# and prints 0 (accepted), 1 (rejected) or a load failure.
validate() {
  local f="$T/v.out"
  printf '%s\n' "$4" >"$f"
  (
    # shellcheck source=SCRIPTDIR/../files/db-switchover-phase2.sh
    source "$DRIVER" || exit 90
    declare -F valid_result >/dev/null || exit 91
    # shellcheck disable=SC2034 # valid_result compares the line's run= and worker= with these
    RUN_ID=$RUN WORKER=$W
    valid_result "$1" "$2" "$f" "$3"
  ) >/dev/null 2>&1
  printf '%s' "$?"
}

vline() { L "$@" | sed -e "s/@RUN@/$RUN/" -e "s/@W@/$W/"; }

expect_valid() { # WANT CMD RC BEFORE LINE
  local got
  got=$(validate "$2" "$3" "$4" "$5")
  if [[ $got != "$1" ]]; then fail "valid_result $2 $3 '$5': $got, want $1"; fi
}

t_validate_pg_wait_noop_before_equal() {
  setup v1
  expect_valid 0 pg-wait 0 "$P1" "$(vline no-op postgres "$P1" '' wait no-op)"
}
t_validate_pg_wait_noop_before_differs() {
  setup v2
  expect_valid 1 pg-wait 0 "$P1" "$(vline no-op postgres "$P2" '' wait no-op)"
}
t_validate_primary_on_worker_from_set() {
  setup v3
  expect_valid 0 pg-check 10 '' "$(vline skip postgres "$P1" '' check primary-on-worker)"
}
t_validate_primary_on_worker_from_empty() {
  setup v4
  expect_valid 1 pg-check 10 '' "$(vline skip postgres '' '' check primary-on-worker)"
}
t_validate_pg_wait_primary_on_worker_from_set() {
  setup v5
  expect_valid 0 pg-wait 10 "$P1" "$(vline skip postgres "$P1" '' wait primary-on-worker)"
}
t_validate_pg_wait_primary_on_worker_from_empty() {
  setup v6
  expect_valid 1 pg-wait 10 "$P1" "$(vline skip postgres '' '' wait primary-on-worker)"
}
t_validate_two_lines() {
  setup v7
  local l
  l=$(vline no-op mysql "$M1" '' check no-op)
  expect_valid 0 mysql-check 0 '' "$l"
  expect_valid 1 mysql-check 0 '' "$l"$'\n'"$l"
}
t_validate_wrong_db() {
  setup v8
  expect_valid 1 mysql-check 0 '' "$(vline no-op postgres "$M1" '' check no-op)"
}
t_validate_wrong_worker() {
  setup v9
  expect_valid 1 mysql-check 0 '' "$(vline no-op mysql "$M1" '' check no-op | sed "s/worker=$W/worker=worker-node-2/")"
}
t_validate_move_to_empty() {
  setup v10
  expect_valid 1 mysql-move 0 '' "$(vline moved mysql "$M0" '' move moved)"
}
t_validate_move_from_equals_to() {
  setup v11
  expect_valid 1 mysql-move 0 '' "$(vline moved mysql "$M0" "$M0" move moved)"
}
t_validate_pg_wait_moved_from_not_before() {
  setup v12
  expect_valid 0 pg-wait 0 "$P1" "$(vline moved postgres "$P1" "$P2" wait moved)"
  expect_valid 1 pg-wait 0 "$P1" "$(vline moved postgres "$P2" "$P1" wait moved)"
}

# ---------------------------------------------------------------- status and clear-unfinished

METRIC_NAME=node_maintenance_db_switchover_unfinished

t_status_stop_and_log() {
  setup status_stop_and_log
  printf 'run=%s\nworker=%s\nstep=final\nreason=r6\n' "$RUN" "$W" >"$T/runs/$RUN/STOP"
  {
    printf '2026-12-12T10:00:00Z run=%s worker=%s step=pre verdict=proceed moves="" reason="a"\n' "$RUN" "$W"
    printf '2026-12-12T10:00:01Z run=%s worker=%s step=pre note="x"\n' "$RUN" "$W"
    printf '2026-12-12T10:00:02Z run=%s worker=worker-node-2 step=pre verdict=skip moves="" reason="b"\n' "$RUN"
    printf '2026-12-12T10:00:03Z run=%s worker=%s step=final verdict=stop moves="" reason="c"\n' "$RUN" "$W"
  } >"$T/log/$RUN.log"
  {
    printf '%s{worker="%s",outcome="stopped",run="%s"} 1\n' "$METRIC_NAME" "$W" "$RUN"
    printf '%s{worker="worker-node-2",outcome="skipped",run="nm-1"} 1\n' "$METRIC_NAME"
  } >"$DBSW_PHASE2_METRIC_FILE"
  run_drv_norun status "$RUN"
  expect_rc 0
  local o
  o=$(<"$T/out")
  [[ $o == *"run: $RUN"* ]] || fail "status lacks the run ID"
  [[ $o == *"stop: step=final"* ]] || fail "status lacks the STOP file"
  [[ $o == *'verdict=stop moves="" reason="c"'* ]] || fail "status lacks the last verdict of $W"
  [[ $o != *'reason="a"'* ]] || fail "status prints an earlier verdict of $W"
  [[ $o == *'verdict=skip moves="" reason="b"'* ]] || fail "status lacks worker-node-2's verdict"
  [[ $o == *"metric (this run): $METRIC_NAME{worker=\"$W\""* ]] || fail "this run's metric line not marked"
  [[ $o == *"metric (other run): $METRIC_NAME{worker=\"worker-node-2\""* ]] || fail "the other run's metric line not marked"
}

t_status_newest_no_log() {
  setup status_newest_no_log
  local new=nm-1765600000
  printf '2026-12-12T10:00:00Z run=%s worker=%s step=pre verdict=proceed moves="" reason="old"\n' "$RUN" "$W" >"$T/log/$RUN.log"
  touch -t 202601010000 "$T/runs/$RUN"
  mkdir "$T/runs/$new"
  run_drv_norun status
  expect_rc 0
  local o
  o=$(<"$T/out")
  [[ $o == *"run: $new"* ]] || fail "status did not pick the newest run: $o"
  [[ $o == *"stop: none"* ]] || fail "status lacks 'stop: none'"
  [[ $o == *"log: none"* ]] || fail "status lacks 'log: none'"
  [[ $o != *'reason="old"'* ]] || fail "status printed an older run's log"
  [[ $o == *"metric: none"* ]] || fail "status lacks 'metric: none'"
}

t_clear_unfinished() {
  setup clear_unfinished
  local mf=$DBSW_PHASE2_METRIC_FILE
  {
    printf '%s{worker="%s",outcome="skipped",run="%s"} 1\n' "$METRIC_NAME" "$W" "$RUN"
    printf '%s{worker="%s",outcome="skipped",run="nm-1"} 1\n' "$METRIC_NAME" "$W"
    printf '%s{worker="worker-node-2",outcome="stopped",run="%s"} 1\n' "$METRIC_NAME" "$RUN"
    printf '%s{worker="%s",outcome="skipped",run="%s1"} 1\n' "$METRIC_NAME" "$W" "$RUN"
  } >"$mf"
  run_drv_norun clear-unfinished "$W" "$RUN"
  expect_rc 0
  local want
  want=$(printf '%s{worker="%s",outcome="skipped",run="nm-1"} 1\n%s{worker="worker-node-2",outcome="stopped",run="%s"} 1\n%s{worker="%s",outcome="skipped",run="%s1"} 1' \
    "$METRIC_NAME" "$W" "$METRIC_NAME" "$RUN" "$METRIC_NAME" "$W" "$RUN")
  [[ $(<"$mf") == "$want" ]] || fail "metric file after clear: $(tr '\n' '|' <"$mf")"
  [[ $(perl -e 'printf "%o", (stat $ARGV[0])[2] & 07777' "$mf") == 644 ]] || fail "metric file mode is not 0644"
  grep -q -- '-E 75 -w 60' "$T/stub.log" || fail "clear-unfinished did not take the lock with -w 60"
  local f
  for f in "$T/metric"/*; do
    if [[ $f != *.prom ]]; then fail "a temp file stayed in the metric directory: $f"; fi
  done
  run_drv_norun clear-unfinished "$W" "$RUN"
  expect_rc 3
  [[ $(<"$mf") == "$want" ]] || fail "a second clear changed the file"
  run_drv_norun clear-unfinished worker-node-2 nm-1
  expect_rc 3
}

t_clear_unfinished_rewrite_fails() {
  setup clear_unfinished_rewrite_fails
  local mf=$DBSW_PHASE2_METRIC_FILE line
  line=$(printf '%s{worker="%s",outcome="skipped",run="%s"} 1' "$METRIC_NAME" "$W" "$RUN")
  printf '%s\n' "$line" >"$mf"
  chmod 0555 "$T/metric"
  run_drv_norun clear-unfinished "$W" "$RUN"
  chmod 0755 "$T/metric"
  expect_rc 2
  [[ $(<"$mf") == "$line" ]] || fail "the line did not stay: $(tr '\n' '|' <"$mf")"
}

t_clear_unfinished_lock_busy() {
  setup clear_unfinished_lock_busy
  local mf=$DBSW_PHASE2_METRIC_FILE holder
  printf '%s{worker="%s",outcome="skipped",run="%s"} 1\n' "$METRIC_NAME" "$W" "$RUN" >"$mf"
  # shellcheck disable=SC2016 # perl code
  perl -MFcntl=:flock -e 'open(my $f, ">>", $ARGV[0]) or die; flock($f, LOCK_EX) or die;
    open(my $r, ">", $ARGV[1]) or die; close $r; sleep 120' "$T/lock" "$T/held" &
  holder=$!
  local i
  for ((i = 0; i < 100; i++)); do
    [[ -e $T/held ]] && break
    sleep 0.1
  done
  [[ -e $T/held ]] || fail "the lock holder did not start"
  # The flock stub ends a contended -E wait at once when this file exists; the log shows -w 60.
  : >"$T/release"
  export STUB_FLOCK_RELEASE="$T/release"
  run_drv_norun clear-unfinished "$W" "$RUN"
  unset STUB_FLOCK_RELEASE
  kill "$holder" 2>/dev/null
  wait "$holder" 2>/dev/null
  expect_rc 4
  ((ELAPSED_US < 61000000)) || fail "clear-unfinished took ${ELAPSED_US} us"
  grep -q 'flock-blocked' "$T/stub.log" || fail "flock never met the held lock"
  grep -q -- '-E 75 -w 60' "$T/stub.log" || fail "the lock wait is not -w 60"
  grep -q "run=\"$RUN\"" "$mf" || fail "the line was removed without the lock"
}

# ---------------------------------------------------------------- usage and children

t_no_run_id() {
  setup no_run_id
  run_drv_norun pre "$W"
  expect_rc 2
  expect_calls
}

t_bad_run_id() {
  setup bad_run_id
  NM_RUN_ID='../evil' run_drv pre "$W"
  expect_rc 2
  expect_calls
  NM_RUN_ID='' run_drv pre "$W"
  expect_rc 2
  expect_calls
}

t_child_holds_stderr() {
  setup child_holds_stderr
  scen 1 rc=0 "line=$(L no-op postgres "$P1" '' ready no-op)" child=1
  mysql_moved 2
  local t_end
  run_drv_piped pre "$W"
  t_end=$(now_us)
  expect_rc 0
  [[ -f $T/scen/child.pid ]] || fail "the stub left no child"
  kill -0 "$(<"$T/scen/child.pid")" 2>/dev/null || fail "the child is not running, so the case proves nothing"
  local s_end
  s_end=$(<"$T/scen/exit.time")
  (((t_end - s_end) < 5000000)) || fail "the driver returned $(((t_end - s_end) / 1000)) ms after the script's exit"
}

# ---------------------------------------------------------------- runner

mapfile -t ALL < <(declare -F | awk '{print $3}' | grep '^t_' | sed 's/^t_//')
if [[ ${1:-} == --list ]]; then
  printf '%s\n' "${ALL[@]}"
  exit 0
fi
if (($#)); then CASES=("$@"); else CASES=("${ALL[@]}"); fi

for c in "${CASES[@]}"; do
  if ! declare -F "t_$c" >/dev/null; then
    echo "FAIL $c: no such case"
    FAILED=$((FAILED + 1))
    continue
  fi
  CASE_FAILS=()
  "t_$c"
  if ((${#CASE_FAILS[@]} == 0)); then
    echo "PASS $c"
    PASSED=$((PASSED + 1))
  else
    echo "FAIL $c"
    printf '    %s\n' "${CASE_FAILS[@]}"
    FAILED=$((FAILED + 1))
  fi
done
echo "summary: $PASSED passed, $FAILED failed, $((PASSED + FAILED)) cases"
((FAILED == 0))
