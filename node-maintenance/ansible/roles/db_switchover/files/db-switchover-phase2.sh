#!/usr/bin/env bash
# db-switchover-phase2.sh: the database steps of the phase2 reboot run for one worker. It calls
# db-switchover.sh, classifies each result, owns the two time windows, the cordon the run set and
# the final-check retry, and logs one verdict line per step. Root only; runs on the CP.
#
# Usage:
#   NM_RUN_ID=<run id> db-switchover-phase2.sh pre|post-cordon|final <worker>
#   db-switchover-phase2.sh status [<run id>]
#   db-switchover-phase2.sh clear-unfinished <worker> <run id>
#
# Exit codes:
#   0   proceed
#   2   usage, not root (clear-unfinished: also a lock error, or the driver cannot rewrite the metric file)
#   3   clear-unfinished: no matching line
#   4   clear-unfinished: the maintenance lock is busy
#   10  skip (pre, post-cordon) or awaiting reboot (final)
#   20  stop at this worker
#   22  blocked by a stop that already exists for this run
#   30  abort (final: the CP /readyz guard failed during the retry)
#
# pre, post-cordon and final log to stderr and to $LOG_DIR/<run id>.log. Each ends with one line:
#   <UTC ts> run=<id> worker=<w> step=<step> verdict=<v> moves="<db>:<from>><to> ..." reason="<text>"
# The plan: docs/plans/2026-12-12-db-switchover-plan-b-implementation.md, "Driver contract".

if [ "${BASH_VERSINFO[0]:-0}" -lt 5 ] || { [ "${BASH_VERSINFO[0]}" -eq 5 ] && [ "${BASH_VERSINFO[1]:-0}" -lt 2 ]; }; then
  echo "db-switchover-phase2.sh: usage: needs bash 5.2 or later, not ${BASH_VERSION:-unknown}" >&2
  exit 2
fi
set -euo pipefail
umask 027
export TZ=UTC

readonly RUN_ID_RE='^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'
readonly NODE_RE='^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$'
readonly PG_POD_RE='^main-postgres-[0-9]+$'
readonly MOVE_RE='^(mysql|postgres):[a-z0-9.-]+>[a-z0-9.-]+$'
readonly LINE_RE='^result=(moved|no-op|skip|stop) run=([^ ]*) db=(mysql|postgres) worker=([^ ]*) from=([^ ]*) to=([^ ]*) step=([^ ]+) reason_code=([^ ]+) reason="([^"]*)"$'
readonly VERDICT_RE='^[^ ]+ run=[^ ]+ worker=([^ ]+) step=[^ ]+ verdict='
readonly METRIC_NAME=node_maintenance_db_switchover_unfinished
# The script's PRUNE_MINUTES.
readonly PRUNE_MINUTES=$((56 * 24 * 60))
# Window 1 = pg-ready rejoin 300 + catch-up 300 + DBSW_MOVE_HEADROOM 300 (operator 2026-12-12).
readonly WINDOW1=900
readonly WINDOW2=600
# The CP /readyz guard of phase2.yml (retries 18, delay 10).
readonly READYZ_TRIES=18

# Each path has an override for the harness only.
SCRIPT=${DBSW_PHASE2_SCRIPT:-/etc/node-maintenance/bin/db-switchover.sh}
RUN_ROOT=${DBSW_PHASE2_RUN_ROOT:-/var/lib/node-maintenance/db-switchover-phase2}
LOG_DIR=${DBSW_PHASE2_LOG_DIR:-/var/log/node-maintenance/db-switchover/phase2}
# The script lists $DBSW_STATE_DIR/db-switchover-stop, so the driver reads the same directory.
MARKER_DIR=${DBSW_STATE_DIR:-/var/lib/node-maintenance}/db-switchover-stop
METRIC_FILE=${DBSW_PHASE2_METRIC_FILE:-/var/lib/node_exporter/textfile/node_maintenance_db_switchover_phase2.prom}
LOCK_FILE=${DBSW_PHASE2_LOCK_FILE:-/run/node-maintenance.lock}
# Seconds between /readyz attempts; the harness shortens it, nothing may lengthen it.
READYZ_SLEEP=${DBSW_PHASE2_READYZ_SLEEP:-10}

STEP=''
WORKER=''
RUN_ID=''
RUN_DIR=''
STATE_FILE=''
WORK=''
LOG_FD=''
# 0: this run cordoned the worker (owned); 1: it was cordoned before; '': unknown, not owned.
WAS_CORDONED=''
PG_BEFORE=''
DEADLINE1=''
MOVES=()
WINDOW_END=0
CALL_N=0
CALL_RC=0
CALL_OUT=''
NODE_UNSCHED=''
UNCORDON_NOTE=''

# ---------------------------------------------------------------- logging

epoch() { printf '%(%s)T' -1; }
ts() { printf '%(%Y-%m-%dT%H:%M:%SZ)T' -1; }

clean_text() { # TEXT: one line, no double quotes, so it fits inside reason="..."
  local s=${1//\"/\'}
  s=${s//$'\n'/ }
  printf '%s' "${s//$'\r'/ }"
}

# A failed stderr or log write must not end the step through set -e.
emit() {
  printf '%s\n' "$1" 1>&2 2>/dev/null || true
  if [[ -n $LOG_FD ]]; then { printf '%s\n' "$1" >&"$LOG_FD"; } 2>/dev/null || true; fi
}

note() { emit "$(ts) run=$RUN_ID worker=$WORKER step=$STEP note=\"$(clean_text "$1")\""; }

say() { printf 'db-switchover-phase2.sh: %s\n' "$1" >&2 2>/dev/null || true; }

open_log() {
  if ! { exec {LOG_FD}>>"$LOG_DIR/$RUN_ID.log"; } 2>/dev/null; then
    LOG_FD=''
    note "cannot open $LOG_DIR/$RUN_ID.log; logging to stderr only"
  fi
}

verdict() {
  emit "$(ts) run=$RUN_ID worker=$WORKER step=$STEP verdict=$1 moves=\"${MOVES[*]}\" reason=\"$(clean_text "$3$UNCORDON_NOTE")\""
  exit "$2"
}

usage() {
  say "usage: $1"
  printf '%s\n' "usage: NM_RUN_ID=<run id> db-switchover-phase2.sh pre|post-cordon|final <worker>" \
    "       db-switchover-phase2.sh status [<run id>]" \
    "       db-switchover-phase2.sh clear-unfinished <worker> <run id>" >&2
  exit 2
}

check_root() {
  local uid
  if ! uid="$(id -u 2>/dev/null)" || [[ $uid != 0 ]]; then
    say "needs root (the kubeconfig and the state files are root-only)"
    exit 2
  fi
}

# ---------------------------------------------------------------- the Node

read_node() {
  local json v
  NODE_UNSCHED=''
  if ! json=$(kubectl get node "$WORKER" -o json --request-timeout=20s 2>/dev/null </dev/null); then return 1; fi
  if ! v=$(jq -er --arg w "$WORKER" 'if .kind == "Node" and .metadata.name == $w
      and ((.spec.unschedulable // false) | type) == "boolean"
    then (.spec.unschedulable // false) | tostring else error("not this Node") end' <<<"$json" 2>/dev/null); then
    return 1
  fi
  if [[ $v != true && $v != false ]]; then return 1; fi
  NODE_UNSCHED=$v
}

log_node() { # CONTEXT
  if read_node; then
    note "$1: the Node reads unschedulable=$NODE_UNSCHED"
  else
    note "$1: cannot read the Node"
  fi
}

set_cordon() {
  local want=true
  if [[ $1 == uncordon ]]; then want=false; fi
  if ! kubectl "$1" "$WORKER" --request-timeout=20s >/dev/null 2>&1 </dev/null; then
    note "kubectl $1 failed"
  fi
  log_node "after kubectl $1"
  [[ $NODE_UNSCHED == "$want" ]]
}

# The pre step never cordons, so it never uncordons.
uncordon_if_owned() {
  if [[ $STEP == pre || $WAS_CORDONED != 0 ]]; then return 0; fi
  if ! set_cordon uncordon; then UNCORDON_NOTE='; uncordon failed: the worker stays cordoned or cannot be read'; fi
}

# ---------------------------------------------------------------- the state file

# rename(2), not mv: mv moves the file into a directory at the path and succeeds.
write_state() {
  local tmp
  if ! tmp=$(mktemp "$RUN_DIR/.state.XXXXXX" 2>/dev/null); then return 1; fi
  # shellcheck disable=SC2016 # Perl code
  if printf 'was_cordoned=%s\npg_before=%s\ndeadline1=%s\nmoves=%s\n' \
    "$WAS_CORDONED" "$PG_BEFORE" "$DEADLINE1" "${MOVES[*]}" >"$tmp" 2>/dev/null &&
    perl -e 'rename($ARGV[0], $ARGV[1]) or exit 1' "$tmp" "$STATE_FILE" 2>/dev/null; then
    return 0
  fi
  rm -f "$tmp" 2>/dev/null || true
  return 1
}

# read_state: WAS_CORDONED, PG_BEFORE, DEADLINE1 and MOVES from the state file; fails, setting
# none of them, if the file is missing or any value is malformed.
read_state() {
  local line k v wc='' pb='' dl='' mv='' m
  local -a mvs=()
  if [[ ! -f $STATE_FILE || ! -r $STATE_FILE ]]; then return 1; fi
  while IFS= read -r line || [[ -n $line ]]; do
    k=${line%%=*}
    v=${line#*=}
    case $k in
    was_cordoned) wc=$v ;;
    pg_before) pb=$v ;;
    deadline1) dl=$v ;;
    moves) mv=$v ;;
    esac
  done <"$STATE_FILE"
  if [[ ! $wc =~ ^[01]$ || ! $pb =~ $PG_POD_RE || ! $dl =~ ^[0-9]{1,12}$ ]]; then return 1; fi
  read -ra mvs <<<"$mv"
  for m in "${mvs[@]}"; do
    if [[ ! $m =~ $MOVE_RE ]]; then return 1; fi
  done
  WAS_CORDONED=$wc
  PG_BEFORE=$pb
  DEADLINE1=$((10#$dl))
  MOVES=("${mvs[@]}")
}

add_move() { # DB FROM TO
  MOVES+=("$1:$2>$3")
  if ! write_state; then note "cannot record the move $1:$2>$3 in $STATE_FILE"; fi
}

# ---------------------------------------------------------------- stops

# stop_check: succeeds (blocked) if this run's STOP or script marker exists, or if an existing
# directory of either cannot be listed; BLOCK_WHY says which. Creates an absent run directory.
stop_check() {
  BLOCK_WHY=''
  if [[ -d $RUN_DIR ]]; then
    if ! find "$RUN_DIR" -mindepth 1 -maxdepth 1 >/dev/null 2>&1; then
      BLOCK_WHY="cannot list $RUN_DIR"
      return 0
    fi
    if [[ -e $RUN_DIR/STOP || -L $RUN_DIR/STOP ]]; then
      BLOCK_WHY="$RUN_DIR/STOP exists"
      return 0
    fi
  elif [[ -e $RUN_DIR || -L $RUN_DIR ]]; then
    BLOCK_WHY="$RUN_DIR is not a directory"
    return 0
  elif ! mkdir "$RUN_DIR" 2>/dev/null; then
    note "cannot create $RUN_DIR"
  fi
  if [[ -e $MARKER_DIR || -L $MARKER_DIR ]]; then
    if ! find "$MARKER_DIR/" -mindepth 1 -maxdepth 1 >/dev/null 2>&1; then
      BLOCK_WHY="cannot list $MARKER_DIR"
      return 0
    fi
    if [[ -e $MARKER_DIR/$RUN_ID || -L $MARKER_DIR/$RUN_ID ]]; then
      BLOCK_WHY="the script's stop marker $MARKER_DIR/$RUN_ID exists"
      return 0
    fi
  fi
  return 1
}

marker_origin() {
  local line v
  if [[ -f $MARKER_DIR/$RUN_ID && -r $MARKER_DIR/$RUN_ID ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      if [[ $line == worker=* ]]; then
        v=${line#worker=}
        if [[ $v =~ $NODE_RE ]]; then
          printf '%s' "$v"
          return 0
        fi
        break
      fi
    done <"$MARKER_DIR/$RUN_ID" 2>/dev/null || true
  fi
  printf unknown
}

# write_stop ORIGIN REASON: link(2) fails if STOP exists, so the first stop of the run stays.
write_stop() {
  local f="$RUN_DIR/STOP" tmp
  if [[ -e $f || -L $f ]]; then
    note "$f exists; it stays as it is"
    return 0
  fi
  if tmp=$(mktemp "$RUN_DIR/.STOP.XXXXXX" 2>/dev/null); then
    # shellcheck disable=SC2016 # Perl code
    if printf 'run=%s\nworker=%s\nstep=%s\nreason=%s\n' "$RUN_ID" "$1" "$STEP" "$(clean_text "$2")" >"$tmp" 2>/dev/null &&
      chmod 0640 "$tmp" 2>/dev/null &&
      perl -e 'link($ARGV[0], $ARGV[1]) or exit 1' "$tmp" "$f" 2>/dev/null; then
      rm -f "$tmp" 2>/dev/null || true
      note "wrote $f with origin $1"
      return 0
    fi
    rm -f "$tmp" 2>/dev/null || true
  fi
  if [[ -e $f ]]; then return 0; fi
  note "cannot write $f"
  return 1
}

# ensure_marker LINE: after mysql-move exit 21 or a status outside its set the marker may be
# missing, so the driver writes one in the script's format and method, then publishes the metric.
ensure_marker() {
  local m="$MARKER_DIR/$RUN_ID" tmp
  if [[ -e $m || -L $m ]]; then
    note "the script's stop marker $m exists"
  else
    if tmp=$(mktemp "$MARKER_DIR/.tmp-XXXXXX" 2>/dev/null); then
      # shellcheck disable=SC2016 # Perl code
      if printf 'run=%s\nworker=%s\nstep=%s\nwriter=db-switchover-phase2.sh\nresult_line=%s\n' \
        "$RUN_ID" "$WORKER" "$STEP" "$(clean_text "$1")" >"$tmp" 2>/dev/null &&
        chmod 0640 "$tmp" 2>/dev/null &&
        perl -e 'link($ARGV[0], $ARGV[1]) or exit 1' "$tmp" "$m" 2>/dev/null; then
        note "wrote the script's stop marker $m"
      fi
      rm -f "$tmp" 2>/dev/null || true
    fi
    if [[ ! -e $m ]]; then note "cannot write the script's stop marker $m"; fi
  fi
  call publish-metric
  note "db-switchover.sh publish-metric exited $CALL_RC"
}

stop_out() { # REASON
  write_stop "$WORKER" "$1" || true
  uncordon_if_owned
  verdict stop 20 "$1"
}

blocked_out() { # REASON
  if [[ ! -e $RUN_DIR/STOP ]]; then write_stop "$(marker_origin)" "blocked: $1" || true; fi
  uncordon_if_owned
  verdict blocked 22 "blocked by the existing stop of this run: $1"
}

skip_out() { # REASON
  uncordon_if_owned
  if [[ $STEP == final ]]; then verdict awaiting-reboot 10 "$1"; fi
  verdict skip 10 "$1"
}

# ---------------------------------------------------------------- script calls

# call ARGS...: one db-switchover.sh call under timeout, stdout and stderr to files, never a pipe:
# a child the script leaves running keeps the files open, not the driver. CALL_RC, CALL_OUT.
call() {
  local out err left
  CALL_N=$((CALL_N + 1))
  out="$WORK/call$CALL_N.out"
  err="$WORK/call$CALL_N.err"
  left=$((WINDOW_END - $(epoch)))
  # timeout reads 0 as no limit, and a negative value as a usage error (125).
  if ((left < 0)); then left=0; fi
  if NM_RUN_ID=$RUN_ID DBSW_LOCK_HELD=1 DBSW_DEADLINE_AT=$WINDOW_END \
    timeout -k 10 "$((left + 60))" "$SCRIPT" "$@" >"$out" 2>"$err" </dev/null; then
    CALL_RC=0
  else
    CALL_RC=$?
  fi
  cat "$err" >&2 2>/dev/null || true
  CALL_OUT=$out
  note "db-switchover.sh $* exited $CALL_RC: $(head -c 2000 "$out" 2>/dev/null | head -n 1 || true)"
}

in_list() { # WORD LIST...
  local w=$1 x
  shift
  for x in "$@"; do
    if [[ $w == "$x" ]]; then return 0; fi
  done
  return 1
}

# valid_result CMD RC FILE BEFORE: Plan A "Result validity". FILE must hold exactly one line;
# R_* hold its fields.
valid_result() {
  local cmd=$1 rc=$2 f=$3 before=${4:-} content='' size line db LC_ALL=C
  R_RESULT='' R_FROM='' R_TO='' R_STEP='' R_CODE='' R_REASON=''
  if [[ ! -f $f ]]; then return 1; fi
  IFS= read -r -d '' content <"$f" || true
  if ! size=$(wc -c <"$f" 2>/dev/null); then return 1; fi
  size=${size//[[:space:]]/}
  # read stops at a NUL byte, so a shorter read means the file holds one.
  if [[ ! $size =~ ^[0-9]+$ ]] || ((${#content} != size)); then return 1; fi
  if [[ $content != *$'\n' ]]; then return 1; fi
  line=${content%$'\n'}
  if [[ $line == *$'\n'* || ! $line =~ $LINE_RE ]]; then return 1; fi
  R_RESULT=${BASH_REMATCH[1]}
  R_FROM=${BASH_REMATCH[5]}
  R_TO=${BASH_REMATCH[6]}
  R_STEP=${BASH_REMATCH[7]}
  R_CODE=${BASH_REMATCH[8]}
  R_REASON=${BASH_REMATCH[9]}
  case $cmd in
  mysql-*) db=mysql ;;
  pg-*) db=postgres ;;
  *) return 1 ;;
  esac
  if [[ ${BASH_REMATCH[2]} != "$RUN_ID" || ${BASH_REMATCH[3]} != "$db" || ${BASH_REMATCH[4]} != "$WORKER" ]]; then
    return 1
  fi
  case $rc in
  0) valid_go "$cmd" "$before" ;;
  10) valid_skip "$cmd" "$before" ;;
  20) [[ $R_RESULT == stop ]] && in_list "$R_CODE" marker-present marker-unreadable postcondition \
    record-failed marker-not-removed unplanned-exit ;;
  21) [[ $R_RESULT == stop && $R_CODE == marker-unpersisted ]] ;;
  *) return 1 ;;
  esac
}

valid_go() { # CMD BEFORE
  local noop=0
  if [[ $R_RESULT == no-op && $R_CODE == no-op && -n $R_FROM && -z $R_TO ]]; then noop=1; fi
  case $1 in
  mysql-check | pg-check | pg-ready) ((noop)) ;;
  mysql-move)
    ((noop)) || [[ $R_RESULT == moved && $R_CODE == moved && -n $R_FROM && -n $R_TO && $R_FROM != "$R_TO" ]]
    ;;
  pg-wait)
    if [[ $R_RESULT == moved ]]; then
      [[ $R_CODE == moved && -n $2 && $R_FROM == "$2" && -n $R_TO && $R_TO != "$R_FROM" ]]
    else
      ((noop)) && [[ -z $2 || $2 == "$R_FROM" ]]
    fi
    ;;
  *) return 1 ;;
  esac
}

valid_skip() { # CMD BEFORE
  local -a codes
  if [[ $R_RESULT != skip ]]; then return 1; fi
  case $1 in
  mysql-check) codes=(cannot-read bad-start-state recovery-in-progress deadline log-unwritable primary-on-worker) ;;
  pg-check) codes=(cannot-read replica-unhealthy deadline log-unwritable primary-on-worker) ;;
  pg-ready) codes=(cannot-read replica-unhealthy deadline log-unwritable) ;;
  mysql-move) codes=(cannot-read bad-start-state recovery-in-progress node-cordoned replica-unhealthy deadline
    log-unwritable record-unwritable metric-unpublished) ;;
  pg-wait) codes=(cannot-read replica-unhealthy deadline log-unwritable record-unwritable primary-on-worker
    event-unrecorded) ;;
  *) return 1 ;;
  esac
  if ! in_list "$R_CODE" "${codes[@]}"; then return 1; fi
  case $R_CODE in
  primary-on-worker) [[ -n $R_FROM && -z $R_TO ]] ;;
  event-unrecorded) [[ -n $2 && $R_FROM == "$2" && -n $R_TO && $R_TO != "$R_FROM" ]] ;;
  *) [[ -z $R_TO ]] ;;
  esac
}

# classify CMD RC FILE BEFORE: C_CLASS go, skip, stop or blocked (the result handling table);
# C_VALID 1 if the line is valid; C_WHY a reason text.
classify() {
  local cmd=$1 rc=$2
  C_VALID=0
  if valid_result "$cmd" "$rc" "$3" "${4:-}"; then C_VALID=1; fi
  if ((C_VALID)); then
    C_WHY="$cmd exit $rc: $R_CODE: $R_REASON"
  else
    C_WHY="$cmd exit $rc: no valid result line"
  fi
  # A dispatch block comes first, for every command.
  if ((rc == 20 && C_VALID)) && [[ $R_STEP == dispatch-marker && -z $R_FROM && -z $R_TO ]] &&
    in_list "$R_CODE" marker-present marker-unreadable; then
    C_CLASS=blocked
    return 0
  fi
  if [[ $cmd == mysql-move ]]; then
    case $rc in
    0) if ((C_VALID)); then C_CLASS=go; else C_CLASS=skip; fi ;;
    2 | 10) C_CLASS=skip ;;
    # 20, 21, and any status outside {0, 2, 10, 20, 21}: the marker may exist (Plan A:252).
    *) C_CLASS=stop ;;
    esac
  else
    case $rc in
    0) if ((C_VALID)); then C_CLASS=go; else C_CLASS=skip; fi ;;
    20 | 21) C_CLASS=stop ;;
    # Operator decision 2026-12-12: any other status of a read-only command skips.
    *) C_CLASS=skip ;;
    esac
  fi
}

# run_move: mysql-move, classified; on a stop after exit 21 or a status outside its set, the
# marker. Leaves C_CLASS for the caller.
run_move() {
  call mysql-move "$WORKER"
  classify mysql-move "$CALL_RC" "$CALL_OUT"
  if [[ $C_CLASS == stop ]] && ! in_list "$CALL_RC" 0 2 10 20; then
    ensure_marker "$(head -n 1 "$CALL_OUT" 2>/dev/null || true)"
  fi
}

# Before the first call of a step: no temp directory means no call, so no move.
need_work() {
  if [[ -z $WORK ]]; then skip_out "cannot create a temp directory; no database call"; fi
}

# ---------------------------------------------------------------- steps

prune() {
  if [[ -d $LOG_DIR ]] && ! find "$LOG_DIR" -mindepth 1 -maxdepth 1 -type f -name '*.log' ! -name "$RUN_ID.log" \
    -mmin +"$PRUNE_MINUTES" -delete 2>/dev/null; then
    note "pruning $LOG_DIR failed"
  fi
  if [[ -d $RUN_ROOT ]] && ! find "$RUN_ROOT" -mindepth 1 -maxdepth 1 -type d ! -name "$RUN_ID" \
    -mmin +"$PRUNE_MINUTES" -prune -exec rm -rf -- {} + 2>/dev/null; then
    note "pruning $RUN_ROOT failed"
  fi
}

step_pre() {
  prune
  if stop_check; then blocked_out "$BLOCK_WHY"; fi
  if ! read_node; then skip_out "node-unreadable: cannot read the Node or it is malformed"; fi
  # Fresh on every attempt: a cordon left by an earlier attempt is not this attempt's to undo.
  if [[ $NODE_UNSCHED == true ]]; then WAS_CORDONED=1; else WAS_CORDONED=0; fi
  DEADLINE1=$(($(epoch) + WINDOW1))
  PG_BEFORE=''
  MOVES=()
  if ! write_state; then skip_out "state-unwritable: cannot write $STATE_FILE"; fi
  need_work
  WINDOW_END=$DEADLINE1

  call pg-ready "$WORKER"
  classify pg-ready "$CALL_RC" "$CALL_OUT"
  case $C_CLASS in
  skip) skip_out "$C_WHY" ;;
  stop) stop_out "$C_WHY" ;;
  blocked) blocked_out "$C_WHY" ;;
  esac
  PG_BEFORE=$R_FROM
  if ! write_state; then skip_out "state-unwritable: cannot write $STATE_FILE"; fi

  run_move
  case $C_CLASS in
  skip) skip_out "$C_WHY" ;;
  stop) stop_out "$C_WHY" ;;
  blocked) blocked_out "$C_WHY" ;;
  esac
  if [[ $R_RESULT == moved ]]; then add_move mysql "$R_FROM" "$R_TO"; fi
  verdict proceed 0 "pg-ready and mysql-move: go on"
}

step_post_cordon() {
  if stop_check; then
    read_state || true
    blocked_out "$BLOCK_WHY"
  fi
  if ! read_state; then stop_out "state-unreadable: cannot read $STATE_FILE"; fi
  need_work
  WINDOW_END=$DEADLINE1

  call pg-wait "$WORKER" --before "$PG_BEFORE"
  classify pg-wait "$CALL_RC" "$CALL_OUT" "$PG_BEFORE"
  case $C_CLASS in
  skip) skip_out "$C_WHY" ;;
  stop) stop_out "$C_WHY" ;;
  blocked) blocked_out "$C_WHY" ;;
  esac
  if [[ $R_RESULT == moved ]]; then add_move postgres "$R_FROM" "$R_TO"; fi
  verdict proceed 0 "pg-wait: go on"
}

# check_pair: mysql-check, then pg-check. A stop or a block ends the step; otherwise M_OK, M_POW,
# P_OK, P_POW, P_FROM and CHECK_WHY describe the pair.
check_pair() {
  call mysql-check "$WORKER"
  classify mysql-check "$CALL_RC" "$CALL_OUT"
  case $C_CLASS in
  stop) stop_out "$C_WHY" ;;
  blocked) blocked_out "$C_WHY" ;;
  esac
  M_OK=0 M_POW=0
  if ((C_VALID && CALL_RC == 0)); then M_OK=1; fi
  if ((C_VALID && CALL_RC == 10)) && [[ $R_CODE == primary-on-worker ]]; then M_POW=1; fi
  CHECK_WHY=$C_WHY

  call pg-check "$WORKER"
  classify pg-check "$CALL_RC" "$CALL_OUT"
  case $C_CLASS in
  stop) stop_out "$C_WHY" ;;
  blocked) blocked_out "$C_WHY" ;;
  esac
  P_OK=0 P_POW=0 P_FROM=''
  if ((C_VALID && CALL_RC == 0)); then P_OK=1; fi
  if ((C_VALID && CALL_RC == 10)) && [[ $R_CODE == primary-on-worker ]]; then
    P_POW=1
    P_FROM=$R_FROM
  fi
  CHECK_WHY="$CHECK_WHY; $C_WHY"
}

readyz_guard() {
  local i out
  for ((i = 1; i <= READYZ_TRIES; i++)); do
    if out=$(kubectl get --raw=/readyz --request-timeout=20s 2>/dev/null </dev/null) &&
      [[ $out =~ ^[[:space:]]*ok[[:space:]]*$ ]]; then
      return 0
    fi
    if ((i < READYZ_TRIES)); then sleep "$READYZ_SLEEP"; fi
  done
  return 1
}

step_final() {
  local blocked=0
  if stop_check; then blocked=1; fi
  # An unreadable state file leaves the cordon not owned: no retry and no uncordon.
  if ! read_state; then
    WAS_CORDONED=''
    MOVES=()
    note "cannot read $STATE_FILE; the cordon counts as not owned"
  fi
  if ((blocked)); then blocked_out "$BLOCK_WHY"; fi
  need_work
  WINDOW_END=$(($(epoch) + WINDOW2))

  # F1 (a stop) and dispatch blocks end inside check_pair.
  check_pair
  if ((M_OK && P_OK)); then verdict proceed 0 "F2: both checks go on"; fi
  if ! (((M_POW || P_POW) && (M_OK || M_POW) && (P_OK || P_POW))); then
    skip_out "F4: $CHECK_WHY"
  fi

  # F3: the retry, only on a cordon this run owns.
  if [[ $WAS_CORDONED != 0 ]]; then skip_out "F3 without a cordon this run owns: $CHECK_WHY"; fi
  if ! set_cordon uncordon; then skip_out "R1: the uncordon did not take"; fi
  if ((M_POW)); then
    run_move
    case $C_CLASS in
    skip) skip_out "R2: $C_WHY" ;;
    stop) stop_out "R2: $C_WHY" ;;
    blocked) blocked_out "R2: $C_WHY" ;;
    esac
    if [[ $R_RESULT == moved ]]; then add_move mysql "$R_FROM" "$R_TO"; fi
  fi
  if ! set_cordon cordon; then skip_out "R3: the cordon did not take"; fi
  if ((P_POW)); then
    call pg-wait "$WORKER" --before "$P_FROM"
    classify pg-wait "$CALL_RC" "$CALL_OUT" "$P_FROM"
    case $C_CLASS in
    skip) skip_out "R4: $C_WHY" ;;
    stop) stop_out "R4: $C_WHY" ;;
    blocked) blocked_out "R4: $C_WHY" ;;
    esac
    if [[ $R_RESULT != moved ]]; then skip_out "R4: $C_WHY: no switchover"; fi
    add_move postgres "$R_FROM" "$R_TO"
  fi
  if ! readyz_guard; then
    verdict abort 30 "R5: the CP /readyz guard failed $READYZ_TRIES times"
  fi
  check_pair
  if ((M_OK && P_OK)); then verdict proceed 0 "R6: both checks go on after the retry"; fi
  skip_out "R6: $CHECK_WHY"
}

# ---------------------------------------------------------------- status and clear-unfinished

cmd_status() {
  local run=${1:-} d newest='' line w f
  local -A last=()
  local -a order=()
  if [[ -z $run ]]; then
    for d in "$RUN_ROOT"/*/; do
      d=${d%/}
      if [[ ! -d $d ]]; then continue; fi
      if [[ -z $newest || $d -nt $newest ]]; then newest=$d; fi
    done
    if [[ -z $newest ]]; then
      echo "run: none"
      exit 0
    fi
    run=${newest##*/}
  fi
  echo "run: $run"

  f="$RUN_ROOT/$run/STOP"
  if [[ -d $RUN_ROOT/$run ]] && ! find "$RUN_ROOT/$run" -mindepth 1 -maxdepth 1 >/dev/null 2>&1; then
    echo "stop: unknown, cannot list $RUN_ROOT/$run"
  elif [[ -f $f && -r $f ]]; then
    while IFS= read -r line || [[ -n $line ]]; do echo "stop: $line"; done <"$f"
  elif [[ -e $f || -L $f ]]; then
    echo "stop: present, unreadable"
  else
    echo "stop: none"
  fi

  f="$LOG_DIR/$run.log"
  if [[ -f $f && -r $f ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      if [[ $line =~ $VERDICT_RE ]]; then
        w=${BASH_REMATCH[1]}
        if [[ -z ${last[$w]+x} ]]; then order+=("$w"); fi
        last[$w]=$line
      fi
    done <"$f"
  fi
  if ((${#order[@]} == 0)); then
    echo "log: none"
  else
    for w in "${order[@]}"; do echo "verdict: ${last[$w]}"; done
  fi

  local n=0
  if [[ -f $METRIC_FILE && -r $METRIC_FILE ]]; then
    while IFS= read -r line || [[ -n $line ]]; do
      if [[ -z $line || $line == \#* ]]; then continue; fi
      n=$((n + 1))
      if [[ $line =~ [{,]run=\"([^\"]*)\" && ${BASH_REMATCH[1]} == "$run" ]]; then
        echo "metric (this run): $line"
      else
        echo "metric (other run): $line"
      fi
    done <"$METRIC_FILE"
  fi
  if ((n == 0)); then echo "metric: none"; fi
  exit 0
}

cmd_clear_unfinished() {
  local w=$1 run=$2 fd rc line lw lr tmp removed=0
  local -a kept=()
  if ! { exec {fd}>>"$LOCK_FILE"; } 2>/dev/null; then
    say "lock error: cannot open $LOCK_FILE"
    exit 2
  fi
  if flock -E 75 -w 60 "$fd"; then rc=0; else rc=$?; fi
  if ((rc == 75)); then
    say "maintenance running, try again later"
    exit 4
  fi
  if ((rc != 0)); then
    say "lock error: flock exited with status $rc"
    exit 2
  fi
  if [[ ! -f $METRIC_FILE ]]; then
    say "no metric file $METRIC_FILE"
    exit 3
  fi
  while IFS= read -r line || [[ -n $line ]]; do
    lw='' lr=''
    if [[ $line == "$METRIC_NAME{"* ]]; then
      if [[ $line =~ [{,]worker=\"([^\"]*)\" ]]; then lw=${BASH_REMATCH[1]}; fi
      if [[ $line =~ [{,]run=\"([^\"]*)\" ]]; then lr=${BASH_REMATCH[1]}; fi
    fi
    if [[ $lw == "$w" && $lr == "$run" ]]; then
      removed=1
      continue
    fi
    kept+=("$line")
  done <"$METRIC_FILE"
  if ((! removed)); then
    say "no line for worker $w and run $run in $METRIC_FILE"
    exit 3
  fi
  # The temp name does not end in .prom, so the textfile collector never reads it.
  if tmp=$(mktemp "$METRIC_FILE.tmp-XXXXXX" 2>/dev/null); then
    # shellcheck disable=SC2016 # Perl code
    if { if ((${#kept[@]})); then printf '%s\n' "${kept[@]}"; fi; } >"$tmp" 2>/dev/null &&
      chmod 0644 "$tmp" 2>/dev/null &&
      perl -e 'rename($ARGV[0], $ARGV[1]) or exit 1' "$tmp" "$METRIC_FILE" 2>/dev/null; then
      say "removed the line for worker $w and run $run"
      exit 0
    fi
    rm -f "$tmp" 2>/dev/null || true
  fi
  say "cannot rewrite $METRIC_FILE; the line stays"
  exit 2
}

# ---------------------------------------------------------------- main

cleanup() {
  if [[ -n $WORK ]]; then rm -rf "$WORK" 2>/dev/null || true; fi
}

main() {
  local cmd=${1:-}
  case $cmd in
  pre | post-cordon | final)
    if (($# != 2)); then usage "$cmd takes exactly one <worker>"; fi
    WORKER=$2
    if [[ ! $WORKER =~ $NODE_RE ]]; then usage "<worker> must match $NODE_RE"; fi
    RUN_ID=${NM_RUN_ID:-}
    if [[ ! $RUN_ID =~ $RUN_ID_RE ]]; then usage "NM_RUN_ID must be set and match $RUN_ID_RE"; fi
    ;;
  status)
    if (($# > 2)); then usage "status takes at most one <run id>"; fi
    if (($# == 2)) && [[ ! $2 =~ $RUN_ID_RE ]]; then usage "the run ID must match $RUN_ID_RE"; fi
    ;;
  clear-unfinished)
    if (($# != 3)); then usage "clear-unfinished takes <worker> <run id>"; fi
    if [[ ! $2 =~ $NODE_RE ]]; then usage "<worker> must match $NODE_RE"; fi
    if [[ ! $3 =~ $RUN_ID_RE ]]; then usage "the run ID must match $RUN_ID_RE"; fi
    ;;
  *) usage "unknown command '$cmd'" ;;
  esac
  if [[ ! $READYZ_SLEEP =~ ^([0-9]|10)$ ]]; then usage "DBSW_PHASE2_READYZ_SLEEP must be a whole number from 0 to 10"; fi
  check_root
  export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"

  case $cmd in
  status) cmd_status "${2:-}" ;;
  clear-unfinished) cmd_clear_unfinished "$2" "$3" ;;
  esac

  STEP=$cmd
  RUN_DIR="$RUN_ROOT/$RUN_ID"
  STATE_FILE="$RUN_DIR/$WORKER"
  trap cleanup EXIT
  WORK=$(mktemp -d 2>/dev/null) || WORK=''
  open_log
  case $cmd in
  pre) step_pre ;;
  post-cordon) step_post_cordon ;;
  final) step_final ;;
  esac
}

# main runs only when the file is executed: the harness sources it to call valid_result.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
