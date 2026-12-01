#!/usr/bin/env bash
# db-switchover.sh: moves the MySQL primary off a worker with an orchestrator graceful takeover
# and checks Postgres readiness, for the node-maintenance reboot run and for standalone use on
# the CP. Every command needs root (the kubeconfig is 0600 root).
#
# Usage:
#   db-switchover.sh mysql-move <worker>
#   db-switchover.sh mysql-check <worker> | pg-ready <worker> | pg-check <worker>
#   db-switchover.sh pg-wait <worker> [--before <pod>]
#   db-switchover.sh clear-stop <run-id>
#   db-switchover.sh report
#   db-switchover.sh publish-metric
#
# Exit codes:
#   0   done (moved or no-op; clear-stop removed and published; report, publish-metric done)
#   2   usage, not root, lock busy or lock error, maintenance not idle, unknown worker
#   3   report: a read failed or the deadline passed; clear-stop: no such marker or the
#       removal failed; publish-metric: the write failed
#   4   clear-stop removed the marker, but the metric publication failed
#   10  skip: nothing changed
#   20  stop: a person must look; the stop marker blocks this run ID
#   21  stop: the stop marker could not be written
#
# A database command prints one result line on stdout:
#   result=<moved|no-op|skip|stop> run=<id> db=<mysql|postgres> worker=<w> from=<pod> to=<pod>
#   step=<name> reason_code=<code> reason="<text>"
# Step lines go to stderr and to $DBSW_LOG_DIR/runs/<run-id>.log.

# Bash runs this check before it parses the rest of the file. EPOCHREALTIME (seconds_left)
# needs bash 5.0.
if [ "${BASH_VERSINFO[0]:-0}" -lt 5 ]; then
  echo "db-switchover.sh: usage: needs bash 5.0 or later, not ${BASH_VERSION:-unknown}" >&2
  exit 2
fi
set -euo pipefail
umask 027
# The log timestamps come from the printf builtin, which formats local time.
export TZ=UTC

readonly RUN_ID_RE='^[A-Za-z0-9][A-Za-z0-9._-]{0,63}$'
readonly PG_POD_RE='^main-postgres-[0-9]+$'
readonly NODE_RE='^[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?$'
readonly LOCK_WAIT_MAX=60
readonly METRIC_LOCK_WAIT=10
readonly PRUNE_MINUTES=$((56 * 24 * 60))
# jq: the nodes that run a MySQL or Postgres database pod (not HAProxy, orc or the pooler).
readonly DB_POD_NODES='.items[]
  | select((.metadata.labels["app.kubernetes.io/instance"] == "main-mysql"
            and .metadata.labels["app.kubernetes.io/component"] == "database")
        or (.metadata.labels["cnpg.io/cluster"] == "main-postgres"
            and .metadata.labels["cnpg.io/podRole"] == "instance"))
  | .spec.nodeName // empty | select(. != "")'

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The fd check 6 holds the maintenance lock on, until the process exits; bash allocates it.
LOCK_FD=''
CMD=''
WORKER=''
BEFORE=''
CLEAR_ID=''
CTX_DB=''
LOG_OPEN=0
PENDING_LOG=()
WORK_DIR=''

# shellcheck disable=SC2329 # called by the EXIT trap
on_exit() {
  if [[ -n $WORK_DIR ]]; then nolock rm -rf "$WORK_DIR" 2>/dev/null || true; fi
}
trap on_exit EXIT

# ---------------------------------------------------------------- logging

epoch() { printf '%(%s)T' -1; }

# seconds_left EPOCH: the time left until EPOCH, to the microsecond, for timeout; 0 if none.
# Whole seconds from a floored clock would let timeout fire up to 1 s after EPOCH.
seconds_left() {
  local now_us left_us
  now_us=${EPOCHREALTIME/[.,]/}
  left_us=$(($1 * 1000000 - now_us))
  if ((left_us <= 0)); then
    printf 0
    return 0
  fi
  printf '%d.%06d' $((left_us / 1000000)) $((left_us % 1000000))
}

clean_text() { # TEXT: one line, no double quotes, so it fits inside reason="..."
  local s=${1//\"/\'}
  s=${s//$'\n'/ }
  printf '%s' "${s//$'\r'/ }"
}

emit() {
  printf '%s\n' "$1" >&2
  if ((LOG_OPEN)); then
    { printf '%s\n' "$1" >&7; } 2>/dev/null || true
  else
    PENDING_LOG+=("$1")
  fi
}

log_step() {
  local ts
  printf -v ts '%(%Y-%m-%dT%H:%M:%SZ)T' -1
  emit "$ts run=$NM_RUN_ID worker=$WORKER db=$CTX_DB step=$1 decision=$2 reason=\"$(clean_text "$3")\""
}

log_note() {
  local ts
  printf -v ts '%(%Y-%m-%dT%H:%M:%SZ)T' -1
  emit "$ts run=$NM_RUN_ID worker=$WORKER db=$CTX_DB step=$1 note=\"$(clean_text "$2")\""
}

# If a write to the open log fails, the script ignores it: stderr still carries every line.
open_log() {
  local f="$DBSW_LOG_DIR/runs/$NM_RUN_ID.log" line
  if ! { exec 7>>"$f"; } 2>/dev/null; then return 1; fi
  LOG_OPEN=1
  for line in "${PENDING_LOG[@]}"; do
    { printf '%s\n' "$line" >&7; } 2>/dev/null || true
  done
  PENDING_LOG=()
}

finish() {
  local result=$1 code=$2 step=$3 reason=$4 status=$5 from=${6:-} to=${7:-} decision
  decision=$result
  if [[ $result == moved ]]; then decision=move; fi
  log_step "$step" "$decision" "$code: $reason"
  printf 'result=%s run=%s db=%s worker=%s from=%s to=%s step=%s reason_code=%s reason="%s"\n' \
    "$result" "$NM_RUN_ID" "$CTX_DB" "$WORKER" "$from" "$to" "$step" "$code" "$(clean_text "$reason")"
  exit "$status"
}

refuse() { # STEP TEXT: a dispatch refusal with exit 2 and no result line
  log_step "$1" skip "$2"
  exit 2
}

usage() {
  printf 'db-switchover.sh: usage: %s\n' "$1" >&2
  printf '%s\n' "usage: db-switchover.sh mysql-move|mysql-check|pg-ready|pg-check <worker>" \
    "       db-switchover.sh pg-wait <worker> [--before <pod>]" \
    "       db-switchover.sh clear-stop <run-id> | report | publish-metric" >&2
  exit 2
}

# ---------------------------------------------------------------- check 1: usage and IDs

parse_args() {
  CMD=${1:-}
  case $CMD in
  mysql-move | mysql-check | pg-ready | pg-check)
    if (($# != 2)); then usage "$CMD takes exactly one <worker>"; fi
    WORKER=$2
    ;;
  pg-wait)
    if (($# == 2)); then
      WORKER=$2
    elif (($# == 4)) && [[ $3 == --before ]]; then
      WORKER=$2
      BEFORE=$4
      if [[ ! $BEFORE =~ $PG_POD_RE ]]; then usage "--before must match $PG_POD_RE"; fi
    else
      usage "pg-wait <worker> [--before <pod>]"
    fi
    ;;
  clear-stop)
    if (($# != 2)); then usage "clear-stop takes exactly one <run-id>"; fi
    CLEAR_ID=$2
    if [[ ! $CLEAR_ID =~ $RUN_ID_RE ]]; then usage "the run ID must match $RUN_ID_RE"; fi
    ;;
  report | publish-metric)
    if (($# != 1)); then usage "$CMD takes no arguments"; fi
    ;;
  *) usage "unknown command '${CMD}'" ;;
  esac
  case $CMD in
  mysql-*) CTX_DB=mysql ;;
  pg-*) CTX_DB=postgres ;;
  esac
  # The worker name goes into the result line unquoted, so it must be a plain node name.
  if [[ $CMD == mysql-* || $CMD == pg-* ]] && [[ ! $WORKER =~ $NODE_RE ]]; then usage "<worker> must match $NODE_RE"; fi
}

init_env() {
  local now var
  now=$(epoch)
  if [[ -z ${NM_RUN_ID:-} ]]; then
    NM_RUN_ID="$(date -u +%Y%m%dT%H%M%SZ)-$(printf '%04x%04x' "$RANDOM" "$RANDOM")"
  fi
  : "${DBSW_LOG_DIR:=/var/log/node-maintenance/db-switchover}"
  : "${DBSW_STATE_DIR:=/var/lib/node-maintenance}"
  : "${DBSW_METRIC_FILE:=/var/lib/node_exporter/textfile/node_maintenance_db_switchover_stop.prom}"
  : "${DBSW_LOCK_FILE:=/run/node-maintenance.lock}"
  : "${DBSW_LOCK_HELD:=}"
  : "${DBSW_DEADLINE_AT:=$((now + 600))}"
  : "${DBSW_CATCHUP_WAIT:=300}"
  : "${DBSW_TAKEOVER_WAIT:=60}"
  : "${DBSW_ENDPOINT_WAIT:=30}"
  : "${DBSW_HAPROXY_WAIT:=180}"
  : "${DBSW_MOVE_HEADROOM:=300}"
  export NM_RUN_ID DBSW_LOG_DIR DBSW_STATE_DIR DBSW_METRIC_FILE DBSW_LOCK_FILE DBSW_DEADLINE_AT \
    DBSW_CATCHUP_WAIT DBSW_TAKEOVER_WAIT DBSW_ENDPOINT_WAIT DBSW_HAPROXY_WAIT DBSW_MOVE_HEADROOM
  # The CP's kubeconfig; the harness sets KUBECONFIG=/nonexistent so a missing stub fails.
  export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"

  if [[ ! $NM_RUN_ID =~ $RUN_ID_RE ]]; then usage "NM_RUN_ID must match $RUN_ID_RE"; fi
  for var in DBSW_DEADLINE_AT DBSW_CATCHUP_WAIT DBSW_TAKEOVER_WAIT DBSW_ENDPOINT_WAIT \
    DBSW_HAPROXY_WAIT DBSW_MOVE_HEADROOM; do
    if [[ ! ${!var} =~ ^[0-9]{1,12}$ ]]; then usage "$var must be a whole number of seconds"; fi
    # Bash arithmetic reads a leading zero as octal, so "08" would be an error.
    printf -v "$var" '%d' "$((10#${!var}))"
  done
  if [[ -n $DBSW_LOCK_HELD && $DBSW_LOCK_HELD != 1 ]]; then usage "DBSW_LOCK_HELD must be unset or 1"; fi
}

# ---------------------------------------------------------------- check 2: root

check_root() {
  local uid
  if ! uid="$(id -u 2>/dev/null)" || [[ $uid != 0 ]]; then
    echo "db-switchover.sh: needs root (the kubeconfig and the state files are root-only)" >&2
    exit 2
  fi
}

# ---------------------------------------------------------------- markers and the metric

ensure_work_dir() {
  if [[ -z $WORK_DIR ]]; then WORK_DIR=$(unlocked mktemp -d 2>/dev/null) || WORK_DIR=''; fi
  [[ -n $WORK_DIR ]]
}

# A failed stat counts as a failed listing (MK_OK=0). A glob cannot tell an unreadable
# directory from an empty one, and NUL-delimited names keep a newline inside a name.
list_markers() {
  local dir="$DBSW_STATE_DIR/db-switchover-stop" list path name mt
  MK_OK=0
  MK_OWN=0
  MK_NAMES=()
  MK_MTIMES=()
  if [[ ! -d $dir ]] || ! ensure_work_dir; then return 0; fi
  list="$WORK_DIR/markers"
  if ! nolock find -H "$dir" -mindepth 1 -maxdepth 1 -print0 >"$list" 2>/dev/null; then return 0; fi
  while IFS= read -r -d '' path; do
    name=${path##*/}
    if [[ $name == .* ]]; then continue; fi
    if ! mt="$(unlocked stat -c %Y -- "$path" 2>/dev/null)" || [[ ! $mt =~ ^[0-9]+$ ]]; then
      MK_OWN=0
      MK_NAMES=()
      MK_MTIMES=()
      return 0
    fi
    if [[ $name == "$NM_RUN_ID" ]]; then MK_OWN=1; fi
    MK_NAMES+=("$name")
    MK_MTIMES+=("$mt")
  done <"$list"
  MK_OK=1
}

# write_marker TEXT: link(2) fails if any entry, a directory included, has the marker's name,
# so no writer replaces a marker or links into a directory. Plain ln would do the latter.
write_marker() {
  local dir="$DBSW_STATE_DIR/db-switchover-stop" tmp
  local marker="$dir/$NM_RUN_ID"
  if tmp="$(unlocked mktemp "$dir/.tmp-XXXXXX" 2>/dev/null)"; then
    # shellcheck disable=SC2016 # Perl code
    if printf 'run=%s\nworker=%s\n%s\n' "$NM_RUN_ID" "$WORKER" "$1" >"$tmp" 2>/dev/null &&
      nolock chmod 0640 "$tmp" 2>/dev/null &&
      nolock perl -e 'link($ARGV[0], $ARGV[1]) or exit 1' "$tmp" "$marker" 2>/dev/null; then
      nolock rm -f "$tmp" 2>/dev/null || true
      log_note marker "wrote the stop marker $marker"
      return 0
    fi
    nolock rm -f "$tmp" 2>/dev/null || true
  fi
  if [[ -f $marker ]]; then
    log_note marker "the stop marker $marker exists; it stays as it is"
    return 0
  fi
  log_note marker "cannot write the stop marker $marker"
  return 1
}

# publish_metric: the listing and the replacement run under the metric lock, so an older
# observation cannot overwrite a newer one. Check 3 also stops on what this later listing sees,
# so PUB_LISTED, PUB_OK and PUB_OWN keep its result.
publish_metric() {
  local lockf="$DBSW_METRIC_FILE.lock" tmp active=0 since=0 mt
  PUB_LISTED=0
  if ! { exec 8>>"$lockf"; } 2>/dev/null; then
    log_note metric "cannot open $lockf"
    return 1
  fi
  # fd 8 stays open in the subshell: flock locks that open file, which this shell shares.
  if ! nolock flock -w "$METRIC_LOCK_WAIT" 8; then
    exec 8>&-
    log_note metric "no metric lock within ${METRIC_LOCK_WAIT}s"
    return 1
  fi
  list_markers
  PUB_LISTED=1
  PUB_OK=$MK_OK
  PUB_OWN=$MK_OWN
  if ((MK_OK == 0)); then
    active=1
  elif ((${#MK_NAMES[@]} > 0)); then
    active=1
    since=${MK_MTIMES[0]}
    for mt in "${MK_MTIMES[@]}"; do
      if ((mt < since)); then since=$mt; fi
    done
  fi
  # The temp name must not end in .prom: node-exporter reads every *.prom in the directory.
  if ! tmp="$(unlocked mktemp "$DBSW_METRIC_FILE.XXXXXX" 2>/dev/null)"; then
    exec 8>&-
    log_note metric "cannot create a temp file next to $DBSW_METRIC_FILE"
    return 1
  fi
  # 0644: node-exporter scrapes the textfile directory as a non-root user. rename(2) fails if
  # a directory has the metric's name; mv would move the file into it and exit 0.
  # shellcheck disable=SC2016 # Perl code
  if ! printf '%s\n' \
    '# HELP node_maintenance_db_switchover_stop_active 1 if a db-switchover stop marker exists or the marker directory cannot be listed.' \
    '# TYPE node_maintenance_db_switchover_stop_active gauge' \
    "node_maintenance_db_switchover_stop_active $active" \
    '# HELP node_maintenance_db_switchover_stop_since_seconds mtime of the oldest stop marker; 0 if none or the listing failed.' \
    '# TYPE node_maintenance_db_switchover_stop_since_seconds gauge' \
    "node_maintenance_db_switchover_stop_since_seconds $since" >"$tmp" 2>/dev/null ||
    ! nolock chmod 0644 "$tmp" 2>/dev/null ||
    ! nolock perl -e 'rename($ARGV[0], $ARGV[1]) or exit 1' "$tmp" "$DBSW_METRIC_FILE" 2>/dev/null; then
    nolock rm -f "$tmp" 2>/dev/null || true
    exec 8>&-
    log_note metric "cannot replace $DBSW_METRIC_FILE"
    return 1
  fi
  exec 8>&-
  log_note metric "published stop_active=$active since=$since"
  return 0
}

# ---------------------------------------------------------------- reads

# unlocked CMD...: call it only as the first command of a subshell, `(unlocked cmd ...)` or
# `$(unlocked cmd ...)`. It closes that shell's copy of the lock fd, then becomes CMD, so a
# command that outlives this process, such as a read left running after a SIGKILL, cannot hold
# the maintenance lock. Closing the fd on CMD alone, or in a nested `$(nolock ...)`, leaves the
# waiting shell's copy open.
unlocked() {
  if ((BASH_SUBSHELL == 0)); then
    echo "db-switchover.sh: unlocked called outside a subshell" >&2
    exit 3
  fi
  if [[ -n $LOCK_FD ]]; then exec {LOCK_FD}>&-; fi
  exec "$@"
}

# nolock CMD...: runs an external command without the lock fd, outside $(...).
nolock() { (unlocked "$@"); }

# run_bounded LIMIT OUT ERR CMD...: runs CMD without the lock fd under
# `timeout --foreground -k 5 <seconds left until LIMIT>`, stdout to OUT, stderr to ERR ("-"
# keeps this script's stderr). Sets RUN_STARTED and RUN_RC. If no time is left, CMD does not
# start (RUN_STARTED=0): timeout treats a duration of 0 as no limit. --foreground keeps CMD in
# this script's process group, so a Ctrl-C from the terminal reaches it; plain timeout starts a
# group of its own.
run_bounded() {
  local limit=$1 out=$2 err=$3 left
  shift 3
  RUN_STARTED=0
  RUN_RC=''
  left=$(seconds_left "$limit")
  if [[ $left == 0 ]]; then return 0; fi
  RUN_STARTED=1
  if [[ $err == - ]]; then
    if (unlocked timeout --foreground -k 5 "$left" "$@") >"$out"; then RUN_RC=0; else RUN_RC=$?; fi
  else
    if (unlocked timeout --foreground -k 5 "$left" "$@") >"$out" 2>"$err"; then RUN_RC=0; else RUN_RC=$?; fi
  fi
}

# read_cmd BOUND_AT VALIDATOR CMD...: sets READ_OUT and READ_RESULT (ok, cannot-read, or
# deadline if the overall deadline stopped or prevented the read). Each attempt writes to files,
# not a $(...) pipe: timeout returns when its direct child exits, and a leftover child that kept
# a pipe open would hold the call past the deadline. Each attempt gets new files, because a
# leftover child that kept a reused file open could write into a later attempt's reply. The
# files go only when read_cmd returns, so no later attempt can get an inode an earlier one used.
read_cmd() {
  READ_FILES=()
  read_attempts "$@"
  nolock rm -f "${READ_FILES[@]}" 2>/dev/null || true
}

read_attempts() {
  local bound_at=$1 validator=$2 attempt limit left by_deadline rc out outf errf note started
  shift 2
  READ_OUT=''
  READ_RESULT=cannot-read
  for attempt in 1 2 3; do
    limit=$DBSW_DEADLINE_AT
    by_deadline=1
    if [[ -n $bound_at ]] && ((bound_at < limit)); then
      limit=$bound_at
      by_deadline=0
    fi
    left=$((limit - $(epoch)))
    if ((attempt > 1 && left > 0)); then nolock sleep $((left < 2 ? left : 2)); fi
    if ! ensure_work_dir || ! outf=$(unlocked mktemp "$WORK_DIR/read.XXXXXX" 2>/dev/null) ||
      ! errf=$(unlocked mktemp "$WORK_DIR/read.XXXXXX" 2>/dev/null); then
      if ((by_deadline && $(epoch) >= DBSW_DEADLINE_AT)); then
        READ_RESULT=deadline
        log_note read "${*:1:3}: the overall deadline has passed"
      else
        log_note read "${*:1:3}: cannot create a temp file"
      fi
      return 0
    fi
    READ_FILES+=("$outf" "$errf")
    started=$(epoch)
    run_bounded "$limit" "$outf" "$errf" "$@"
    if ((! RUN_STARTED)); then
      if ((by_deadline)); then
        READ_RESULT=deadline
        log_note read "${*:1:3}: the overall deadline leaves no time"
      else
        log_note read "${*:1:3}: the step bound leaves no time"
      fi
      return 0
    fi
    rc=$RUN_RC
    note=''
    if ((rc == 0)); then
      # One read of the file both checks for NUL and supplies the bytes: bash drops NUL from a
      # string, which could turn a bad reply into a valid one, and a child the read left behind
      # could change the file between two reads.
      if ! out="$(unlocked perl -0777 -ne 'exit 1 if /\0/; print' "$outf")"; then
        note="the reply holds a NUL byte or cannot be read"
      elif "$validator" "$out"; then
        READ_OUT=$out
        READ_RESULT=ok
        return 0
      else
        note="invalid reply: ${out:0:120}"
      fi
    fi
    if ((by_deadline && (rc == 124 || rc == 137) && $(epoch) >= DBSW_DEADLINE_AT)); then
      READ_RESULT=deadline
      log_note read "${*:1:3}: stopped at the overall deadline"
      return 0
    fi
    if [[ -z $note ]]; then
      note=$(unlocked head -c 300 "$errf" 2>/dev/null) || note=''
      note="status $rc: $note"
    fi
    log_note read "attempt $attempt of ${*:1:3} started_at=$started failed: $note"
  done
}

# A reply whose node names or labels could mislead the selector in check_worker counts as a
# failed read, so read_cmd retries it. -s with length 1: a second JSON document would give the
# membership query a second answer. An empty nodeName is a Pending pod, not a bad reply.
# \A and \z: jq's $ also matches before a final newline.
# shellcheck disable=SC2329 # read_cmd calls it by name
valid_pod_list() {
  # shellcheck disable=SC2016 # a jq program, not shell
  nolock jq -e -s --arg re '\A[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?\z' 'length == 1 and (.[0]
    | type == "object" and (.items | type) == "array"
    and all(.items[]; type == "object"
      and (.metadata | type) == "object"
      and (.metadata.labels == null
        or ((.metadata.labels | type) == "object" and all(.metadata.labels[]; type == "string")))
      and (.spec == null or (.spec | type) == "object")
      and (.spec.nodeName == null or .spec.nodeName == ""
        or ((.spec.nodeName | type) == "string" and (.spec.nodeName | test($re))))))' \
    >/dev/null 2>&1 <<<"$1"
}

# ---------------------------------------------------------------- dispatch

# check 6: takes the maintenance lock in this process and holds it until the process exits.
take_lock() {
  local wait=$1 rc
  if ! { exec {LOCK_FD}>>"$DBSW_LOCK_FILE"; } 2>/dev/null; then refuse dispatch-lock "lock error: cannot open $DBSW_LOCK_FILE"; fi
  log_note dispatch-lock "waiting up to ${wait}s for $DBSW_LOCK_FILE"
  if flock -E 75 -w "$wait" "$LOCK_FD"; then rc=0; else rc=$?; fi
  if ((rc == 75)); then refuse dispatch-lock "lock busy: $DBSW_LOCK_FILE held for ${wait}s"; fi
  if ((rc != 0)); then refuse dispatch-lock "lock error: flock exited with status $rc"; fi
  log_note dispatch-lock "holding $DBSW_LOCK_FILE"
}

check_worker() {
  local rc
  read_cmd '' valid_pod_list kubectl -n databases get pods -o json
  case $READ_RESULT in
  ok) ;;
  deadline) finish skip deadline dispatch-worker "the deadline passed while reading the database pods" 10 ;;
  *) finish skip cannot-read dispatch-worker "cannot read the database pods" 10 ;;
  esac
  if nolock jq -e --arg w "$WORKER" "any($DB_POD_NODES; . == \$w)" >/dev/null 2>&1 <<<"$READ_OUT"; then
    rc=0
  else
    rc=$?
  fi
  if ((rc == 1)); then
    refuse dispatch-worker "unknown worker '$WORKER': no MySQL or Postgres pod runs on it"
  fi
  if ((rc != 0)); then
    finish skip cannot-read dispatch-worker "cannot parse the database pods" 10
  fi
}

# check 3: a stop outranks every refusal except usage and root. The publication lists the
# markers again under the metric lock; a stop that either listing sees counts.
check_marker() {
  local i own listed
  list_markers
  listed=$MK_OK
  own=$MK_OWN
  for i in "${!MK_NAMES[@]}"; do
    if [[ ${MK_NAMES[i]} != "$NM_RUN_ID" ]]; then
      log_note dispatch-marker "unresolved stop from run ${MK_NAMES[i]}"
    fi
  done
  if ! publish_metric; then log_note dispatch-marker "metric publication failed; the decision stands"; fi
  if ((PUB_LISTED)); then
    if ((! PUB_OK)); then listed=0; fi
    if ((PUB_OWN)); then own=1; fi
  fi
  if ((! listed)); then
    finish stop marker-unreadable dispatch-marker "cannot list $DBSW_STATE_DIR/db-switchover-stop" 20
  fi
  if ((own)); then
    finish stop marker-present dispatch-marker "a stop marker for this run exists" 20
  fi
}

check_deadline() {
  if (($(epoch) >= DBSW_DEADLINE_AT)); then
    finish skip deadline dispatch-deadline "the deadline $DBSW_DEADLINE_AT has passed" 10
  fi
}

# check 7
check_maintenance() {
  local rc
  if ! ensure_work_dir; then refuse dispatch-maintenance "cannot create a temp directory"; fi
  run_bounded "$DBSW_DEADLINE_AT" "$WORK_DIR/maintenance-state" - "$BASH" "$SELF_DIR/maintenance-state.sh"
  if ((! RUN_STARTED)); then
    finish skip deadline dispatch-maintenance "the deadline $DBSW_DEADLINE_AT has passed" 10
  fi
  rc=$RUN_RC
  if (((rc == 124 || rc == 137) && $(epoch) >= DBSW_DEADLINE_AT)); then
    finish skip deadline dispatch-maintenance "the deadline passed while reading the maintenance state" 10
  fi
  # cmp compares every byte; a shell comparison would drop trailing newlines or stop at a NUL.
  if ((rc == 0)) && printf 'idle\n' >"$WORK_DIR/maintenance-idle" &&
    nolock cmp -s "$WORK_DIR/maintenance-state" "$WORK_DIR/maintenance-idle"; then
    return 0
  fi
  local got
  # Bash warns and drops NUL bytes in command substitution, so perl replaces them first.
  # shellcheck disable=SC2016 # $f and $s are perl's, not the shell's
  got=$(unlocked perl -e 'open(my $f, "<", $ARGV[0]) or exit 1; defined(read($f, my $s, 40)) or exit 1; $s =~ s/[^[:alnum:]-]/ /g; print $s' "$WORK_DIR/maintenance-state" 2>/dev/null) || got=''
  refuse dispatch-maintenance "maintenance state is not exactly the line idle (status $rc): $got"
}

db_dispatch() {
  local left
  log_note dispatch "command=$CMD lock_held=${DBSW_LOCK_HELD:-0} deadline_at=$DBSW_DEADLINE_AT catchup_wait=$DBSW_CATCHUP_WAIT takeover_wait=$DBSW_TAKEOVER_WAIT endpoint_wait=$DBSW_ENDPOINT_WAIT haproxy_wait=$DBSW_HAPROXY_WAIT move_headroom=$DBSW_MOVE_HEADROOM"
  check_marker
  # check 4
  if ! open_log; then
    finish skip log-unwritable dispatch-log "cannot open $DBSW_LOG_DIR/runs/$NM_RUN_ID.log" 10
  fi
  check_deadline
  if [[ $CMD == mysql-move && -z $DBSW_LOCK_HELD ]]; then
    left=$((DBSW_DEADLINE_AT - $(epoch)))
    if ((left <= 0)); then
      finish skip deadline dispatch-deadline "the deadline $DBSW_DEADLINE_AT has passed" 10
    fi
    take_lock $((left < LOCK_WAIT_MAX ? left : LOCK_WAIT_MAX))
    # A same-run marker or the deadline can arrive during the lock wait.
    check_marker
    check_deadline
    check_maintenance
  fi

  # check 8
  check_worker
}

# ---------------------------------------------------------------- commands

prune_logs() {
  local d out deleted
  for d in runs results; do
    if out="$(unlocked find "$DBSW_LOG_DIR/$d" -mindepth 1 -maxdepth 1 -type f -mmin +"$PRUNE_MINUTES" -print -delete 2>&1)"; then
      if [[ -n $out ]]; then
        mapfile -t deleted <<<"$out"
        log_note prune "deleted ${#deleted[@]} file(s) older than 56 days in $d/"
      fi
    else
      log_note prune "pruning $d/ failed: $out"
    fi
  done
}

not_implemented() {
  log_note body "$CMD: not implemented"
  echo "db-switchover.sh: $CMD: not implemented" >&2
  exit 2
}

cmd_mysql_move() {
  prune_logs
  not_implemented
}

cmd_report() {
  local listed i
  list_markers
  listed=$MK_OK
  if ((! listed)); then
    echo "markers: cannot-read"
  elif ((${#MK_NAMES[@]} == 0)); then
    echo "markers: none"
  else
    for i in "${!MK_NAMES[@]}"; do
      printf 'marker run=%s mtime=%s\n' "${MK_NAMES[i]}" "${MK_MTIMES[i]}"
    done
  fi
  if ! publish_metric; then log_note report "metric publication failed"; fi
  if (($(epoch) >= DBSW_DEADLINE_AT)); then
    log_note report "the deadline $DBSW_DEADLINE_AT has passed"
    exit 3
  fi
  echo "database-state: PLACEHOLDER, not implemented yet"
  if ((! listed)); then exit 3; fi
  exit 0
}

cmd_clear_stop() {
  local marker="$DBSW_STATE_DIR/db-switchover-stop/$CLEAR_ID"
  if [[ -z $DBSW_LOCK_HELD ]]; then take_lock "$LOCK_WAIT_MAX"; fi
  if [[ ! -e $marker && ! -L $marker ]]; then
    log_note clear-stop "no stop marker for run $CLEAR_ID"
    exit 3
  fi
  if ! nolock rm -- "$marker" 2>/dev/null; then
    log_note clear-stop "cannot remove $marker"
    exit 3
  fi
  log_note clear-stop "removed the stop marker of run $CLEAR_ID"
  if ! publish_metric; then
    log_note clear-stop "metric stale until the next publish-metric"
    exit 4
  fi
  exit 0
}

main() {
  parse_args "$@"
  init_env
  check_root
  case $CMD in
  publish-metric)
    if ! publish_metric; then exit 3; fi
    exit 0
    ;;
  clear-stop) cmd_clear_stop ;;
  report) cmd_report ;;
  esac
  db_dispatch
  case $CMD in
  mysql-move) cmd_mysql_move ;;
  *) not_implemented ;;
  esac
}

# main runs only when the file is executed: the harness sources it to call write_marker.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
