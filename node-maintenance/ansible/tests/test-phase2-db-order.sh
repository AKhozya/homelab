#!/usr/bin/env bash
# Static check of the db-switchover wiring in phase2.yml and its task files: where each task sits,
# which tasks carry the switch, and where the driver runs. Reads YAML only; runs no playbook.
# Needs yq (mikefarah v4) and jq.
# Run: bash node-maintenance/ansible/tests/test-phase2-db-order.sh
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
A="$HERE/.."
PB="$A/phase2.yml"
GATE='db_switchover_phase2 | bool'
INC=tasks/db-switchover-phase2.yml
RUNF=tasks/db-switchover-phase2-run.yml
GUARD=tasks/db-switchover-phase2-guard.yml
OUTF=tasks/db-switchover-phase2-outcomes.yml
REPF=tasks/post-reboot-check.yml
SUMF=tasks/phase2-summary.yml

for tool in yq jq; do
  command -v "$tool" >/dev/null || {
    echo "setup: $tool required" >&2
    exit 2
  }
done

failed=0
checks=0
check() { # DESCRIPTION COMMAND...
  local what=$1
  shift
  checks=$((checks + 1))
  if ! "$@"; then
    echo "FAIL: $what"
    failed=$((failed + 1))
  fi
}

# Each lookup prints a field (.key, the node itself as JSON), so a select that matches nothing prints
# nothing: yq prints a constant even after select drops the document.
play_index() { # PLAY NAME
  N="$1" yq '. | to_entries | .[] | select(.value.name == strenv(N)) | .key' "$PB"
}
task_index() { # FILE TASKS-PATH NAME
  N="$3" yq "$2 | to_entries | .[] | select(.value.name == strenv(N)) | .key" "$1"
}
include_index() { # PLAY FILE [STEP]: the index of an include_tasks/import_tasks of FILE in PLAY
  F="$2" S="${3:-}" yq ".[$1].tasks | to_entries | .[]
    | select((.value[\"ansible.builtin.include_tasks\"] // .value[\"ansible.builtin.import_tasks\"]) == strenv(F))
    | select(strenv(S) == \"\" or .value.vars.dbsw_step == strenv(S)) | .key" "$PB"
}
node() { yq -o=json "$2" "$1"; } # FILE EXPR: one node as JSON
has_gate() { node "$1" "$2.when" | jq -e --arg g "$GATE" '. == $g or (type == "array" and any(.[]; . == $g))' >/dev/null; }
no_when() { [[ $(node "$1" "$2.when") == null ]]; }
is_int() { [[ $1 =~ ^[0-9]+$ ]]; }
lt() { is_int "$1" && is_int "$2" && (($1 < $2)); }
eq() { is_int "$1" && is_int "$2" && (($1 == $2)); }
follows() { is_int "$1" && is_int "$2" && (($2 == $1 + 1)); } # A B: B comes right after A

P0=$(play_index 'Node maintenance — Phase 2 (CP stabilize)')
P1=$(play_index 'Node maintenance — Phase 2 (worker rolling update)')
P1B=$(play_index 'Node maintenance — Phase 2 (GPU VM update and cold-cycle, no in-guest reboot)')
P2=$(play_index 'Node maintenance — Phase 2 (post-tasks)')
check "the four plays are found ($P0/$P1/$P1B/$P2)" test "$P0 $P1 $P1B $P2" = "0 1 2 3"

# PLAY 0: the run ID first, whatever the switch; the run directory only with it.
check "PLAY 0's first task imports $RUNF" eq "$(include_index "$P0" "$RUNF")" 0
check "PLAY 0's first task has no when" no_when "$PB" ".[$P0].tasks[0]"
i=$(task_index "$A/$RUNF" '.' 'Read the phase2-pending flag for the run ID')
j=$(task_index "$A/$RUNF" '.' 'Set the run ID from the flag'"'"'s mtime')
k=$(task_index "$A/$RUNF" '.' 'Create this run'"'"'s db-switchover directory')
check "$RUNF: stat, set_fact, then the run directory ($i $j $k)" test "$i $j $k" = "0 1 2"
check "$RUNF: the flag stat has no when" no_when "$A/$RUNF" ".[0]"
check "$RUNF: the run ID task has no when" no_when "$A/$RUNF" ".[1]"
check "$RUNF: the run directory task carries the switch" has_gate "$A/$RUNF" ".[2]"

# PLAY 1.
done_skip=$(task_index "$PB" ".[$P1].tasks" 'Skip a worker this phase2 run already finished')
ssh=$(task_index "$PB" ".[$P1].tasks" 'Verify SSH reachable before start')
cordon=$(task_index "$PB" ".[$P1].tasks" 'Cordon node')
readyz=$(task_index "$PB" ".[$P1].tasks" 'CP-health guard — apiserver /readyz before rebooting this worker')
hold=$(task_index "$PB" ".[$P1].tasks" 'Hold node-isolation-heal during the orchestrated reboot (worker-local interlock)')
guard=$(include_index "$P1" "$GUARD")
pre=$(include_index "$P1" "$INC" pre)
post=$(include_index "$P1" "$INC" post-cordon)
final=$(include_index "$P1" "$INC" final)
check "PLAY 1: the stop guard comes right after the done-marker skip ($done_skip $guard)" follows "$done_skip" "$guard"
check "PLAY 1: the stop guard comes before Verify SSH ($guard $ssh)" lt "$guard" "$ssh"
check "PLAY 1: pre comes after Verify SSH ($ssh $pre)" lt "$ssh" "$pre"
check "PLAY 1: pre comes before Cordon node ($pre $cordon)" lt "$pre" "$cordon"
check "PLAY 1: post-cordon comes right after Cordon node ($cordon $post)" follows "$cordon" "$post"
check "PLAY 1: final comes after the /readyz guard ($readyz $final)" lt "$readyz" "$final"
check "PLAY 1: final comes right before Hold node-isolation-heal ($final $hold)" follows "$final" "$hold"
for t in guard pre post final; do
  check "PLAY 1: the $t include carries the switch" has_gate "$PB" ".[$P1].tasks[${!t:-999}]"
done

# PLAY 1b: the guard first, so a stop also skips the VM's cold-cycle.
check "PLAY 1b's first task is the stop guard" eq "$(include_index "$P1B" "$GUARD")" 0
check "PLAY 1b's stop guard carries the switch" has_gate "$PB" ".[$P1B].tasks[0]"

# PLAY 2.
out=$(include_index "$P2" "$OUTF")
rep=$(include_index "$P2" "$REPF")
sum=$(include_index "$P2" "$SUMF")
emit=$(task_index "$PB" ".[$P2].tasks" 'Emit node_exporter textfile metric')
pkgs=$(task_index "$PB" ".[$P2].tasks" 'Read updated packages summary')
tg=$(task_index "$PB" ".[$P2].tasks" 'Telegram — success summary')
check "PLAY 2: the outcome tasks come right after Emit node_exporter textfile metric ($emit $out)" follows "$emit" "$out"
check "PLAY 2: the outcome tasks come before the post-reboot check ($out $rep)" lt "$out" "$rep"
check "PLAY 2: the summary comes right after the package summary ($pkgs $sum)" follows "$pkgs" "$sum"
check "PLAY 2: the Telegram send comes right after the summary ($sum $tg)" follows "$sum" "$tg"
check "PLAY 2: the outcome import has no when (its metric task always runs)" no_when "$PB" ".[$P2].tasks[${out:-999}]"
check "PLAY 2: the report import has no when" no_when "$PB" ".[$P2].tasks[${rep:-999}]"
check "PLAY 2: the summary import has no when" no_when "$PB" ".[$P2].tasks[${sum:-999}]"

blk=$(task_index "$A/$OUTF" '.' 'Compute the database outcome of each database worker')
dbl=$(task_index "$A/$OUTF" '.' 'Write the database lines for the post-reboot report')
met=$(task_index "$A/$OUTF" '.' 'Write the database outcome metric')
check "$OUTF: outcome block, then db-lines, then the metric ($blk $dbl $met)" test "$blk $dbl $met" = "0 1 2"
check "$OUTF: the outcome block carries the switch" has_gate "$A/$OUTF" ".[0]"
check "$OUTF: the db-lines task carries the switch" has_gate "$A/$OUTF" ".[1]"
check "$OUTF: the metric task has no when" no_when "$A/$OUTF" ".[2]"
check "$OUTF: the outcome block has a rescue" test "$(yq '.[0].rescue | length' "$A/$OUTF")" -gt 0

r=$(task_index "$A/$REPF" '.' 'Post-reboot node check (log_martians and static default route)')
check "$REPF holds the post-reboot node check" eq "$r" 0
check "$REPF: the post-reboot node check has no when" no_when "$A/$REPF" ".[0]"

n8n=$(task_index "$A/$SUMF" '.' 'Read n8n readiness for the summary')
bt=$(task_index "$A/$SUMF" '.' 'Build Telegram summary message')
check "$SUMF: the n8n read, then the summary ($n8n $bt)" test "$n8n $bt" = "0 1"
check "$SUMF: the n8n read carries the switch" has_gate "$A/$SUMF" ".[0]"
check "$SUMF: the summary has no when" no_when "$A/$SUMF" ".[1]"

# The include: the driver runs on the CP.
check "$INC: the driver task is first and delegates to localhost" \
  test "$(yq '.[0].delegate_to' "$A/$INC")" = localhost
check "$INC: the driver task runs the driver" test "$(yq '.[0]["ansible.builtin.command"].argv[0]' "$A/$INC")" = '{{ dbsw_phase2_driver }}'

# The switch and the paths in group_vars, and the driver's own defaults.
GV="$A/group_vars/all.yml"
DRV="$A/roles/db_switchover/files/db-switchover-phase2.sh"
# The switch-on PR changes only the value, so this checks the type, not the value.
check "group_vars: db_switchover_phase2 is a boolean" test "$(yq '.db_switchover_phase2 | tag' "$GV")" = '!!bool'
check "group_vars: the driver path" test "$(yq '.dbsw_phase2_driver' "$GV")" = /etc/node-maintenance/bin/db-switchover-phase2.sh
check "group_vars: the run root is the driver's" grep -qF \
  "RUN_ROOT=\${DBSW_PHASE2_RUN_ROOT:-$(yq '.dbsw_phase2_run_root' "$GV" | sed 's|{{ state_dir }}|/var/lib/node-maintenance|')}" "$DRV"
check "group_vars: the log directory is the driver's" grep -qF \
  "LOG_DIR=\${DBSW_PHASE2_LOG_DIR:-$(yq '.dbsw_phase2_log_dir' "$GV" | sed 's|{{ log_dir }}|/var/log/node-maintenance|')}" "$DRV"
check "group_vars: the metric file is the driver's" grep -qF \
  "METRIC_FILE=\${DBSW_PHASE2_METRIC_FILE:-$(yq '.dbsw_phase2_metric_file' "$GV")}" "$DRV"
check "group_vars: state_dir and log_dir are the paths the checks above assume" \
  test "$(yq '.state_dir + " " + .log_dir' "$GV")" = "/var/lib/node-maintenance /var/log/node-maintenance"
check "group_vars: the report path is the one the unit's prompt names" test \
  "$(yq '.post_reboot_report' "$GV" | sed 's|{{ log_dir }}|/var/log/node-maintenance|')" = /var/log/node-maintenance/post-reboot-check.txt

echo "$checks checks, $failed failed"
[[ $failed -eq 0 ]]
