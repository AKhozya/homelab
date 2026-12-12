#!/usr/bin/env bash
# Offline test of the db-switchover wiring of phase2.yml. It runs the production task files through
# db-switchover-phase2-include-test.yml against fake hosts (all ansible_connection=local), a stub
# driver, stub ssh, bash, kubectl and telegram-notify.sh, and a temp state directory. It touches no
# cluster and no node: KUBECONFIG and kubeconfig_path are /nonexistent, and kubectl is a stub.
# One case runs the real db-switchover-phase2.sh under the stubs of its own test.
# Needs ansible-playbook, jq, perl and GNU timeout.
# Run: bash node-maintenance/ansible/tests/test-db-switchover-phase2-include.sh [-j JOBS] [case ...]
#   JOBS cases run at once (default 4); a case name drops its t_ prefix.
set -euo pipefail

JOBS=4
if [[ ${1:-} == -j ]]; then
  JOBS=$2
  shift 2
fi
[[ $JOBS =~ ^[1-9][0-9]*$ ]] || {
  echo "usage: -j takes a whole number above 0" >&2
  exit 2
}

HERE="$(cd "$(dirname "$0")" && pwd)"
PLAYBOOK="$HERE/db-switchover-phase2-include-test.yml"
TMP="$(mktemp -d)"
# KEEP_TMP=1 keeps the case directories (ansible output, state, report) for a failing case.
cleanup() {
  chmod -R u+rwx "$TMP" 2>/dev/null || true
  if [[ -n ${KEEP_TMP:-} ]]; then
    echo "kept $TMP"
    return
  fi
  rm -rf "$TMP"
}
trap cleanup EXIT
export KUBECONFIG=/nonexistent

W1=worker-node
W2=worker-node-2
VM=immich-vm
CP=cp-node
# Done markers are touched at the current time, so the flag must be older.
FLAG_TIME=202601010000.00
PASS_PROBE='boot=2026-12-12T04:10:00 log_martians_all=1 log_martians_default=1 default_route=static'
STOP_TG="🛑 CRITICAL phase2 db-switchover stop at $W1 step pre: no further node is rebooted this run."

for tool in ansible-playbook jq perl; do
  command -v "$tool" >/dev/null || {
    echo "setup: $tool required" >&2
    exit 2
  }
done
# The real driver's timeout stub runs GNU timeout, as its own test does.
STUB_REAL_TIMEOUT="$(command -v gnutimeout || command -v gtimeout || command -v timeout)" || STUB_REAL_TIMEOUT=''
if [[ -z $STUB_REAL_TIMEOUT || $("$STUB_REAL_TIMEOUT" --version 2>/dev/null) != *"GNU coreutils"* ]]; then
  echo "setup: GNU timeout (gnutimeout, gtimeout or timeout) required" >&2
  exit 2
fi
DBSW_TEST_DRIVER="$HERE/../roles/db_switchover/files/db-switchover-phase2.sh"
DBSW_TEST_STUBS="$HERE/../roles/db_switchover/tests/stubs"
export STUB_REAL_TIMEOUT DBSW_TEST_DRIVER DBSW_TEST_STUBS

mkdir -p "$TMP/bin" "$TMP/shim" "$TMP/shim-tail" "$TMP/cases"

cat >"$TMP/inventory.yml" <<EOF
all:
  vars:
    ansible_connection: local
    ansible_python_interpreter: "{{ ansible_playbook_python }}"
  children:
    control_plane:
      hosts:
        $CP: {ansible_host: 192.0.2.10}
    workers:
      hosts:
        $W1: {ansible_host: 192.0.2.11}
        $W2: {ansible_host: 192.0.2.12}
        $VM: {ansible_host: 192.0.2.13}
    virtual:
      hosts:
        $VM: {}
EOF

# The stub driver: per attempt, worker and step, scen/<attempt>/<worker>.<step> sets rc, verdict,
# moves, reason, stop (STOP origin to write if none exists) and log (0: no verdict line, as a crash).
cat >"$TMP/bin/driver" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
step=$1 worker=$2
C=${DBSW_TEST_CASE:?}
attempt=$(<"$C/attempt")
printf '%s %s %s NM_RUN_ID=%s\n' "$attempt" "$step" "$worker" "${NM_RUN_ID-<unset>}" >>"$C/calls"
# As the real driver: a run ID outside RUN_ID_RE is a usage error, with no verdict line.
if [[ ! ${NM_RUN_ID:-} =~ ^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$ ]]; then
  echo "stub driver: usage: NM_RUN_ID must be set" >&2
  exit 2
fi
rc=0 verdict=proceed moves='' reason='stub: go on' stop='' stop_reason='written by the driver' log=1
f="$C/scen/$attempt/$worker.$step"
if [[ -f $f ]]; then
  # shellcheck disable=SC1090 # the scenario file
  source "$f"
fi
run_dir="$C/runs/$NM_RUN_ID"
if [[ -n $stop && -d $run_dir && ! -e $run_dir/STOP ]]; then
  printf 'run=%s\nworker=%s\nstep=%s\nreason=%s\n' "$NM_RUN_ID" "$stop" "$step" "$stop_reason" >"$run_dir/STOP"
fi
if [[ $log == 1 ]]; then
  # A note line that holds "verdict=stop" must not count as a verdict line.
  note="2026-12-12T04:00:00Z run=$NM_RUN_ID worker=$worker step=$step note=\"stub: result=stop verdict=stop\""
  line="2026-12-12T04:00:01Z run=$NM_RUN_ID worker=$worker step=$step verdict=$verdict moves=\"$moves\" reason=\"$reason\""
  mkdir -p "$C/log"
  printf '%s\n%s\n' "$note" "$line" >>"$C/log/$NM_RUN_ID.log"
  printf '%s\n%s\n' "$note" "$line" >&2
fi
exit "$rc"
EOF

# The real driver under its own test's stubs (id, flock, timeout, kubectl, db-switchover.sh). Every
# path is in the case directory: the stub id passes check_root, and the pre step prunes other runs.
cat >"$TMP/bin/real-driver" <<'EOF'
#!/usr/bin/env bash
set -euo pipefail
C=${DBSW_TEST_CASE:?}
STUBS=${DBSW_TEST_STUBS:?}
export PATH="$STUBS/phase2:$STUBS:$PATH" KUBECONFIG=/nonexistent STUB_REAL_TIMEOUT="${STUB_REAL_TIMEOUT:?}" \
  DBSW_PHASE2_RUN_ROOT="$C/runs" DBSW_PHASE2_LOG_DIR="$C/log" DBSW_STATE_DIR="$C/dbsw-state" \
  DBSW_PHASE2_METRIC_FILE="$C/metric/node_maintenance_db_switchover_phase2.prom" \
  DBSW_PHASE2_LOCK_FILE="$C/lock" DBSW_PHASE2_SCRIPT="$STUBS/phase2/db-switchover.sh" \
  DBSW_PHASE2_READYZ_SLEEP=0 SCEN_DIR="$C/dscen" K="$C/k" STUB_LOG="$C/stub.log"
exec "${DBSW_TEST_DRIVER:?}" "$@"
EOF

# Stand-ins for the report's probes: ssh gets node-maintenance@<ip> and the probe; bash gets -c.
cat >"$TMP/bin/fake-ssh" <<'EOF'
#!/usr/bin/env bash
host=''
for a in "$@"; do
  if [[ $a == node-maintenance@* ]]; then host=${a#node-maintenance@}; fi
done
f="$DBSW_TEST_CASE/probe/$host"
if [[ -f $f ]]; then cat "$f"; else echo "$PASS_PROBE"; fi
EOF
cat >"$TMP/bin/fake-bash" <<'EOF'
#!/usr/bin/env bash
f="$DBSW_TEST_CASE/probe/cp"
if [[ -f $f ]]; then cat "$f"; else echo "$PASS_PROBE"; fi
EOF
cat >"$TMP/bin/notify" <<'EOF'
#!/usr/bin/env bash
printf '%s\n' "$1" >>"$DBSW_TEST_CASE/telegram"
EOF
cat >"$TMP/shim/kubectl" <<'EOF'
#!/usr/bin/env bash
if [[ -f $DBSW_TEST_CASE/n8n.json ]]; then cat "$DBSW_TEST_CASE/n8n.json"; exit 0; fi
echo "kubectl stub: no cluster here" >&2
exit 1
EOF
printf '#!/usr/bin/env bash\nexit 1\n' >"$TMP/shim-tail/tail"
chmod +x "$TMP/bin/"* "$TMP/shim/"* "$TMP/shim-tail/"*
export PASS_PROBE

failed=0
case_name=''
fail() {
  echo "FAIL: $case_name: $*"
  failed=$((failed + 1))
}

# setup NAME: a fresh case directory and its extra vars. No run directory exists before PLAY 0.
setup() {
  case_name=$1
  C="$TMP/cases/$1"
  mkdir -p "$C/state" "$C/metric" "$C/report" "$C/out" "$C/scen" "$C/probe"
  attempt=0
  last_rc=0
  extra_path=''
  no_flag=0
  jq -n --arg c "$C" --arg bin "$TMP/bin" '{
    state_dir: "\($c)/state",
    flag_file: "\($c)/state/phase2-pending",
    dbsw_phase2_driver: "\($bin)/driver",
    dbsw_phase2_run_root: "\($c)/runs",
    dbsw_phase2_log_dir: "\($c)/log",
    dbsw_phase2_metric_file: "\($c)/metric/node_maintenance_db_switchover_phase2.prom",
    post_reboot_report: "\($c)/report/post-reboot-check.txt",
    post_reboot_ssh_bin: "\($bin)/fake-ssh",
    post_reboot_shell_bin: "\($bin)/fake-bash",
    dbsw_notify_bin: "\($bin)/notify",
    kubeconfig_path: "/nonexistent",
    db_switchover_phase2: true,
    out_dir: "\($c)/out",
    case_ro_run_dir: "",
    case_no_done: [],
    case_rm_flag_play2: false,
    case_guard_fail_once: false,
    firing_alerts_count: 0
  }' >"$C/vars.json"
}

# setvar KEY JSON: override one extra var of the case.
setvar() {
  jq --arg k "$1" --argjson v "$2" '.[$k] = $v' "$C/vars.json" >"$C/vars.json.new"
  mv "$C/vars.json.new" "$C/vars.json"
}

# scen ATTEMPT WORKER STEP KEY=VALUE...: the stub driver's behaviour for one call.
scen() {
  local a=$1 w=$2 s=$3 kv
  shift 3
  mkdir -p "$C/scen/$a"
  : >"$C/scen/$a/$w.$s"
  for kv in "$@"; do
    printf '%s=%q\n' "${kv%%=*}" "${kv#*=}" >>"$C/scen/$a/$w.$s"
  done
}

run_id() { printf 'nm-%s' "$(perl -e 'print +(stat shift)[9]' "$C/state/phase2-pending")"; }

# run_attempt: one ansible-playbook run, as one systemd attempt of phase2. A retry keeps the flag,
# so each attempt re-creates it with the same mtime. With no_flag=1 the attempt starts without it.
run_attempt() {
  attempt=$((attempt + 1))
  echo "$attempt" >"$C/attempt"
  if ((no_flag)); then
    rm -f "$C/state/phase2-pending"
    RID=no-run-id
    RUN_DIR="$C/runs/<none>"
  else
    touch -t "$FLAG_TIME" "$C/state/phase2-pending"
    RID=$(run_id)
    RUN_DIR="$C/runs/$RID"
  fi
  rm -f "$C/out/facts.json" "$C/out/trace"
  last_rc=0
  (cd "$TMP" && env DBSW_TEST_CASE="$C" INVOCATION_ID="inv-$case_name-$attempt" \
    PATH="${extra_path:+$extra_path:}$TMP/shim:$PATH" \
    ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False ANSIBLE_NOCOLOR=1 \
    ANSIBLE_RETRY_FILES_ENABLED=False ANSIBLE_DEPRECATION_WARNINGS=False \
    ansible-playbook -i "$TMP/inventory.yml" "$PLAYBOOK" -e "@$C/vars.json" \
    >"$C/ansible.$attempt.out" 2>&1) || last_rc=$?
  if [[ -f $C/out/trace ]]; then mv "$C/out/trace" "$C/trace.$attempt"; else : >"$C/trace.$attempt"; fi
}

show_log() { tail -n 25 "$C/ansible.$attempt.out" | sed 's/^/    | /'; }

expect_ok() {
  if [[ $last_rc -ne 0 ]]; then
    fail "ansible-playbook exited $last_rc (attempt $attempt)"
    show_log
  fi
  if [[ ! -f $C/out/facts.json ]]; then fail "PLAY 2 left no facts.json (attempt $attempt)"; fi
}

expect_play_failed() {
  if [[ $last_rc -eq 0 ]]; then fail "ansible-playbook succeeded (attempt $attempt)"; fi
  if [[ -f $C/out/facts.json ]]; then fail "PLAY 2 ran after the play failed"; fi
}

fact() { jq -r "$1" "$C/out/facts.json" 2>/dev/null || echo "<no facts>"; }

# expect_outcomes WORKER=OUTCOME...: the exact set of outcomes, in any order.
expect_outcomes() {
  local want got
  want=$(printf '%s\n' "$@" | sed '/^$/d' | LC_ALL=C sort | paste -sd' ' -)
  got=$(fact '(.outcomes // []) | map("\(.worker)=\(.outcome)") | sort | join(" ")')
  [[ $got == "$want" ]] || fail "outcomes '$got', want '$want'"
}

# expect_metric WORKER=OUTCOME...: the metric file holds exactly these series, all for this run.
expect_metric() {
  local f="$C/metric/node_maintenance_db_switchover_phase2.prom" want got kv
  want=''
  for kv in "$@"; do
    want+=$(printf 'node_maintenance_db_switchover_unfinished{worker="%s",outcome="%s",run="%s"} 1' \
      "${kv%%=*}" "${kv#*=}" "$RID")$'\n'
  done
  want=$(printf '%s' "$want" | LC_ALL=C sort)
  if [[ ! -f $f ]]; then
    fail "no metric file"
    return
  fi
  got=$(grep -v '^#' "$f" | LC_ALL=C sort || true)
  [[ $got == "$want" ]] || fail "metric file '$(tr '\n' '|' <"$f")', want '$(tr '\n' '|' <<<"$want")'"
}

# no_series: the metric file exists and holds only its comment line, with this run's ID.
no_series() {
  local f="$C/metric/node_maintenance_db_switchover_phase2.prom"
  [[ -f $f && $(grep -vc '^#' "$f") -eq 0 ]] || fail "the metric file is missing or holds a series: $(tr '\n' '|' <"$f" 2>/dev/null)"
  [[ $(head -n 1 "$f" 2>/dev/null) == "# db-switchover phase2 outcomes, run=$RID" ]] || fail "the metric file's comment line"
}

expect_skipped() { # ENTRY...: phase2_skipped_hosts, in order
  local want got
  want=$(jq -cn '$ARGS.positional' --args "$@")
  got=$(fact '.skipped | tojson')
  [[ $got == "$want" ]] || fail "phase2_skipped_hosts $got, want $want"
}

trace_has() { grep -qxF "$1" "$C/trace.$attempt" || fail "trace of attempt $attempt lacks '$1'"; }
trace_lacks() { ! grep -qxF "$1" "$C/trace.$attempt" || fail "trace of attempt $attempt has '$1'"; }
calls_lack_worker() { ! grep -q " $1 NM_RUN_ID=" "$C/calls" 2>/dev/null || fail "the driver was called for $1"; }

stop_field() { sed -n "s/^$1=//p" "$RUN_DIR/STOP" 2>/dev/null; }

summary_has() { grep -qxF -- "$1" <<<"$(fact '.summary')" || fail "summary lacks line '$1': $(fact '.summary' | tr '\n' '|')"; }
summary_lacks_re() { ! grep -qE -- "$1" <<<"$(fact '.summary')" || fail "summary matches '$1'"; }
heading() { fact '.summary' | head -n 1; }
report_has() { grep -qxF -- "$1" "$C/report/post-reboot-check.txt" 2>/dev/null || fail "report lacks line '$1'"; }
report_lacks_re() {
  local f="$C/report/post-reboot-check.txt" rc=0
  if [[ ! -f $f || ! -r $f ]]; then
    fail "no readable report"
    return
  fi
  grep -qE -- "$1" "$f" || rc=$?
  case $rc in
  0) fail "report matches '$1'" ;;
  1) ;;
  *) fail "grep exited $rc on the report" ;;
  esac
}

# ---------------------------------------------------------------- cases

t_status_10() {
  setup status_10
  scen 1 $W1 pre rc=10 verdict=skip reason='pg-ready exit 10: replica-unhealthy: not streaming'
  run_attempt
  expect_ok
  trace_has "$W1 start"
  trace_lacks "$W1 after-pre"
  trace_has "$W2 after-final"
  trace_has "$VM processed"
  expect_skipped "$W1 (db: skipped: pg-ready exit 10: replica-unhealthy: not streaming)"
  expect_outcomes "$W1=skipped"
  expect_metric "$W1=skipped"
  [[ $(heading) == "⚠️ Node maintenance INCOMPLETE — skipped: $W1 (db: skipped: pg-ready exit 10: replica-unhealthy: not streaming)" ]] ||
    fail "heading '$(heading)'"
  summary_has "DB unfinished: $W1 skipped pg-ready exit 10: replica-unhealthy: not streaming"
  summary_has "n8n Ready: unknown"
}

# A stop at the first worker: the fact and STOP end the second worker and the VM.
stop_case() { # NAME RC|missing
  setup "$1"
  if [[ $2 == missing ]]; then
    setvar dbsw_phase2_driver "\"$TMP/bin/no-such-driver\""
  elif [[ $2 == 20 ]]; then
    scen 1 $W1 pre rc=20 verdict=stop reason='mysql-move exit 21: marker-unpersisted' stop=$W1
  else
    scen 1 $W1 pre "rc=$2" log=0
  fi
  run_attempt
  expect_ok
  [[ $(fact '.stop.worker') == "$W1" && $(fact '.stop.step') == pre ]] || fail "dbsw_stop $(fact '.stop | tojson')"
  [[ -f $RUN_DIR/STOP ]] || fail "no STOP in $RUN_DIR"
  [[ $(stop_field worker) == "$W1" && $(stop_field step) == pre && $(stop_field run) == "$RID" ]] ||
    fail "STOP: $(tr '\n' '|' <"$RUN_DIR/STOP" 2>/dev/null)"
  calls_lack_worker "$W2"
  trace_lacks "$W2 start"
  trace_lacks "$VM processed"
  expect_skipped "$W1 (db: STOPPED at pre)" "$W2 (not processed: db stop)" "$VM (not processed: db stop)"
  expect_outcomes "$W1=stopped" "$W2=not-processed"
  expect_metric "$W1=stopped" "$W2=not-processed"
  grep -qxF "$STOP_TG" "$C/telegram" 2>/dev/null || fail "telegram: $(cat "$C/telegram" 2>/dev/null)"
}
t_status_20() { stop_case status_20 20; }
t_status_7() { stop_case status_7 7; }
t_driver_missing() { stop_case driver_missing missing; }

t_driver_missing_empty_state() {
  stop_case driver_missing_empty_state missing
  [[ $(cat "$C/out/nm_run_id") == "$RID" ]] || fail "nm_run_id '$(cat "$C/out/nm_run_id")', want $RID"
  [[ $(stop_field reason) == *exited* ]] || fail "the Ansible STOP reason '$(stop_field reason)'"
}

t_stop_write_fails() {
  setup stop_write_fails
  setvar case_ro_run_dir '"play1"'
  # No verdict line and no STOP: only the fact carries the stop to W2, the VM and PLAY 2.
  scen 1 $W1 pre rc=20 log=0
  run_attempt
  expect_ok
  [[ ! -e $RUN_DIR/STOP ]] || fail "STOP exists in a read-only directory"
  [[ ! -e $C/log/$RID.log ]] || fail "a driver log exists: $(tr '\n' '|' <"$C/log/$RID.log")"
  [[ $(fact '.stop.worker') == "$W1" ]] || fail "dbsw_stop $(fact '.stop | tojson')"
  calls_lack_worker "$W2"
  trace_lacks "$W2 start"
  trace_lacks "$VM processed"
  expect_outcomes "$W1=stopped" "$W2=not-processed"
}

t_driver_stop_kept() {
  setup driver_stop_kept
  scen 1 $W1 pre rc=20 verdict=stop reason='x' stop=$W1 stop_reason='the driver wrote this'
  run_attempt
  expect_ok
  [[ $(stop_field reason) == 'the driver wrote this' ]] || fail "STOP reason '$(stop_field reason)'"
}

t_status_30() {
  setup status_30
  scen 1 $W1 final rc=30 verdict=abort reason='R5: the CP /readyz guard failed 18 times'
  run_attempt
  expect_play_failed
  trace_has "$W1 after-post-cordon"
  trace_lacks "$W1 after-final"
  calls_lack_worker "$W2"
  [[ ! -e $RUN_DIR/STOP ]] || fail "an abort wrote STOP"
  [[ -f $C/state/phase2-pending ]] || fail "the flag is gone"
}

t_all_proceed() {
  setup all_proceed
  printf '%s' '{"items":[{"status":{"conditions":[{"type":"Ready","status":"True"}]}}]}' >"$C/n8n.json"
  run_attempt
  expect_ok
  expect_outcomes
  expect_metric
  no_series
  [[ $(heading) == '✅ Node maintenance complete' ]] || fail "heading '$(heading)'"
  summary_has "Post-reboot node checks failed: 0"
  summary_has "n8n Ready: true"
  summary_lacks_re '^DB '
  report_lacks_re '^FAIL db'
  local n
  n=$(grep -c " NM_RUN_ID=$RID\$" "$C/calls" || true)
  [[ $n -eq 6 ]] || fail "$n driver calls saw NM_RUN_ID=$RID, want 6: $(tr '\n' '|' <"$C/calls")"
}

t_crash_post_cordon() {
  setup crash_post_cordon
  scen 1 $W1 post-cordon rc=137 log=0
  run_attempt
  expect_ok
  expect_outcomes "$W1=stopped" "$W2=not-processed"
  [[ $(fact '.outcomes[] | select(.worker == "'$W1'") | .step') == post-cordon ]] ||
    fail "step $(fact '.outcomes | tojson')"
  grep -q "^FAIL db $W1 stopped step=post-cordon reason=" "$C/report/post-reboot-check.txt" ||
    fail "report lacks the post-cordon stop line"
}

t_skip_then_done() {
  setup skip_then_done
  scen 1 $W1 pre rc=10 verdict=skip reason='mysql-move exit 10: node-cordoned'
  run_attempt
  expect_ok
  run_attempt
  expect_ok
  trace_has "$W1 after-final"
  expect_outcomes
  expect_metric
}

t_retry_stop_present() {
  setup retry_stop_present
  scen 1 $W1 pre rc=20 verdict=stop reason='x' stop=$W1
  run_attempt
  expect_ok
  run_attempt
  expect_ok
  if grep -q '^2 ' "$C/calls"; then fail "attempt 2 called the driver"; fi
  [[ ! -s $C/trace.2 ]] || fail "attempt 2 processed a host: $(tr '\n' '|' <"$C/trace.2")"
  expect_skipped "$W1 (not processed: db stop)" "$W2 (not processed: db stop)" "$VM (not processed: db stop)"
  expect_outcomes "$W1=stopped" "$W2=not-processed"
}

t_no_evidence() {
  setup no_evidence
  setvar case_no_done "[\"$W1\"]"
  scen 1 $W1 pre log=0
  scen 1 $W1 post-cordon log=0
  scen 1 $W1 final log=0
  run_attempt
  expect_ok
  expect_outcomes "$W1=no-outcome"
  [[ $(heading) == "⚠️ Node maintenance INCOMPLETE"* ]] || fail "heading '$(heading)'"
}

t_abort_then_stop() {
  setup abort_then_stop
  scen 1 $W1 pre rc=10 verdict=skip reason='x'
  scen 1 $W2 final rc=30 verdict=abort reason='R5'
  run_attempt
  expect_play_failed
  scen 2 $W1 pre rc=20 verdict=stop reason='y' stop=$W1
  run_attempt
  expect_ok
  expect_outcomes "$W1=stopped" "$W2=no-outcome"
}

# The attempt dies at worker-node-2 without a STOP (only the script's marker is left); the retry's
# driver finds the marker, writes STOP with its origin and exits 22.
t_marker_origin() {
  setup marker_origin
  scen 1 $W1 pre rc=10 verdict=skip reason='first skip'
  scen 1 $W2 pre rc=30 log=0
  run_attempt
  expect_play_failed
  [[ ! -e $RUN_DIR/STOP ]] || fail "attempt 1 left STOP"
  scen 2 $W1 pre rc=22 verdict=blocked reason='blocked by the existing stop of this run' stop=$W2
  run_attempt
  expect_ok
  [[ $(stop_field worker) == "$W2" ]] || fail "STOP origin '$(stop_field worker)'"
  [[ $(fact '.stop.worker') == unknown ]] || fail "dbsw_stop $(fact '.stop | tojson')"
  expect_outcomes "$W1=skipped" "$W2=stopped"
  expect_metric "$W1=skipped" "$W2=stopped"
  grep -qxF "🛑 CRITICAL phase2 db-switchover blocked by the existing stop of this run step pre: no further node is rebooted this run." \
    "$C/telegram" 2>/dev/null || fail "telegram: $(cat "$C/telegram" 2>/dev/null)"
  [[ $(fact '.skipped[0]') == "$W1 (db: blocked by the existing stop of this run at pre)" ]] ||
    fail "skipped $(fact '.skipped | tojson')"
}

t_awaiting_then_blocked() {
  setup awaiting_then_blocked
  scen 1 $W1 final rc=10 verdict=awaiting-reboot reason='F4'
  scen 1 $W2 pre rc=30 log=0
  run_attempt
  expect_play_failed
  scen 2 $W1 pre rc=22 verdict=blocked reason='blocked' stop=$W2
  run_attempt
  expect_ok
  expect_outcomes "$W1=awaiting-reboot" "$W2=stopped"
}

t_unknown_origin() {
  setup unknown_origin
  scen 1 $W1 pre rc=22 verdict=blocked reason='blocked: cannot list the marker directory' stop=unknown
  run_attempt
  expect_ok
  [[ $(stop_field worker) == unknown ]] || fail "STOP origin '$(stop_field worker)'"
  expect_outcomes "$W1=not-processed" "$W2=not-processed" "unknown=stopped"
  expect_metric "$W1=not-processed" "$W2=not-processed" "unknown=stopped"
}

t_log_absent() {
  setup log_absent
  scen 1 $W1 pre rc=20 log=0 stop=$W1
  run_attempt
  expect_ok
  [[ ! -e $C/log ]] || fail "a driver log exists"
  expect_outcomes "$W1=stopped" "$W2=not-processed"
  if grep -q outcome-computation-failed <<<"$(fact '.outcomes[].reason')"; then fail "the outcome block went to rescue"; fi
}

# A template error inside the outcome block: dbsw_phase2_log_dir names an undefined variable.
t_rescue_all() {
  setup rescue_all
  setvar dbsw_phase2_log_dir '"{{ dbsw_test_undefined_variable }}"'
  run_attempt
  expect_ok
  expect_outcomes "$W1=no-outcome" "$W2=no-outcome"
  [[ $(grep -c '^FAIL db ' "$RUN_DIR/db-lines" 2>/dev/null) -eq 2 ]] || fail "db-lines: $(tr '\n' '|' <"$RUN_DIR/db-lines" 2>/dev/null)"
  [[ ! -e $C/state/phase2-pending ]] || fail "the flag was not removed"
}

t_rescue_stop_fact() {
  setup rescue_stop_fact
  setvar dbsw_phase2_log_dir '"{{ dbsw_test_undefined_variable }}"'
  scen 1 $W1 pre rc=20 verdict=stop reason='x'
  run_attempt
  expect_ok
  expect_outcomes "$W1=stopped" "$W2=no-outcome"
}

t_rescue_stop_file_only() {
  setup rescue_stop_file_only
  scen 1 $W1 pre rc=20 verdict=stop reason='x' stop=$W1
  run_attempt
  expect_ok
  setvar dbsw_phase2_log_dir '"{{ dbsw_test_undefined_variable }}"'
  run_attempt
  expect_ok
  expect_outcomes "$W1=no-outcome" "$W2=no-outcome" "unknown=stopped"
}

t_tail_fails() {
  setup tail_fails
  echo "old report" >"$C/report/post-reboot-check.txt"
  scen 1 $W1 pre rc=10 verdict=skip reason='x'
  extra_path="$TMP/shim-tail"
  run_attempt
  expect_ok
  [[ ! -e $C/report/post-reboot-check.txt ]] || fail "a report exists: $(head -n 1 "$C/report/post-reboot-check.txt")"
  [[ $(fact '.post_reboot') == unknown ]] || fail "post_reboot_check.stdout '$(fact '.post_reboot')'"
}

t_dblines_write_fails() {
  setup dblines_write_fails
  setvar case_ro_run_dir '"play2"'
  scen 1 $W1 pre rc=10 verdict=skip reason='x'
  run_attempt
  expect_ok
  report_has "FAIL db - unknown step=- reason=database-outcome-unwritten"
  report_lacks_re "^FAIL db $W1 "
}

t_dblines_stale_header() {
  setup dblines_stale_header
  touch -t "$FLAG_TIME" "$C/state/phase2-pending"
  mkdir -p "$C/runs/$(run_id)"
  printf '# db run=inv-older\nFAIL db %s skipped step=pre reason=stale\n' "$W1" >"$C/runs/$(run_id)/db-lines"
  setvar case_ro_run_dir '"play2"'
  scen 1 $W1 pre rc=10 verdict=skip reason='x'
  run_attempt
  expect_ok
  report_has "FAIL db - unknown step=- reason=database-outcome-unwritten"
  report_lacks_re 'reason=stale'
}

t_reason_special() {
  setup reason_special
  # shellcheck disable=SC2016 # literal $ and backtick on purpose
  local r='a "quoted" $HOME `id` end'
  scen 1 $W1 pre rc=10 verdict=skip "reason=$r"
  run_attempt
  expect_ok
  report_has "FAIL db $W1 skipped step=pre reason=$r"
}

t_switch_off() {
  setup switch_off
  setvar db_switchover_phase2 false
  printf 'node_maintenance_db_switchover_unfinished{worker="%s",outcome="skipped",run="nm-1"} 1\n' "$W1" \
    >"$C/metric/node_maintenance_db_switchover_phase2.prom"
  echo "# post-reboot check 2026-01-01T00:00:00Z run=inv-older" >"$C/report/post-reboot-check.txt"
  run_attempt
  expect_ok
  no_series
  [[ $(head -n 1 "$C/report/post-reboot-check.txt" 2>/dev/null) =~ ^#\ post-reboot\ check\ [0-9T:-]+Z\ run=inv-switch_off-1$ ]] ||
    fail "report header '$(head -n 1 "$C/report/post-reboot-check.txt" 2>/dev/null)'"
  report_lacks_re '^FAIL db'
  [[ ! -e $C/calls ]] || fail "the driver was called"
  [[ ! -e $C/runs ]] || fail "a run directory was created"
  [[ $(cat "$C/out/nm_run_id") == "$RID" ]] || fail "nm_run_id not set with the switch off"
  # The summary equals today's: five lines, no DB or n8n line.
  local s
  s=$(fact '.summary')
  [[ $(printf '%s\n' "$s" | sed -n 1p) == '✅ Node maintenance complete' ]] || fail "heading '$(heading)'"
  [[ $(printf '%s\n' "$s" | sed -n 2p) == "Nodes: $CP, $W1, $W2, $VM" ]] || fail "line 2 '$(printf '%s\n' "$s" | sed -n 2p)'"
  [[ $(printf '%s\n' "$s" | sed -n 3p) == 'Alerts still firing: 0' ]] || fail "line 3"
  [[ $(printf '%s\n' "$s" | sed -n 4p) == 'Post-reboot node checks failed: 0' ]] || fail "line 4"
  grep -qE '^Log: /var/log/node-maintenance/phase2-[0-9]{2}-[0-9]{2}-[0-9]{4}\.log$' <<<"$(printf '%s\n' "$s" | sed -n 5p)" || fail "line 5"
  [[ $(printf '%s\n' "$s" | grep -c .) -eq 5 ]] || fail "summary has $(printf '%s\n' "$s" | grep -c .) lines"
}

two_db_lines() { # NAME PROBE_FAIL(0|1)
  setup "$1"
  scen 1 $W1 pre rc=10 verdict=skip reason='x'
  scen 1 $W2 final rc=10 verdict=awaiting-reboot reason='F4: primary-on-worker'
  if [[ $2 == 1 ]]; then
    echo 'boot=2026-12-12T04:10:00 log_martians_all=0 log_martians_default=1 default_route=static' >"$C/probe/cp"
  fi
  run_attempt
  expect_ok
  [[ $(grep -c '^FAIL db ' "$C/report/post-reboot-check.txt") -eq 2 ]] || fail "report: $(tr '\n' '|' <"$C/report/post-reboot-check.txt")"
  summary_has "Post-reboot node checks failed: $2"
  expect_skipped "$W1 (db: skipped: x)" "$W2 (db: awaiting-reboot: F4: primary-on-worker)"
}
t_probe_fail_and_db_lines() { two_db_lines probe_fail_and_db_lines 1; }
t_only_db_lines() { two_db_lines only_db_lines 0; }

t_moves_from_blocked() {
  setup moves_from_blocked
  local m1="mysql:$W1>$W2" m2="mysql:$W1>$W2 mysql:$W1>$W2"
  scen 1 $W1 pre "moves=$m1"
  scen 1 $W1 post-cordon "moves=$m1"
  scen 1 $W1 final rc=22 verdict=blocked "moves=$m2" reason='R6: dispatch-marker' stop=unknown
  run_attempt
  expect_ok
  expect_outcomes "$W1=no-outcome" "$W2=not-processed" "unknown=stopped"
  summary_has "DB moves: $W1 $m2"
}

t_flag_gone() {
  setup flag_gone
  setvar case_rm_flag_play2 true
  run_attempt
  expect_ok
  expect_outcomes
  expect_metric
}

# The first worker's guard cannot read STOP; later reads succeed and find none. The guard's fact
# still ends the second worker and the VM.
t_guard_read_fails() {
  setup guard_read_fails
  setvar case_guard_fail_once true
  run_attempt
  expect_ok
  [[ ! -e $C/calls ]] || fail "the driver was called: $(tr '\n' '|' <"$C/calls")"
  [[ ! -s $C/trace.1 ]] || fail "a host was processed: $(tr '\n' '|' <"$C/trace.1")"
  [[ ! -e $RUN_DIR/STOP ]] || fail "STOP exists"
  [[ $(fact '.stop.worker') == unknown && $(fact '.stop.step') == guard ]] || fail "dbsw_stop $(fact '.stop | tojson')"
  [[ $(fact '.stop.reason') == 'the stop guard could not read the STOP file of this run' ]] ||
    fail "dbsw_stop reason '$(fact '.stop.reason')'"
  expect_skipped "$W1 (not processed: db stop)" "$W2 (not processed: db stop)" "$VM (not processed: db stop)"
  expect_outcomes "$W1=not-processed" "$W2=not-processed" "unknown=stopped"
  expect_metric "$W1=not-processed" "$W2=not-processed" "unknown=stopped"
  report_has "FAIL db unknown stopped step=guard reason=the stop guard could not read the STOP file of this run"
}

# No flag when PLAY 0 runs, so the run ID is empty and the driver refuses with exit 2. The metric
# label falls back to no-run-id, because clear-unfinished rejects an empty run ID.
t_no_flag() {
  setup no_flag
  no_flag=1
  run_attempt
  expect_ok
  [[ $(cat "$C/out/nm_run_id") == '' ]] || fail "nm_run_id '$(cat "$C/out/nm_run_id")'"
  [[ $(cat "$C/calls" 2>/dev/null) == "1 pre $W1 NM_RUN_ID=" ]] || fail "driver calls: $(tr '\n' '|' <"$C/calls" 2>/dev/null)"
  [[ $(fact '.stop.worker') == "$W1" && $(fact '.stop.step') == pre ]] || fail "dbsw_stop $(fact '.stop | tojson')"
  [[ ! -e $C/runs ]] || fail "a run directory exists"
  trace_lacks "$W2 start"
  trace_lacks "$VM processed"
  expect_outcomes "$W1=stopped" "$W2=not-processed"
  expect_metric "$W1=stopped" "$W2=not-processed"
  [[ $(head -n 1 "$C/metric/node_maintenance_db_switchover_phase2.prom" 2>/dev/null) == '# db-switchover phase2 outcomes, run=no-run-id' ]] ||
    fail "the metric comment line lacks run=no-run-id"
  report_has "FAIL db - unknown step=- reason=database-outcome-unwritten"
  grep -qxF "$STOP_TG" "$C/telegram" 2>/dev/null || fail "telegram: $(cat "$C/telegram" 2>/dev/null)"
}

# STOP names immich-vm, which is no database worker: the outcome goes to unknown.
t_stop_names_vm() {
  setup stop_names_vm
  scen 1 $W1 pre rc=22 verdict=blocked reason='blocked by the existing stop of this run' stop=$VM
  run_attempt
  expect_ok
  [[ $(stop_field worker) == "$VM" ]] || fail "STOP origin '$(stop_field worker)'"
  expect_outcomes "$W1=not-processed" "$W2=not-processed" "unknown=stopped"
  expect_metric "$W1=not-processed" "$W2=not-processed" "unknown=stopped"
  report_lacks_re "^FAIL db $VM "
}

# The real driver: W1's pg-ready skips (exit 10), W2's stops (exit 20, the driver writes STOP).
# PLAY 2 must parse the driver's own verdict lines and STOP.
t_real_driver() {
  setup real_driver
  setvar dbsw_phase2_driver "\"$TMP/bin/real-driver\""
  mkdir -p "$C/log" "$C/dbsw-state/db-switchover-stop" "$C/dscen" "$C/k"
  : >"$C/k/kubectl.log"
  : >"$C/k/cordon.log"
  : >"$C/dscen/calls.log"
  : >"$C/stub.log"
  local line='result=%s run=@RUN@ db=postgres worker=@W@ from=main-postgres-11 to= step=check reason_code=%s reason="stub %s"'
  # shellcheck disable=SC2059 # the format is the line above
  printf '%s\n' rc=10 "line=$(printf "$line" skip replica-unhealthy replica-unhealthy)" >"$C/dscen/1"
  # shellcheck disable=SC2059
  printf '%s\n' rc=20 "line=$(printf "$line" stop unplanned-exit unplanned-exit)" >"$C/dscen/2"
  run_attempt
  expect_ok
  [[ $(sed 's/ | NM_RUN_ID=.*$//' "$C/dscen/calls.log") == "pg-ready $W1"$'\n'"pg-ready $W2" ]] ||
    fail "stub calls: $(tr '\n' '|' <"$C/dscen/calls.log")"
  local re='^[^ ]+ run=([^ ]+) worker=([^ ]+) step=([^ ]+) verdict=([a-z-]+) moves="([^"]*)" reason="(.*)"$'
  local v1 v2 r1='' r2=''
  v1=$(grep " worker=$W1 step=pre verdict=" "$C/log/$RID.log" 2>/dev/null | tail -n 1)
  v2=$(grep " worker=$W2 step=pre verdict=" "$C/log/$RID.log" 2>/dev/null | tail -n 1)
  if [[ $v1 =~ $re && ${BASH_REMATCH[4]} == skip ]]; then r1=${BASH_REMATCH[6]}; else fail "W1 verdict line '$v1'"; fi
  if [[ $v2 =~ $re && ${BASH_REMATCH[4]} == stop ]]; then r2=${BASH_REMATCH[6]}; else fail "W2 verdict line '$v2'"; fi
  [[ -n $r1 && -n $r2 ]] || fail "a verdict reason is empty"
  [[ $(stop_field worker) == "$W2" && $(stop_field step) == pre && $(stop_field run) == "$RID" ]] ||
    fail "STOP: $(tr '\n' '|' <"$RUN_DIR/STOP" 2>/dev/null)"
  local sr
  sr=$(stop_field reason)
  [[ -n $sr ]] || fail "STOP has no reason"
  expect_skipped "$W1 (db: skipped: $r1)" "$W2 (db: STOPPED at pre)" "$VM (not processed: db stop)"
  [[ $(fact '.stop | "\(.worker) \(.step) \(.reason)"') == "$W2 pre $r2" ]] || fail "dbsw_stop $(fact '.stop | tojson')"
  expect_outcomes "$W1=skipped" "$W2=stopped"
  expect_metric "$W1=skipped" "$W2=stopped"
  [[ $(fact '.outcomes[] | select(.worker == "'$W1'") | "\(.step) \(.reason)"') == "pre $r1" ]] ||
    fail "W1 outcome $(fact '.outcomes | tojson')"
  [[ $(fact '.outcomes[] | select(.worker == "'$W2'") | "\(.step) \(.reason)"') == "pre $sr" ]] ||
    fail "W2 outcome $(fact '.outcomes | tojson')"
  report_has "FAIL db $W1 skipped step=pre reason=$r1"
  report_has "FAIL db $W2 stopped step=pre reason=$sr"
  trace_lacks "$W2 after-pre"
  trace_lacks "$VM processed"
  grep -qxF "🛑 CRITICAL phase2 db-switchover stop at $W2 step pre: no further node is rebooted this run." "$C/telegram" 2>/dev/null ||
    fail "telegram: $(cat "$C/telegram" 2>/dev/null)"
}

all_cases=(
  t_status_10 t_status_20 t_status_7 t_driver_missing t_driver_missing_empty_state t_stop_write_fails
  t_driver_stop_kept t_status_30 t_all_proceed t_crash_post_cordon t_skip_then_done t_retry_stop_present
  t_no_evidence t_abort_then_stop t_marker_origin t_awaiting_then_blocked t_unknown_origin t_log_absent
  t_rescue_all t_rescue_stop_fact t_rescue_stop_file_only t_tail_fails t_dblines_write_fails
  t_dblines_stale_header t_reason_special t_switch_off t_probe_fail_and_db_lines t_only_db_lines
  t_moves_from_blocked t_flag_gone t_guard_read_fails t_no_flag t_stop_names_vm t_real_driver
)
if (($# > 0)); then all_cases=("${@/#/t_}"); fi

# Each case runs in its own subshell and case directory; its output goes to a file so parallel
# cases do not interleave.
run_one() { # CASE
  failed=0
  "$1"
  if ((failed == 0)); then echo "PASS: $case_name"; fi
  ((failed == 0))
}
mkdir -p "$TMP/results"
running=0
for t in "${all_cases[@]}"; do
  if ((running >= JOBS)); then
    wait -n || true
    running=$((running - 1))
  fi
  (run_one "$t" >"$TMP/results/$t" 2>&1) &
  running=$((running + 1))
done
wait || true

total=0
for t in "${all_cases[@]}"; do
  cat "$TMP/results/$t"
  total=$((total + 1))
  if ! grep -q '^PASS: ' "$TMP/results/$t"; then failed=$((failed + 1)); fi
done
echo "$total cases, $((total - failed)) passed, $failed failed"
[[ $failed -eq 0 ]]
