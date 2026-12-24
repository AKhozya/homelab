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
readonly MYSQL_POD_RE='^main-mysql-mysql-[0-9]+$'
readonly HAP_POD_RE='^main-mysql-haproxy-[0-9]+$'
readonly ORC_POD_RE='^main-mysql-orc-[0-9]+$'
readonly MYSQL_FQDN_SUFFIX=.main-mysql-mysql.databases
readonly ORC_MASTER_RE='^main-mysql-mysql-[0-9]+\.main-mysql-mysql\.databases:3306$'
readonly IPV4_RE='^([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})$'
readonly HAP_ADDR_SUFFIX=.main-mysql-mysql-proxy.databases.svc.cluster.local:3306
readonly MYSQL_PW_FILE=/etc/mysql/mysql-users-secret/root
# which-cluster-master needs an instance of the cluster; spike S2 asked through this one.
readonly ORC_ANY_INSTANCE=main-mysql-mysql-0.main-mysql-mysql.databases:3306
# The three wrappers expand inside the pod, so no password reaches this host's argv or logs.
# shellcheck disable=SC2016
readonly IN_POD='MYSQL_PWD=$(<"$1") || exit 1; export MYSQL_PWD; shift; exec mysql "$@"'
# shellcheck disable=SC2016
readonly ORC_WRAP='ORCHESTRATOR_AUTH_USER=orchestrator; ORCHESTRATOR_AUTH_PASSWORD=$(<"/etc/orchestrator/orchestrator-users-secret/orchestrator") || exit 1; export ORCHESTRATOR_AUTH_USER ORCHESTRATOR_AUTH_PASSWORD; exec orchestrator-client "$@"'
# shellcheck disable=SC2016
readonly CURL_WRAP='p=$(<"/etc/orchestrator/orchestrator-users-secret/orchestrator") || exit 1; exec curl -s --fail -w "\n%{http_code}" -u "orchestrator:$p" "http://127.0.0.1:3000$1"'
# One tab-separated row from mysql-fix-primary.sh. IFS=tab collapses empty fields, so no field is
# empty: read_only super_read_only source io applier gtid named_channels last_io_error, with
# source '-' for no default channel and '?' for an empty HOST.
readonly STATE_SQL="SELECT @@read_only, @@super_read_only, IFNULL((SELECT IF(HOST = '', '?', HOST) FROM performance_schema.replication_connection_configuration WHERE CHANNEL_NAME = ''), '-'), IFNULL((SELECT SERVICE_STATE FROM performance_schema.replication_connection_status WHERE CHANNEL_NAME = ''), '-'), IFNULL((SELECT SERVICE_STATE FROM performance_schema.replication_applier_status WHERE CHANNEL_NAME = ''), '-'), IFNULL(NULLIF(REPLACE(@@gtid_executed, CHAR(10), ''), ''), '-'), (SELECT COUNT(*) FROM performance_schema.replication_connection_configuration WHERE CHANNEL_NAME <> ''), IFNULL(NULLIF(REPLACE((SELECT LAST_ERROR_MESSAGE FROM performance_schema.replication_connection_status WHERE CHANNEL_NAME = ''), CHAR(9), ' '), ''), '-')"

SELF_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
# The fd check 6 holds the maintenance lock on, until the process exits; bash allocates it.
LOCK_FD=''
CMD=''
WORKER=''
BEFORE=''
# 1 from pg-wait --before until a poll lists exactly two instance pods (pg_snapshot).
PG_BEFORE_CHECK=0
CLEAR_ID=''
CTX_DB=''
LOG_OPEN=0
PENDING_LOG=()
WORK_DIR=''
# DBSW_POLL_INTERVAL in microseconds: the pause between read attempts and between polls. init_env
# sets it; a caller that sources the script without init_env gets the production 2 s.
POLL_US=2000000

# 1 once finish or guard_exit has started the call's one result line.
PLANNED_EXIT=0
# The caller's stdout, saved by main before dispatch: a signal handled while a helper runs with fd 1
# redirected (to a file or /dev/null) must still print the result line to the caller.
RESULT_FD=1
# The first TERM, INT or HUP after the traps are set; sig_check acts on it at the next checkpoint.
SIG_PENDING=''
# The row-5 line, status and step-log text, set before finish_recorded's append, so the guard
# logs and prints that line. RECORDED_APPEND_STARTED is 1 once append_result recorded has started;
# until then the guard appends the line itself.
RECORDED_LINE=''
RECORDED_STATUS=0
RECORDED_LOG=''
RECORDED_APPEND_STARTED=0

# shellcheck disable=SC2329 # called by the EXIT trap
on_exit() {
  local rc=$?
  if ((${MOVE_GUARDED:-0} && ! PLANNED_EXIT)); then
    guard_exit "the call exited with status $rc outside its result line"
  fi
  if [[ -n $WORK_DIR ]]; then nolock rm -rf "$WORK_DIR" 2>/dev/null || true; fi
}
trap on_exit EXIT

# ---------------------------------------------------------------- logging

epoch() { printf '%(%s)T' -1; }

# usec_left EPOCH: the microseconds left until EPOCH; 0 if none. Whole seconds from a floored
# clock would put every limit up to 1 s late.
usec_left() {
  local now_us left_us
  now_us=${EPOCHREALTIME/[.,]/}
  left_us=$(($1 * 1000000 - now_us))
  if ((left_us < 0)); then left_us=0; fi
  printf '%d' "$left_us"
}

fmt_usec() { printf '%d.%06d' $(($1 / 1000000)) $(($1 % 1000000)); }

# seconds_left EPOCH: the time left until EPOCH, for timeout; 0 if none.
seconds_left() {
  local left_us
  left_us=$(usec_left "$1")
  if ((left_us == 0)); then
    printf 0
    return 0
  fi
  fmt_usec "$left_us"
}

clean_text() { # TEXT: one line, no double quotes, so it fits inside reason="..."
  local s=${1//\"/\'}
  s=${s//$'\n'/ }
  printf '%s' "${s//$'\r'/ }"
}

# A failed stderr write (a full or closed stderr) must not end the call through set -e.
emit() {
  printf '%s\n' "$1" 1>&2 2>/dev/null || true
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

# result_text RESULT CODE STEP REASON FROM TO: the result line, without its newline, in
# RESULT_TEXT. The results file and stdout get the same text.
result_text() {
  local reason
  reason=$(clean_text "$4")
  printf -v RESULT_TEXT 'result=%s run=%s db=%s worker=%s from=%s to=%s step=%s reason_code=%s reason="%s"' \
    "$1" "$NM_RUN_ID" "$CTX_DB" "$WORKER" "$5" "$6" "$3" "$2" "$reason"
}

# finish RESULT CODE STEP REASON STATUS [FROM [TO]]: the call's only planned exit after dispatch.
finish() {
  local result=$1 code=$2 step=$3 reason=$4 status=$5 from=${6:-} to=${7:-} decision
  decision=$result
  if [[ $result == moved ]]; then decision=move; fi
  log_step "$step" "$decision" "$code: $reason"
  result_text "$result" "$code" "$step" "$reason" "$from" "$to"
  # Set before the printf: a signal that arrives from here on leaves this line the only one.
  PLANNED_EXIT=1
  printf '%s\n' "$RESULT_TEXT" 1>&"$RESULT_FD"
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
  local now var frac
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
  : "${DBSW_PG_WAIT:=180}"
  : "${DBSW_PG_REJOIN_WAIT:=300}"
  : "${DBSW_POLL_INTERVAL:=2}"
  export NM_RUN_ID DBSW_LOG_DIR DBSW_STATE_DIR DBSW_METRIC_FILE DBSW_LOCK_FILE DBSW_DEADLINE_AT \
    DBSW_CATCHUP_WAIT DBSW_TAKEOVER_WAIT DBSW_ENDPOINT_WAIT DBSW_HAPROXY_WAIT DBSW_MOVE_HEADROOM \
    DBSW_PG_WAIT DBSW_PG_REJOIN_WAIT DBSW_POLL_INTERVAL
  # The CP's kubeconfig; the harness sets KUBECONFIG=/nonexistent so a missing stub fails.
  export KUBECONFIG="${KUBECONFIG:-/etc/rancher/k3s/k3s.yaml}"

  if [[ ! $NM_RUN_ID =~ $RUN_ID_RE ]]; then usage "NM_RUN_ID must match $RUN_ID_RE"; fi
  for var in DBSW_DEADLINE_AT DBSW_CATCHUP_WAIT DBSW_TAKEOVER_WAIT DBSW_ENDPOINT_WAIT \
    DBSW_HAPROXY_WAIT DBSW_MOVE_HEADROOM DBSW_PG_WAIT DBSW_PG_REJOIN_WAIT; do
    if [[ ! ${!var} =~ ^[0-9]{1,12}$ ]]; then usage "$var must be a whole number of seconds"; fi
    # Bash arithmetic reads a leading zero as octal, so "08" would be an error.
    printf -v "$var" '%d' "$((10#${!var}))"
  done
  if [[ -n $DBSW_LOCK_HELD && $DBSW_LOCK_HELD != 1 ]]; then usage "DBSW_LOCK_HELD must be unset or 1"; fi
  # The harness shortens the pause; an upper limit of 2 s means it can only make polling faster.
  if [[ ! $DBSW_POLL_INTERVAL =~ ^([0-9]{1,12})(\.([0-9]{1,6}))?$ ]]; then
    usage "DBSW_POLL_INTERVAL must be a number of seconds above 0 and at most 2, with at most 6 decimals"
  fi
  frac=${BASH_REMATCH[3]}000000
  POLL_US=$((10#${BASH_REMATCH[1]} * 1000000 + 10#${frac:0:6}))
  if ((POLL_US <= 0 || POLL_US > 2000000)); then
    usage "DBSW_POLL_INTERVAL must be a number of seconds above 0 and at most 2, with at most 6 decimals"
  fi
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
# directory from an empty one, and NUL-delimited names keep a newline inside a name. read -d ''
# ends the loop on EOF and on a read error alike, so the listing counts only if the loop consumed
# every byte of the list: each record's length plus its NUL, counted in the C locale.
list_markers() {
  local dir="$DBSW_STATE_DIR/db-switchover-stop" list lfd path name mt size consumed=0 LC_ALL=C
  MK_OK=0
  MK_OWN=0
  MK_NAMES=()
  MK_MTIMES=()
  if [[ ! -d $dir ]] || ! ensure_work_dir; then return 0; fi
  list="$WORK_DIR/markers"
  if ! nolock find -H "$dir" -mindepth 1 -maxdepth 1 -print0 >"$list" 2>/dev/null; then return 0; fi
  # The loop, the regular-file test and the size read all use one open fd, so replacing the list
  # by path cannot change which file supplies the size. WORK_DIR is a private mktemp -d directory
  # that only root can write, so a list replaced between find and this open is outside the threat
  # model. set -e is off if publish_metric runs in a condition, so a failed open must return here.
  if ! { exec {lfd}<"$list"; } 2>/dev/null; then return 0; fi
  while IFS= read -r -d '' path; do
    consumed=$((consumed + ${#path} + 1))
    name=${path##*/}
    if [[ $name == .* ]]; then continue; fi
    if ! mt="$(unlocked stat -c %Y -- "$path" 2>/dev/null)" || [[ ! $mt =~ ^[0-9]+$ ]]; then
      MK_OWN=0
      MK_NAMES=()
      MK_MTIMES=()
      exec {lfd}<&-
      return 0
    fi
    if [[ $name == "$NM_RUN_ID" ]]; then MK_OWN=1; fi
    MK_NAMES+=("$name")
    MK_MTIMES+=("$mt")
  done <&"$lfd" || {
    exec {lfd}<&-
    return 0
  }
  # Only a regular file's size counts its bytes: a FIFO or a directory can match the count by chance.
  # Bash tests /dev/fd/N as the open fd N; stat -L follows Linux's /dev/fd/N link to that file.
  if [[ ! -f /dev/fd/$lfd ]] || ! size="$(unlocked stat -L -c %s -- "/dev/fd/$lfd" 2>/dev/null)" ||
    [[ $size != "$consumed" ]]; then
    exec {lfd}<&-
    MK_OWN=0
    MK_NAMES=()
    MK_MTIMES=()
    return 0
  fi
  exec {lfd}<&-
  MK_OK=1
}

# write_marker TEXT: link(2) fails if any entry, a directory included, has the marker's name,
# so no writer replaces a marker or links into a directory. Plain ln would do the latter.
# WM_LINKED is 1 only if this call linked the marker, so a rollback removes no marker it did not
# write.
write_marker() {
  local dir="$DBSW_STATE_DIR/db-switchover-stop" tmp
  local marker="$dir/$NM_RUN_ID"
  WM_LINKED=0
  if tmp="$(unlocked mktemp "$dir/.tmp-XXXXXX" 2>/dev/null)"; then
    # shellcheck disable=SC2016 # Perl code
    if printf 'run=%s\nworker=%s\n%s\n' "$NM_RUN_ID" "$WORKER" "$1" >"$tmp" 2>/dev/null &&
      nolock chmod 0640 "$tmp" 2>/dev/null &&
      withlock perl -e 'link($ARGV[0], $ARGV[1]) or exit 1' "$tmp" "$marker" 2>/dev/null; then
      WM_LINKED=1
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

# marker_back: after the publication that follows a removal of this run's marker, sets MB_BACK to
# 1 if the marker is back, else 0, and MB_HOW to the evidence. PUB_LISTED is 1 after any listing,
# an incomplete one included, so PUB_OWN counts only if PUB_OK is 1 too. Otherwise a probe
# decides, and only a confirmed absence counts as gone: a failed lookup counts as back, but it
# shows no marker, so MB_UNSURE names the failed check and the callers do not say "is back".
marker_back() {
  MB_UNSURE=''
  if ((PUB_LISTED && PUB_OK)); then
    MB_BACK=$PUB_OWN MB_HOW="in the final listing"
    return 0
  fi
  MS_STATE=unknown
  marker_state "$DBSW_STATE_DIR/db-switchover-stop/$NM_RUN_ID"
  MB_BACK=1 MB_HOW="after the final publication, which gave no complete listing (lookup: $MS_STATE)"
  if [[ $MS_STATE == absent ]]; then MB_BACK=0; fi
  if [[ $MS_STATE == unknown ]]; then MB_UNSURE="the final publication gave no complete listing, and the lookup failed"; fi
}

# final_listed NAME: the last publication gave a complete listing, and it names NAME. A failed
# lookup shows no marker, so only such a listing lets a message say that the marker stays.
final_listed() {
  local n
  if ((! PUB_LISTED || ! PUB_OK)); then return 1; fi
  for n in "${MK_NAMES[@]}"; do
    if [[ $n == "$1" ]]; then return 0; fi
  done
  return 1
}

# publish_metric [after]: the listing and the replacement run under the metric lock, so an older
# observation cannot overwrite a newer one. Check 3 also stops on what this later listing sees,
# so PUB_LISTED, PUB_OK and PUB_OWN keep its result. "after" marks the publication that follows a
# removal of this run's marker; the guard publishes only if that one has not started.
publish_metric() {
  if [[ ${1:-} == after ]]; then PUB_DONE_AFTER=1; fi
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
# `$(unlocked cmd ...)`. It closes that shell's copy of the lock fd and of the caller's stdout,
# then replaces the subshell with CMD, so a command that outlives this process, such as a read
# left running after a SIGKILL, holds neither. Closing the fd on CMD alone, or in a nested
# `$(nolock ...)`, leaves the waiting shell's copy open.
unlocked() {
  if ((BASH_SUBSHELL == 0)); then
    echo "db-switchover.sh: unlocked called outside a subshell" >&2
    exit 3
  fi
  if [[ -n $LOCK_FD ]]; then exec {LOCK_FD}>&-; fi
  # A command left running after the script ends must not hold the caller's stdout open.
  if ((RESULT_FD != 1)); then exec {RESULT_FD}>&-; fi
  exec "$@"
}

# nolock CMD...: runs an external command without the lock fd, outside $(...).
nolock() { (unlocked "$@"); }

# keeplock CMD...: call it only as the first command of a subshell, `(keeplock cmd ...)`. It
# closes that shell's copy of the caller's stdout and becomes CMD, but keeps the lock fd: a link or
# an rm of a stop marker left running after a SIGKILL may still create or unlink it, so a later
# call must not take the lock and use the marker path until that command has ended.
keeplock() {
  if ((BASH_SUBSHELL == 0)); then
    echo "db-switchover.sh: keeplock called outside a subshell" >&2
    exit 3
  fi
  if ((RESULT_FD != 1)); then exec {RESULT_FD}>&-; fi
  exec "$@"
}

withlock() { (keeplock "$@"); }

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
# deadline if the overall deadline stopped or prevented the read). READ_CUT is 1 if BOUND_AT
# stopped or prevented an attempt, so a caller can tell a read the step bound cut from a failed one. READ_RAW
# keeps the reply's trailing newlines, which READ_OUT drops. READ_LABEL, if set for the call,
# names the read in the log. Each attempt writes to files,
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
  local bound_at=$1 validator=$2 attempt limit pause_us by_deadline rc out raw outf errf note started
  local what=${READ_LABEL:-${*:3:3}} redact=0 a
  shift 2
  READ_OUT=''
  READ_RAW=''
  READ_RESULT=cannot-read
  READ_CUT=0
  # An authenticated client can echo its credentials in a reply or on stderr, so the log of such
  # a read carries only the label and the status.
  for a in "$@"; do
    if [[ $a == "$IN_POD" || $a == "$ORC_WRAP" || $a == "$CURL_WRAP" ]]; then redact=1; fi
  done
  for attempt in 1 2 3; do
    limit=$DBSW_DEADLINE_AT
    by_deadline=1
    if [[ -n $bound_at ]] && ((bound_at < limit)); then
      limit=$bound_at
      by_deadline=0
    fi
    if ((attempt > 1)); then
      pause_us=$(usec_left "$limit")
      if ((pause_us > POLL_US)); then pause_us=$POLL_US; fi
      if ((pause_us > 0)); then nolock sleep "$(fmt_usec "$pause_us")"; fi
    fi
    if ! ensure_work_dir || ! outf=$(unlocked mktemp "$WORK_DIR/read.XXXXXX" 2>/dev/null) ||
      ! errf=$(unlocked mktemp "$WORK_DIR/read.XXXXXX" 2>/dev/null); then
      if ((by_deadline && $(epoch) >= DBSW_DEADLINE_AT)); then
        READ_RESULT=deadline
        log_note read "$what: the overall deadline has passed"
      else
        log_note read "$what: cannot create a temp file"
      fi
      return 0
    fi
    READ_FILES+=("$outf" "$errf")
    started=$(epoch)
    run_bounded "$limit" "$outf" "$errf" "$@"
    if ((! RUN_STARTED)); then
      if ((by_deadline || $(epoch) >= DBSW_DEADLINE_AT)); then
        READ_RESULT=deadline
        log_note read "$what: the overall deadline leaves no time"
      else
        READ_CUT=1
        log_note read "$what: the step bound leaves no time"
      fi
      return 0
    fi
    rc=$RUN_RC
    note=''
    if ((rc == 0)); then
      # One read of the file both checks for NUL and supplies the bytes: bash drops NUL from a
      # string, which could turn a bad reply into a valid one, and a child the read left behind
      # could change the file between two reads. The "." keeps the trailing newlines that $(...)
      # would drop.
      # shellcheck disable=SC2016 # Perl code
      if ! raw="$(unlocked perl -e 'open(my $f, "<", $ARGV[0]) or exit 1; local $/; my $s = <$f>;
          $s = "" unless defined $s; exit 1 if $s =~ /\0/; print $s, "."' "$outf")"; then
        note="status 0: the reply holds a NUL byte or cannot be read"
      else
        raw=${raw%.}
        out=$(printf '%s' "$raw")
        READ_RAW=$raw
        if "$validator" "$out"; then
          READ_OUT=$out
          READ_RESULT=ok
          return 0
        fi
        note="status 0: invalid reply"
        if ((! redact)); then note="status 0: invalid reply: ${out:0:120}"; fi
      fi
    fi
    if (((rc == 124 || rc == 137) && $(epoch) >= DBSW_DEADLINE_AT)); then
      READ_RESULT=deadline
      log_note read "$what: stopped at the overall deadline"
      return 0
    fi
    if ((! by_deadline && (rc == 124 || rc == 137) && $(epoch) >= limit)); then
      READ_CUT=1
      log_note read "$what: stopped at the step bound"
      return 0
    fi
    if [[ -z $note ]]; then
      note="status $rc"
      if ((! redact)); then
        note=$(unlocked head -c 300 "$errf" 2>/dev/null) || note=''
        note="status $rc: $note"
      fi
    fi
    log_note read "attempt $attempt of $what started_at=$started failed: $note"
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

# The snapshot also needs the fields it reads to have their types, so a malformed reply goes
# through read_cmd's retries. A Pending pod has no podIP and may have no containerStatuses.
# shellcheck disable=SC2329
valid_snap_pods() {
  valid_pod_list "$1" || return 1
  # shellcheck disable=SC2016 # a jq program, not shell
  nolock jq -e --arg mysql '\Amain-mysql-mysql-[0-9]+\z' --arg hap '\Amain-mysql-haproxy-[0-9]+\z' \
    --arg orc '\Amain-mysql-orc-[0-9]+\z' --arg ip '\A[0-9]{1,3}(\.[0-9]{1,3}){3}\z' '
    {database: $mysql, proxy: $hap, orchestrator: $orc} as $names
    | all(.items[] | select(.metadata.labels["app.kubernetes.io/instance"] == "main-mysql");
      (.metadata.name | type) == "string"
      and ($names[.metadata.labels["app.kubernetes.io/component"] // ""] as $re
        | $re == null or (.metadata.name | test($re)))
      and (.metadata.deletionTimestamp == null or (.metadata.deletionTimestamp | type) == "string")
      and (.status == null or ((.status | type) == "object"
        and (.status.phase == null or (.status.phase | type) == "string")
        and (.status.podIP == null or .status.podIP == ""
          or ((.status.podIP | type) == "string" and (.status.podIP | test($ip))
            and all(.status.podIP | split(".")[]; tonumber <= 255)))
        and (.status.conditions == null or ((.status.conditions | type) == "array"
          and all(.status.conditions[]; type == "object" and (.type | type) == "string"
            and (.status | type) == "string"
            and (.type != "Ready" or .status == "True" or .status == "False" or .status == "Unknown"))))
        and (.status.containerStatuses == null or ((.status.containerStatuses | type) == "array"
          and all(.status.containerStatuses[]; type == "object" and (.name | type) == "string"
            and (.state | type) == "object" and (.state | length) <= 1
            and all(.state | to_entries[];
              (.key == "running" or .key == "waiting" or .key == "terminated")
              and (.value | type) == "object")))))))' >/dev/null 2>&1 <<<"$1"
}

# shellcheck disable=SC2329
valid_node_list() {
  # shellcheck disable=SC2016 # a jq program, not shell
  nolock jq -e -s --arg re '\A[a-z0-9]([-a-z0-9.]{0,251}[a-z0-9])?\z' 'length == 1 and (.[0]
    | type == "object" and (.items | type) == "array"
    and all(.items[]; type == "object" and (.metadata | type) == "object"
      and (.metadata.name | type) == "string" and (.metadata.name | test($re))
      and (.spec == null or ((.spec | type) == "object"
        and (.spec.unschedulable == null or (.spec.unschedulable | type) == "boolean")))))' \
    >/dev/null 2>&1 <<<"$1"
}

# shellcheck disable=SC2329
valid_raft_health() { [[ $1 == '"healthy"' ]]; }

# shellcheck disable=SC2329
valid_raft_state() { [[ $1 == '"Leader"' || $1 == '"Follower"' ]]; }

# shellcheck disable=SC2329
valid_raft_leader() {
  local re='^"([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3})\.([0-9]{1,3}):([0-9]{1,5})"$' i
  if [[ ! $1 =~ $re ]]; then return 1; fi
  for i in 1 2 3 4; do
    if ((10#${BASH_REMATCH[i]} > 255)); then return 1; fi
  done
  ((10#${BASH_REMATCH[5]} >= 1 && 10#${BASH_REMATCH[5]} <= 65535))
}

# READ_RAW: a blank line after the name would be a second line, which $(...) hides.
# shellcheck disable=SC2329
valid_orc_master() { [[ $1 =~ $ORC_MASTER_RE && ($READ_RAW == "$1" || $READ_RAW == "$1"$'\n') ]]; }

# shellcheck disable=SC2329
valid_orc_cluster() {
  nolock jq -e -s 'length == 1 and (.[0] | type == "array" and all(.[]; type == "object"
    and (.Key | type) == "object" and (.Key.Hostname | type) == "string"
    and (.Key.Port | type) == "number" and (.IsDowntimed | type) == "boolean"
    and (.SecondsBehindMaster | type) == "object"
    and (.SecondsBehindMaster.Valid | type) == "boolean"
    and (.SecondsBehindMaster.Int64 | type) == "number"))' >/dev/null 2>&1 <<<"$1"
}

# shellcheck disable=SC2329
valid_audit_recovery() {
  nolock jq -e -s 'length == 1 and (.[0] | type == "array" and all(.[]; type == "object"
    and (.IsActive | type) == "boolean"
    and (.AnalysisEntry | type) == "object"
    and (.AnalysisEntry.ClusterDetails | type) == "object"
    and (.AnalysisEntry.ClusterDetails.ClusterAlias | type) == "string"))' >/dev/null 2>&1 <<<"$1"
}

# ClusterName is the master's host:port when the recovery was blocked, so it changes with the
# master; an empty or missing name cannot be matched to a cluster.
# shellcheck disable=SC2329
valid_blocked_recoveries() {
  nolock jq -e -s 'length == 1 and (.[0] | type == "array" and all(.[]; type == "object"
    and (.ClusterName | type) == "string" and .ClusterName != ""))' >/dev/null 2>&1 <<<"$1"
}

# The sed range must end at the next backend: a reply cut short would read as an empty list.
# shellcheck disable=SC2329
valid_hap_list() {
  local -a lines
  mapfile -t lines <<<"$1"
  ((${#lines[@]} >= 2)) &&
    [[ ${lines[0]} =~ ^[[:space:]]*backend[[:space:]]+mysql-replicas[[:space:]]*$ ]] &&
    [[ ${lines[-1]} =~ ^[[:space:]]*backend[[:space:]]+mysql-x[[:space:]]*$ ]]
}

# shellcheck disable=SC2329
valid_sql_row() {
  local -a f
  if [[ $1 == *$'\n'* ]]; then return 1; fi
  IFS=$'\t' read -r -a f <<<"$1"
  ((${#f[@]} == 8)) &&
    [[ ${f[0]} =~ ^[01]$ && ${f[1]} =~ ^[01]$ && ${f[6]} =~ ^[0-9]+$ ]] &&
    [[ ${f[3]} =~ ^(ON|OFF|CONNECTING|-)$ && ${f[4]} =~ ^(ON|OFF|-)$ ]] &&
    [[ ${f[2]} == - || ${f[2]} == '?' || ${f[2]} =~ $NODE_RE ]]
}

# ---------------------------------------------------------------- MySQL snapshot

# A source host must be the pod's headless-Service name, not merely start with the pod name.
is_pod_fqdn() {
  local host=$1 base="$2$MYSQL_FQDN_SUFFIX"
  [[ $host == "$base" || $host == "$base.svc" || $host == "$base.svc.cluster.local" ]]
}

# S_DT, S_LAG and S_ORCN (the record count) are keyed by host:port, the key orchestrator uses.
declare -A S_DT=() S_LAG=() S_ORCN=() NODE_SCHED=()

snap_read() {
  local label=$1
  shift
  READ_LABEL=$label read_cmd "$SNAP_BOUND" "$@"
  if [[ $READ_RESULT == ok ]]; then return 0; fi
  if ((READ_CUT)); then S_CUT=1; fi
  if [[ $READ_RESULT == deadline ]]; then S_STATUS=deadline; else S_STATUS=cannot-read; fi
  S_WHY="cannot read $label"
  return 1
}

snap_fail() { # REASON: the snapshot is not valid (term 1)
  S_STATUS=cannot-read
  S_WHY=$1
  return 1
}

# snap_pods: empty values print as "-", because IFS=tab collapses empty fields.
snap_pods() {
  local lines comp name node ip ready live running phase
  # shellcheck disable=SC2016 # a jq program, not shell
  if ! lines=$(unlocked jq -r '[.items[] | select(.metadata.labels["app.kubernetes.io/instance"] == "main-mysql")]
    | sort_by(.metadata.name) | .[]
    | [(.metadata.labels["app.kubernetes.io/component"] // "-"), .metadata.name,
       (if (.spec.nodeName // "") == "" then "-" else .spec.nodeName end),
       (if (.status.podIP // "") == "" then "-" else .status.podIP end),
       (if any(.status.conditions[]?; .type == "Ready" and .status == "True") then "ready" else "not-ready" end),
       (if .metadata.deletionTimestamp == null then "live" else "deleting" end),
       (if any(.status.containerStatuses[]?; .name == "mysql" and .state.running != null) then "running" else "not-running" end),
       (.status.phase // "-")] | @tsv' 2>/dev/null <<<"$READ_OUT"); then
    snap_fail "cannot parse the pod list"
    return 1
  fi
  while IFS=$'\t' read -r comp name node ip ready live running phase; do
    case $comp in
    database)
      if [[ ! $name =~ $MYSQL_POD_RE ]]; then snap_fail "unexpected MySQL pod name '$name'" || return 1; fi
      if [[ $ip != - && ! $ip =~ $IPV4_RE ]]; then snap_fail "$name has the pod IP '$ip'" || return 1; fi
      S_NAME+=("$name")
      S_NODE+=("$node")
      S_IP+=("$ip")
      S_READY+=("$ready")
      if [[ $node == - ]]; then
        S_BADWHY+=("its spec.nodeName is empty")
      elif [[ $running != running ]]; then
        S_BADWHY+=("its mysql container is not running")
      else
        S_BADWHY+=("")
      fi
      ;;
    proxy)
      if [[ ! $name =~ $HAP_POD_RE ]]; then snap_fail "unexpected HAProxy pod name '$name'" || return 1; fi
      if [[ $node == - ]]; then snap_fail "the HAProxy pod $name runs on no node" || return 1; fi
      S_HAP+=("$name")
      S_HAPNODE+=("$node")
      ;;
    orchestrator)
      if [[ -z $S_ORC && $name =~ $ORC_POD_RE && $node != - && $node != "$WORKER" && $ready == ready &&
        $live == live && $phase == Running ]]; then
        S_ORC=$name
        S_ORCNODE=$node
      fi
      ;;
    esac
  done <<<"$lines"
  if ((${#S_NAME[@]} != 2)); then snap_fail "found ${#S_NAME[@]} MySQL pods, want 2" || return 1; fi
  if ((${#S_HAP[@]} != 2)); then snap_fail "found ${#S_HAP[@]} HAProxy pods, want 2" || return 1; fi
  if [[ ${S_NAME[0]} == "${S_NAME[1]}" ]]; then snap_fail "the pod list names the MySQL pod ${S_NAME[0]} twice" || return 1; fi
  if [[ ${S_HAP[0]} == "${S_HAP[1]}" ]]; then snap_fail "the pod list names the HAProxy pod ${S_HAP[0]} twice" || return 1; fi
  if [[ -z $S_ORC ]]; then
    snap_fail "no Running and Ready orchestrator pod runs on a node other than '${WORKER}'" || return 1
  fi
}

snap_nodes() {
  local lines name state n
  # shellcheck disable=SC2016 # a jq program, not shell
  if ! lines=$(unlocked jq -r '.items[] | [.metadata.name,
      (if .spec.unschedulable == true then "cordoned" else "schedulable" end)] | @tsv' 2>/dev/null <<<"$READ_OUT"); then
    snap_fail "cannot parse the node list"
    return 1
  fi
  while IFS=$'\t' read -r name state; do
    if [[ -n $name ]]; then NODE_SCHED["$name"]=$state; fi
  done <<<"$lines"
  for n in "${S_NODE[@]}" "${S_HAPNODE[@]}"; do
    if [[ $n != - && -z ${NODE_SCHED["$n"]:-} ]]; then snap_fail "node $n is not in the node list" || return 1; fi
  done
}

# http_split REPLY: HTTP_BODY is REPLY without its last line and without trailing newlines;
# HTTP_CODE is the last line, which CURL_WRAP's -w writes.
http_split() {
  HTTP_CODE=${1##*$'\n'}
  HTTP_BODY=$(printf '%s' "${1%$'\n'*}")
}

# valid_http: curl --fail exits 0 on a redirect (it follows none without -L), so the status must
# be 2xx too. API_VALIDATOR checks the body.
# shellcheck disable=SC2329
valid_http() {
  [[ $1 == *$'\n'* ]] || return 1
  http_split "$1"
  [[ $HTTP_CODE =~ ^2[0-9][0-9]$ ]] && "$API_VALIDATOR" "$HTTP_BODY"
}

orc_api() { # PATH VALIDATOR: an orchestrator API read inside the chosen orc pod
  API_VALIDATOR=$2
  snap_read "orchestrator $1 from $S_ORC" valid_http kubectl -n databases exec "$S_ORC" -c orchestrator -- bash -c "$CURL_WRAP" orc "$1" || return 1
  http_split "$READ_OUT"
  READ_OUT=$HTTP_BODY
}

snap_orc() {
  local lines host port dt lag key
  orc_api /api/raft-health valid_raft_health || return 1
  orc_api /api/raft-leader valid_raft_leader || return 1
  S_RAFT_LEADER=${READ_OUT//\"/}
  orc_api /api/raft-state valid_raft_state || return 1
  S_RAFT_STATE=${READ_OUT//\"/}
  snap_read "the orchestrator master from $S_ORC" valid_orc_master \
    kubectl -n databases exec "$S_ORC" -c orchestrator -- bash -c "$ORC_WRAP" orc -c which-cluster-master -i "$ORC_ANY_INSTANCE" || return 1
  S_MASTER=${READ_OUT%%.*}
  orc_api /api/cluster/alias/main-mysql.databases valid_orc_cluster || return 1
  # shellcheck disable=SC2016 # a jq program, not shell
  if ! lines=$(unlocked jq -r '.[] | [.Key.Hostname, (.Key.Port | tostring), (.IsDowntimed | tostring),
      (if .SecondsBehindMaster.Valid then (.SecondsBehindMaster.Int64 | tostring) else "unknown" end)] | @tsv' \
    2>/dev/null <<<"$READ_OUT"); then
    snap_fail "cannot parse the orchestrator cluster"
    return 1
  fi
  while IFS=$'\t' read -r host port dt lag; do
    if [[ -n $host ]]; then
      key=$host:$port
      S_ORCN["$key"]=$((${S_ORCN["$key"]:-0} + 1))
      S_DT["$key"]=$dt
      S_LAG["$key"]=$lag
    fi
  done <<<"$lines"
  orc_api /api/audit-recovery/alias/main-mysql.databases valid_audit_recovery || return 1
  if ! S_ACTIVE=$(unlocked jq -r 'any(.[]; .IsActive == true
      and .AnalysisEntry.ClusterDetails.ClusterAlias == "main-mysql.databases")' 2>/dev/null <<<"$READ_OUT"); then
    snap_fail "cannot parse the orchestrator recoveries"
    return 1
  fi
  orc_api /api/blocked-recoveries valid_blocked_recoveries || return 1
  # shellcheck disable=SC2016 # a jq program, not shell
  if ! S_BLOCKED=$(unlocked jq -r --arg re '\Amain-mysql-mysql-[0-9]+\.main-mysql-mysql\.databases:[0-9]+\z' \
    'any(.[]; .ClusterName | test($re))' 2>/dev/null <<<"$READ_OUT"); then
    snap_fail "cannot parse the blocked recoveries"
    return 1
  fi
}

# parse_hap_list: the server lines of the mysql-replicas list in READ_OUT. HL_N counts them,
# HL_NAME1 and HL_ADDR1 hold the first one's name and address, HL_LIST every name. pin.sh
# replica_servers reads field 2, the server name: the pod IP with dashes. Field 3 is the address
# HAProxy connects to.
parse_hap_list() {
  local list line
  local -a srv
  HL_N=0 HL_NAME1='' HL_ADDR1='' HL_LIST=''
  # shellcheck disable=SC2016 # an awk program, not shell
  list=$(unlocked awk '$1 == "backend" { f = ($2 == "mysql-replicas"); next } f && $1 == "server" { print $2, $3 }' <<<"$READ_OUT") || return 1
  mapfile -t srv <<<"$list"
  for line in "${srv[@]}"; do
    if [[ -z $line ]]; then continue; fi
    if ((HL_N == 0)); then
      HL_NAME1=${line%% *}
      HL_ADDR1=${line#* }
    fi
    HL_N=$((HL_N + 1))
    HL_LIST+="${HL_LIST:+ }${line%% *}"
  done
}

snap_haproxy() {
  local j
  for j in 0 1; do
    snap_read "the mysql-replicas list of ${S_HAP[j]}" valid_hap_list kubectl -n databases exec "${S_HAP[j]}" -c haproxy -- \
      sed -n '/backend mysql-replicas/,/backend mysql-x/p' /etc/haproxy/mysql/haproxy.cfg || return 1
    if ! parse_hap_list; then
      snap_fail "cannot parse the mysql-replicas list of ${S_HAP[j]}"
      return 1
    fi
    S_HAPN[j]=$HL_N
    S_HAPLIST[j]=$HL_LIST
    if ((HL_N > 0)); then
      S_HAPNAME1[j]=$HL_NAME1
      S_HAPADDR1[j]=$HL_ADDR1
    fi
  done
}

# snap_sql: the SQL state of each MySQL pod. A pod that cannot answer keeps its reason in
# S_BADWHY, so the catch-up loop can tell a starting replica from a failed snapshot.
snap_sql() {
  local i
  for i in 0 1; do
    if [[ -n ${S_BADWHY[i]} ]]; then continue; fi
    READ_LABEL="the SQL state of ${S_NAME[i]}" read_cmd "$SNAP_BOUND" valid_sql_row \
      kubectl -n databases exec "${S_NAME[i]}" -c mysql -- \
      bash -c "$IN_POD" in-pod "$MYSQL_PW_FILE" -uroot -N -B -e "$STATE_SQL"
    if ((READ_CUT)); then
      S_CUT=1
      S_STATUS=cannot-read
      S_WHY="the step bound cut the SQL read of ${S_NAME[i]}"
      return 1
    fi
    case $READ_RESULT in
    ok)
      IFS=$'\t' read -r "S_RO[i]" "S_SRO[i]" "S_SRC[i]" "S_IO[i]" "S_APP[i]" _ "S_NCH[i]" _ <<<"$READ_OUT"
      S_SQL[i]=1
      ;;
    deadline)
      S_STATUS=deadline
      S_WHY="cannot read the SQL state of ${S_NAME[i]}"
      return 1
      ;;
    *) S_BADWHY[i]="its SQL read failed" ;;
    esac
  done
}

# read_snapshot BOUND: one full snapshot; BOUND is the step bound ('' for none). Sets S_STATUS:
# ok; partial (exactly one MySQL pod, S_BAD, could not be read); cannot-read; or deadline.
# S_CUT is 1 if BOUND cut a read, whatever S_STATUS says.
read_snapshot() {
  local i bad=()
  SNAP_BOUND=$1
  S_STATUS=ok S_WHY='' S_BAD=-1 S_CUT=0 S_ORC='' S_ORCNODE='' S_RAFT_LEADER='' S_RAFT_STATE=''
  S_MASTER='' S_ACTIVE='' S_BLOCKED=''
  S_NAME=() S_NODE=() S_IP=() S_READY=() S_BADWHY=() S_HAP=() S_HAPNODE=() S_HAPLIST=()
  S_HAPN=() S_HAPNAME1=() S_HAPADDR1=()
  S_SQL=(0 0) S_RO=() S_SRO=() S_SRC=() S_IO=() S_APP=() S_NCH=()
  S_DT=() S_LAG=() S_ORCN=() NODE_SCHED=()
  snap_read "the pod list" valid_snap_pods kubectl -n databases get pods -o json || return 0
  snap_pods || return 0
  snap_read "the node list" valid_node_list kubectl get nodes -o json || return 0
  snap_nodes || return 0
  snap_orc || return 0
  snap_haproxy || return 0
  snap_sql || return 0
  for i in 0 1; do
    if [[ -n ${S_BADWHY[i]} ]]; then bad+=("$i"); fi
  done
  case ${#bad[@]} in
  0) ;;
  1)
    S_STATUS=partial
    S_BAD=${bad[0]}
    S_WHY="${S_NAME[S_BAD]}: ${S_BADWHY[S_BAD]}"
    ;;
  *) snap_fail "${S_NAME[0]}: ${S_BADWHY[0]}; ${S_NAME[1]}: ${S_BADWHY[1]}" || true ;;
  esac
}

# ---------------------------------------------------------------- MySQL predicate terms

set_term() { # TERM CODE DETAIL
  E_TERM=$1
  E_CODE=$2
  E_DETAIL=$3
}

join_comma() {
  local IFS=,
  printf '%s' "$*"
}

term_haproxy() { # REPLICA-INDEX (term 3)
  local want=${S_IP[$1]//./-} j
  local addr=$want$HAP_ADDR_SUFFIX
  for j in 0 1; do
    if [[ $want == - || ${S_HAPN[j]} != 1 || ${S_HAPNAME1[j]:-} != "$want" || ${S_HAPADDR1[j]:-} != "$addr" ]]; then
      set_term 3 bad-start-state "${S_HAP[j]} mysql-replicas lists ${S_HAPN[j]} server(s) '${S_HAPLIST[j]}', first at '${S_HAPADDR1[j]:-}'; want one server '$want' at '$addr' (${S_NAME[$1]})"
      return 1
    fi
  done
}

# term_writer_alone WRITER-INDEX (term 2): any source but '-' fails. An IP, '?' or a named
# channel cannot be matched to a pod, so the script cannot rule out circular replication.
term_writer_alone() {
  local w=$1
  if [[ ${S_NCH[w]} != 0 ]]; then
    set_term 2 bad-start-state "the writer ${S_NAME[w]} has ${S_NCH[w]} named replication channel(s)"
    return 1
  fi
  if [[ ${S_SRC[w]} != - ]]; then
    set_term 2 bad-start-state "the writer ${S_NAME[w]} replicates from '${S_SRC[w]}'"
    return 1
  fi
}

# orc_record INDEX: the key of pod INDEX's orchestrator record, port 3306 as orchestrator lists it.
orc_record() { printf '%s' "${S_NAME[$1]}$MYSQL_FQDN_SUFFIX:3306"; }

term_recovery() { # (term 4)
  if [[ $S_ACTIVE != false ]]; then
    set_term 4 recovery-in-progress "orchestrator has an active recovery for main-mysql.databases"
    return 1
  fi
  if [[ $S_BLOCKED != false ]]; then
    set_term 4 recovery-in-progress "orchestrator has a blocked recovery for this cluster"
    return 1
  fi
}

term_nodes() { # NODE... (term 6): every node named is schedulable
  local n
  for n in "$@"; do
    if [[ ${NODE_SCHED["$n"]:-} != schedulable ]]; then
      set_term 6 node-cordoned "node $n is cordoned"
      return 1
    fi
  done
}

# eval_partial: term 3 waits, because a Pending pod has no IP, so no HAProxy list can name it
# until it starts.
eval_partial() {
  local mode=$1 w=$((1 - S_BAD)) r=$S_BAD key
  if [[ $mode != move ]] || ((E_W != w)) || [[ $S_MASTER != "${S_NAME[w]}" || ${S_NODE[w]} != "$WORKER" ]]; then
    set_term 1 cannot-read "$S_WHY"
    return 0
  fi
  E_R=$r
  key=$(orc_record "$r")
  if [[ ${S_ORCN["$key"]:-0} != 1 ]]; then
    set_term 1 cannot-read "orchestrator lists ${S_ORCN["$key"]:-0} records for the replica $key, want 1"
    return 0
  fi
  E_LAG=${S_LAG["$key"]}
  term_writer_alone "$w" || return 0
  term_recovery || return 0
  term_nodes "${S_HAPNODE[@]}" || return 0
  E_WAIT=1
  E_PARTS=starting
  set_term 7 replica-unhealthy "the replica is starting: $S_WHY"
}

# eval_terms MODE: the predicate table on the last snapshot, in table order. MODE is move, check
# or report (terms 1-4 only). Sets E_CODE (ok, no-op, or the failed term's reason code), E_TERM,
# E_DETAIL, E_W and E_R (pod indexes, -1 if unknown), E_WAIT (1 if the catch-up loop may wait),
# E_PARTS (term 7's failed parts) and E_LAG.
eval_terms() {
  local mode=$1 n w r dt key
  local -a parts=()
  E_CODE='' E_TERM='' E_DETAIL='' E_W=-1 E_R=-1 E_WAIT=0 E_PARTS='' E_LAG=unknown
  snap_writer
  n=$SW_N
  w=$SW_I
  if ((n == 1)); then
    E_W=$w
    E_R=$((1 - w))
  fi
  case $S_STATUS in
  ok) ;;
  partial)
    eval_partial "$mode"
    return 0
    ;;
  *)
    set_term 1 cannot-read "$S_WHY"
    return 0
    ;;
  esac
  if ((n == 1)); then
    key=$(orc_record "$E_R")
    if [[ ${S_ORCN["$key"]:-0} != 1 ]]; then
      set_term 1 cannot-read "orchestrator lists ${S_ORCN["$key"]:-0} records for the replica $key, want 1"
      return 0
    fi
    E_LAG=${S_LAG["$key"]}
    dt=${S_DT["$key"]}
  fi
  if ((n == 0)); then
    set_term 2 bad-start-state "neither MySQL server is writable"
    return 0
  fi
  if ((n == 2)); then
    set_term 2 bad-start-state "both MySQL servers are writable"
    return 0
  fi
  r=$E_R
  if [[ ${S_RO[r]} != 1 || ${S_SRO[r]} != 1 ]]; then
    set_term 2 bad-start-state "the replica ${S_NAME[r]} has read_only=${S_RO[r]} super_read_only=${S_SRO[r]}"
    return 0
  fi
  if [[ $S_MASTER != "${S_NAME[w]}" ]]; then
    set_term 2 bad-start-state "orchestrator names $S_MASTER as master, but ${S_NAME[w]} is the writable server"
    return 0
  fi
  term_writer_alone "$w" || return 0
  term_haproxy "$r" || return 0
  term_recovery || return 0
  if [[ $mode == report ]]; then
    set_term 4 ok "terms 1-4 hold"
    return 0
  fi
  if [[ ${S_NODE[w]} != "$WORKER" ]]; then
    set_term 5 no-op "the writer ${S_NAME[w]} runs on ${S_NODE[w]}, not on $WORKER"
    return 0
  fi
  if [[ $mode == check ]]; then
    set_term 5 primary-on-worker "the writer ${S_NAME[w]} runs on $WORKER"
    return 0
  fi
  # The move sets a downtime of its own, which would overwrite one that a person set.
  key=$(orc_record "$w")
  if [[ ${S_ORCN["$key"]:-0} != 1 ]]; then
    set_term 5 cannot-read "orchestrator lists ${S_ORCN["$key"]:-0} records for the writer $key, want 1"
    return 0
  fi
  if [[ ${S_DT["$key"]} != false ]]; then
    set_term 5 bad-start-state "the writer ${S_NAME[w]} is downtimed in orchestrator"
    return 0
  fi
  term_nodes "${S_HAPNODE[@]}" "${S_NODE[r]}" || return 0
  if [[ ${S_IO[r]} != ON ]]; then parts+=("IO=${S_IO[r]}"); fi
  if [[ ${S_APP[r]} != ON ]]; then parts+=("SQL=${S_APP[r]}"); fi
  if ! is_pod_fqdn "${S_SRC[r]}" "${S_NAME[w]}"; then parts+=("source=${S_SRC[r]}"); fi
  if [[ ${S_READY[r]} != ready ]]; then parts+=("Ready=false"); fi
  if [[ $dt != false ]]; then parts+=("IsDowntimed=$dt"); fi
  if [[ ${S_NODE[r]} == "${S_NODE[w]}" ]]; then parts+=("node=${S_NODE[r]}"); fi
  if ((${#parts[@]} > 0)); then
    E_WAIT=1
    E_PARTS=$(join_comma "${parts[@]}")
    set_term 7 replica-unhealthy "the replica ${S_NAME[r]} is not healthy: $E_PARTS"
    return 0
  fi
  if [[ $E_LAG != 0 ]]; then
    E_WAIT=1
    set_term 8 replica-unhealthy "the replica ${S_NAME[r]} lags: ${E_LAG}s"
    return 0
  fi
  set_term 8 ok "terms 1-8 hold"
}

# snap_writer: SW_N counts the SQL rows read that show a writable server; SW_I is the pod index of
# the last one.
snap_writer() {
  local i
  SW_N=0
  SW_I=-1
  for i in 0 1; do
    if [[ ${S_SQL[i]:-0} == 1 && ${S_RO[i]} == 0 && ${S_SRO[i]} == 0 ]]; then
      SW_I=$i
      SW_N=$((SW_N + 1))
    fi
  done
}

writer_name() {
  snap_writer
  if ((SW_N == 1)); then printf '%s' "${S_NAME[SW_I]}"; fi
}

state_lines() {
  local i j fq dt lag
  STATE_LINES=()
  for i in "${!S_NAME[@]}"; do
    fq=$(orc_record "$i")
    dt='?'
    lag='?'
    if [[ ${S_ORCN["$fq"]:-0} == 1 ]]; then
      dt=${S_DT["$fq"]}
      lag=${S_LAG["$fq"]}
    fi
    STATE_LINES+=("mysql pod=${S_NAME[i]} node=${S_NODE[i]} ip=${S_IP[i]} ${S_READY[i]} read_only=${S_RO[i]:-?} super_read_only=${S_SRO[i]:-?} source=${S_SRC[i]:-?} io=${S_IO[i]:-?} sql=${S_APP[i]:-?} downtimed=$dt lag=$lag")
  done
  STATE_LINES+=("mysql orchestrator pod=${S_ORC:-?} node=${S_ORCNODE:-?} raft_state=${S_RAFT_STATE:-?} raft_leader=${S_RAFT_LEADER:-?} master=${S_MASTER:-?} active_recovery=${S_ACTIVE:-?} blocked_recovery=${S_BLOCKED:-?}")
  for j in "${!S_HAP[@]}"; do
    STATE_LINES+=("mysql haproxy pod=${S_HAP[j]} node=${S_HAPNODE[j]} mysql-replicas=${S_HAPLIST[j]:-?}")
  done
}

log_state() { # STEP
  local line
  state_lines
  for line in "${STATE_LINES[@]}"; do log_note "$1" "state: $line"; done
  log_note "$1" "state: postgres not read here: pg-ready, pg-check and pg-wait log its state"
}

# mysql_catchup: snapshot, terms, and the catch-up loop (Task 1 step 5.2). Returns only if every
# term holds and the writer runs on <worker>; every other outcome ends the call.
mysql_catchup() {
  local started bound limit poll=1 left left_us last_code='' last_detail='' last_from='' from
  started=$(epoch)
  bound=$((started + DBSW_CATCHUP_WAIT))
  log_note catchup "catch-up bound_at=$bound"
  # The first snapshot is not a wait, so only the overall deadline bounds it.
  read_snapshot ''
  while true; do
    if [[ $S_STATUS == deadline ]]; then
      from=$(writer_name)
      finish skip deadline catchup "$S_WHY: the overall deadline passed" 10 "${from:-$last_from}"
    fi
    if ((S_CUT)); then
      finish skip "$last_code" catchup "the catch-up bound of ${DBSW_CATCHUP_WAIT}s ended during poll $poll ($S_WHY); last snapshot: $last_detail" 10 "$last_from"
    fi
    eval_terms move
    case $E_CODE in
    ok)
      log_note catchup "terms 1-8 hold after $(($(epoch) - started))s and $poll snapshot(s)"
      return 0
      ;;
    no-op) finish no-op no-op catchup "$E_DETAIL" 0 "$(writer_name)" ;;
    esac
    if ((! E_WAIT)); then
      finish skip "$E_CODE" catchup "term $E_TERM: $E_DETAIL" 10 "$(writer_name)"
    fi
    last_code=$E_CODE
    last_detail="term $E_TERM: $E_DETAIL"
    last_from=$(writer_name)
    left=$((bound - $(epoch)))
    log_step catchup wait "poll $poll: term $E_TERM failed, part=${E_PARTS:-lag} lag=$E_LAG; ${left}s of ${DBSW_CATCHUP_WAIT}s left: $E_DETAIL"
    limit=$bound
    if ((DBSW_DEADLINE_AT < limit)); then limit=$DBSW_DEADLINE_AT; fi
    left_us=$(usec_left "$limit")
    if ((left_us > POLL_US)); then left_us=$POLL_US; fi
    if ((left_us > 0)); then nolock sleep "$(fmt_usec "$left_us")"; fi
    if (($(epoch) >= DBSW_DEADLINE_AT)); then
      finish skip deadline catchup "the overall deadline passed during the catch-up wait; last snapshot: $last_detail" 10 "$last_from"
    fi
    if (($(epoch) >= bound)); then
      finish skip "$last_code" catchup "the catch-up bound of ${DBSW_CATCHUP_WAIT}s ended; last snapshot: $last_detail" 10 "$last_from"
    fi
    poll=$((poll + 1))
    read_snapshot "$bound"
  done
}

# ---------------------------------------------------------------- the move (Task 1 steps 5.4-5.14)

# The Percona operator downtimes the old primary with this reason during its own switchovers, and
# reports no missing primary while it is set.
readonly DOWNTIME_REASON=graceful-switchover
# The downtime outlasts the takeover's bound by this much: a takeover that outlives our client
# waits up to 120 s for the replica (the operator's ReasonableMaintenanceReplicationLagSeconds)
# and then sets its own downtime.
readonly DOWNTIME_EXTRA=180
# A GTID set, tags included, on one line. The old primary's set goes into SQL text.
readonly GTID_SET_RE='^[0-9a-f]{8}(-[0-9a-f]{4}){3}-[0-9a-f]{12}:[0-9A-Za-z_:,-]+$'
readonly TAKEOVER_RE='^(main-mysql-mysql-[0-9]+)\.main-mysql-mysql\.databases:3306$'
# The pods and the orc pod of the last snapshot. The steps after the marker read into P_* and
# HP_*, never into the snapshot's S_* arrays, so these stay as the takeover found them.
MV_OLD='' MV_NEW='' MV_OLD_IP='' MV_NEW_IP='' MV_W=-1 MV_R=-1 MV_ORC='' MV_STARTED=0
MV_FROM='' MV_TO='' MV_REASON='' RESULTS_FILE=''
MV_HAP=()
MV_DELETED=()
P_RO=() P_SRO=() P_SRC=() P_IO=() P_APP=() P_GTID=() HP_LIST=()
# MOVE_GUARDED is 1 from the moment move_marker sets the TERM, INT and HUP traps: from there,
# finish is the only planned exit, and any other exit goes through guard_exit.
MOVE_GUARDED=0
# The step the move is in, for the guard's line.
MV_STEP=move-marker
# The guard's phase: pre-moved from the traps on, rollback right before the step-5.6 rollback's rm,
# post-moved once the step-5.11 append has succeeded, cleaned once every other run's marker is
# gone. The script saves MV_MOVED_LINE after the moved append succeeds; the guard reads it only
# in cleaned, which comes later.
MV_PHASE='' MV_MOVED_LINE=''
PUB_DONE_AFTER=0 PUB_LISTED=0 PUB_OK=0 PUB_OWN=0 MB_UNSURE=''
MS_STATE=unknown
declare -A HP_UID=() HP_READY=() HP_LIVE=() HP_IP=()

# marker_state PATH: sets MS_STATE to present, absent or unknown. Only the word perl prints after
# its lstat counts, so a failed fork, a failed redirection or a killed perl is unknown, and every
# caller treats unknown as present. unlocked is the substitution's first command: a nested shell
# that waits for perl would keep the lock and the caller's stdout open.
marker_state() {
  local out
  # shellcheck disable=SC2016 # Perl code
  out=$(unlocked perl -e 'if (lstat $ARGV[0]) { print "present" } elsif ($!{ENOENT}) { print "absent" } else { exit 2 }' "$1" 2>/dev/null) || out=''
  case $out in
  present | absent) MS_STATE=$out ;;
  *) MS_STATE=unknown ;;
  esac
}

# guard_exit REASON: every exit after the guard is armed other than finish. The line comes from
# the recorded row-5 line, else from the phase and a probe of this run's marker; only the stop rows
# append. Only cleaned with this run's marker absent gives moved: in post-moved another run's
# marker may stay. The line goes to the caller before the missing publication, so a failure in
# the publication cannot leave the caller without it; a SIGPIPE at the print ends the call there.
guard_exit() {
  local line status=20 append=1 pub=0
  PLANNED_EXIT=1
  if [[ -n $RECORDED_LINE ]]; then
    line=$RECORDED_LINE status=$RECORDED_STATUS append=0
    log_step "$MV_STEP" stop "$RECORDED_LOG; $1" || true
    if ((! RECORDED_APPEND_STARTED)); then
      RESULT_TEXT=$RECORDED_LINE
      append_result || true
    fi
  else
    MS_STATE=unknown
    marker_state "$DBSW_STATE_DIR/db-switchover-stop/$NM_RUN_ID" || true
    if [[ $MS_STATE == absent && $MV_PHASE == cleaned ]]; then
      log_step "$MV_STEP" move "moved: this run's marker is gone; $1" || true
      RESULT_TEXT=$MV_MOVED_LINE status=0 append=0
    elif [[ $MS_STATE == absent && $MV_PHASE == rollback ]]; then
      log_step "$MV_STEP" skip "metric-unpublished: this run's marker is gone; $1" || true
      result_text skip metric-unpublished move-metric "$MV_ROLLBACK_REASON" "$MV_OLD" "" || true
      status=10 append=0
    elif [[ $MS_STATE == absent && $MV_PHASE == pre-moved ]]; then
      log_step "$MV_STEP" stop "marker-unpersisted: the stop marker of run $NM_RUN_ID is absent: $1" || true
      result_text stop marker-unpersisted "$MV_STEP" "the stop marker of run $NM_RUN_ID is absent: $1" "$MV_FROM" "$MV_TO" || true
      status=21
    else
      log_step "$MV_STEP" stop "unplanned-exit: $1" || true
      result_text stop unplanned-exit "$MV_STEP" "$1" "$MV_FROM" "$MV_TO" || true
    fi
    line=$RESULT_TEXT
  fi
  if ((append)); then append_result || true; fi
  # The publication follows the line chosen, even if the print returns an error: the marker is
  # gone either way. If SIGPIPE ends the call at the print, the publication does not run.
  if ((status == 0 || status == 10)) && ((! PUB_DONE_AFTER)); then pub=1; fi
  if ! printf '%s\n' "$line" 1>&"$RESULT_FD" 2>/dev/null; then status=1; fi
  if ((pub)); then publish_metric || true; fi
  if [[ -n $WORK_DIR ]]; then nolock rm -rf "$WORK_DIR" 2>/dev/null || true; fi
  exit "$status"
}

# The handlers only record the signal. The move acts on it at named checkpoints (sig_check), each
# before a planned outcome has started, so a handler never runs a result line in the middle of a
# step.
# shellcheck disable=SC2329 # called by the TERM, INT and HUP traps
on_signal() { SIG_PENDING=${SIG_PENDING:-$1}; }

set_sig_traps() {
  trap 'on_signal TERM' TERM
  trap 'on_signal INT' INT
  trap 'on_signal HUP' HUP
}

sig_check() {
  if [[ -n $SIG_PENDING ]] && ((! PLANNED_EXIT)); then guard_exit "the call received SIG$SIG_PENDING"; fi
}

# move_stop STEP REASON: after the marker write, every failure is a stop (exit 20, postcondition).
move_stop() { finish stop postcondition "$1" "$2" 20 "$MV_FROM" "$MV_TO"; }

append_result() {
  if [[ ${1:-} == recorded ]]; then RECORDED_APPEND_STARTED=1; fi
  { printf '%s\n' "$RESULT_TEXT" >>"$RESULTS_FILE"; } 2>/dev/null
}

# finish_recorded RESULT CODE STEP REASON STATUS FROM TO: finish, after appending the same line
# to the results file. A failed append is logged and does not change the exit.
finish_recorded() {
  local appended=1
  result_text "$1" "$2" "$3" "$4" "$6" "$7"
  RECORDED_LINE=$RESULT_TEXT RECORDED_STATUS=$5 RECORDED_LOG="$2: $4"
  append_result recorded || appended=0
  if ((! appended)); then log_note "$3" "cannot append the stop line to $RESULTS_FILE"; fi
  finish "$@"
}

# move_pause BOUND STEP WHAT LAST: the pause between two polls of a step after the marker, as
# mysql_catchup pauses. Stops the call if the overall deadline or BOUND has passed after it.
move_pause() {
  local limit=$1 left_us
  if ((DBSW_DEADLINE_AT < limit)); then limit=$DBSW_DEADLINE_AT; fi
  left_us=$(usec_left "$limit")
  if ((left_us > POLL_US)); then left_us=$POLL_US; fi
  if ((left_us > 0)); then nolock sleep "$(fmt_usec "$left_us")"; fi
  if (($(epoch) >= DBSW_DEADLINE_AT)); then
    move_stop "$2" "the overall deadline passed during the $3 wait; last poll: $4"
  fi
  if (($(epoch) >= $1)); then move_stop "$2" "the $3 bound ended; last poll: $4"; fi
}

# move_read_status LABEL: maps the last read_cmd result to P_STATUS (ok, cannot-read, cut or
# deadline) and P_WHY; fails unless the read is ok. A read the step bound cut means the bound ended.
move_read_status() {
  if [[ $READ_RESULT == ok ]]; then return 0; fi
  if [[ $READ_RESULT == deadline ]]; then
    P_STATUS=deadline
  elif ((READ_CUT)); then
    P_STATUS='cut'
  else
    P_STATUS=cannot-read
  fi
  P_WHY="cannot read $1"
  return 1
}

# shellcheck disable=SC2329
valid_endpointslices() {
  nolock jq -e -s 'length == 1 and (.[0] | type == "object" and (.items | type) == "array"
    and all(.items[]; type == "object" and (.addressType | type) == "string"
      and (.endpoints == null or ((.endpoints | type) == "array" and all(.endpoints[]; type == "object"
        and (.addresses | type) == "array" and all(.addresses[]; type == "string")
        and (.conditions == null or (.conditions | type) == "object")
        and (.targetRef == null or ((.targetRef | type) == "object"
          and (.targetRef.name == null or (.targetRef.name | type) == "string"))))))))' \
    >/dev/null 2>&1 <<<"$1"
}

# hap_delete deletes a HAProxy pod by the UID the script read, so the UID must be a string. If a
# list names a MySQL or HAProxy pod twice, hap_pods would keep only the last entry, so the
# validator refuses the list and read_cmd retries it.
# shellcheck disable=SC2329
valid_move_pods() {
  valid_snap_pods "$1" || return 1
  nolock jq -e '[.items[] | select(.metadata.labels["app.kubernetes.io/instance"] == "main-mysql")]
    | all(.[]; (.metadata.uid | type) == "string" and .metadata.uid != "")
    and ([.[] | select(.metadata.labels["app.kubernetes.io/component"] == "proxy"
        or .metadata.labels["app.kubernetes.io/component"] == "database") | .metadata.name]
      | length == (unique | length))' >/dev/null 2>&1 <<<"$1"
}

# post_reads BOUND: the reads that postconditions 1-4 need (step 5.8 and the final check): the SQL
# row of each MySQL pod, orchestrator's master through the takeover's orc pod, and the primary
# Service's EndpointSlices. Then evaluates the postconditions in order. Sets P_STATUS (ok; wait if
# a postcondition does not hold; two-writers; or a failed read's status) and P_WHY.
post_reads() {
  local bound=$1 i pod ep
  P_STATUS=ok P_WHY=''
  for i in 0 1; do
    pod=${S_NAME[i]}
    READ_LABEL="the SQL state of $pod" read_cmd "$bound" valid_sql_row \
      kubectl -n databases exec "$pod" -c mysql -- \
      bash -c "$IN_POD" in-pod "$MYSQL_PW_FILE" -uroot -N -B -e "$STATE_SQL"
    move_read_status "the SQL state of $pod" || return 0
    IFS=$'\t' read -r "P_RO[i]" "P_SRO[i]" "P_SRC[i]" "P_IO[i]" "P_APP[i]" "P_GTID[i]" _ _ <<<"$READ_OUT"
  done
  if [[ ${P_RO[0]} == 0 && ${P_SRO[0]} == 0 && ${P_RO[1]} == 0 && ${P_SRO[1]} == 0 ]]; then
    P_STATUS=two-writers
    P_WHY="both MySQL servers are writable"
    return 0
  fi
  READ_LABEL="the orchestrator master from $MV_ORC" read_cmd "$bound" valid_orc_master \
    kubectl -n databases exec "$MV_ORC" -c orchestrator -- bash -c "$ORC_WRAP" orc -c which-cluster-master -i "$ORC_ANY_INSTANCE"
  move_read_status "the orchestrator master from $MV_ORC" || return 0
  P_MASTER=${READ_OUT%%.*}
  READ_LABEL="the EndpointSlices of main-mysql-mysql-primary" read_cmd "$bound" valid_endpointslices \
    kubectl -n databases get endpointslices -l kubernetes.io/service-name=main-mysql-mysql-primary -o json
  move_read_status "the EndpointSlices of main-mysql-mysql-primary" || return 0
  # Only IPv4 slices count, so an IPv6 slice after the dual-stack rollout changes nothing.
  # shellcheck disable=SC2016 # a jq program, not shell
  if ! ep=$(unlocked jq -r --arg ip "$MV_NEW_IP" --arg pod "$MV_NEW" '[.items[] | select(.addressType == "IPv4") | .endpoints[]?]
      | ((length == 1 and .[0].addresses == [$ip] and .[0].targetRef.name == $pod and .[0].conditions.ready == true) | tostring),
        (map("\(.targetRef.name // "-")=\(.addresses | join(","))/ready=\(.conditions.ready | tostring)") | join(" ")
          | if . == "" then "none" else . end)' 2>/dev/null <<<"$READ_OUT"); then
    P_STATUS=cannot-read
    P_WHY="cannot parse the EndpointSlices of main-mysql-mysql-primary"
    return 0
  fi
  P_ENDPOINTS=${ep#*$'\n'}
  if [[ $P_MASTER != "$MV_NEW" ]]; then
    P_STATUS='wait'
    P_WHY="postcondition 1: orchestrator names $P_MASTER as master, want $MV_NEW"
  elif [[ ${P_RO[MV_R]} != 0 || ${P_SRO[MV_R]} != 0 || ${P_RO[MV_W]} != 1 || ${P_SRO[MV_W]} != 1 ]]; then
    P_STATUS='wait'
    P_WHY="postcondition 2: $MV_NEW has read_only=${P_RO[MV_R]} super_read_only=${P_SRO[MV_R]}, $MV_OLD has read_only=${P_RO[MV_W]} super_read_only=${P_SRO[MV_W]}"
  elif [[ ${P_IO[MV_W]} != ON || ${P_APP[MV_W]} != ON ]] || ! is_pod_fqdn "${P_SRC[MV_W]}" "$MV_NEW"; then
    P_STATUS='wait'
    P_WHY="postcondition 3: $MV_OLD replicates from '${P_SRC[MV_W]}' with IO=${P_IO[MV_W]} SQL=${P_APP[MV_W]}, want $MV_NEW with IO and SQL ON"
  elif [[ ${ep%%$'\n'*} != true ]]; then
    P_STATUS='wait'
    P_WHY="postcondition 4: the IPv4 endpoints of main-mysql-mysql-primary are '$P_ENDPOINTS', want one ready $MV_NEW=$MV_NEW_IP"
  fi
}

# hap_pods BOUND: the namespace pod list. HP_UID, HP_READY and HP_LIVE hold each HAProxy pod's
# UID, Ready state and deletion state; a pod absent from a valid list has no entry (NotFound).
# HP_IP holds each MySQL pod's IP ("-" if it has none).
hap_pods() {
  local lines comp name uid ready live ip
  READ_LABEL="the pod list" read_cmd "$1" valid_move_pods kubectl -n databases get pods -o json
  move_read_status "the pod list" || return 1
  # shellcheck disable=SC2016 # a jq program, not shell
  if ! lines=$(unlocked jq -r '.items[] | select(.metadata.labels["app.kubernetes.io/instance"] == "main-mysql"
      and (.metadata.labels["app.kubernetes.io/component"] == "proxy"
        or .metadata.labels["app.kubernetes.io/component"] == "database"))
    | [.metadata.labels["app.kubernetes.io/component"], .metadata.name, .metadata.uid,
       (if any(.status.conditions[]?; .type == "Ready" and .status == "True") then "ready" else "not-ready" end),
       (if .metadata.deletionTimestamp == null then "live" else "deleting" end),
       (if (.status.podIP // "") == "" then "-" else .status.podIP end)] | @tsv' 2>/dev/null <<<"$READ_OUT"); then
    P_STATUS=cannot-read
    P_WHY="cannot parse the pod list"
    return 1
  fi
  HP_UID=() HP_READY=() HP_LIVE=() HP_IP=()
  while IFS=$'\t' read -r comp name uid ready live ip; do
    if [[ -z $name ]]; then continue; fi
    if [[ $comp == database ]]; then
      HP_IP["$name"]=$ip
      continue
    fi
    HP_UID["$name"]=$uid
    HP_READY["$name"]=$ready
    HP_LIVE["$name"]=$live
  done <<<"$lines"
}

# hap_list_ok POD BOUND: POD's mysql-replicas list names exactly the old master, in term 3's
# format. Sets P_STATUS and P_WHY if not.
hap_list_ok() {
  local want=${MV_OLD_IP//./-}
  local addr=$want$HAP_ADDR_SUFFIX
  READ_LABEL="the mysql-replicas list of $1" read_cmd "$2" valid_hap_list kubectl -n databases exec "$1" -c haproxy -- \
    sed -n '/backend mysql-replicas/,/backend mysql-x/p' /etc/haproxy/mysql/haproxy.cfg
  move_read_status "the mysql-replicas list of $1" || return 1
  if ! parse_hap_list; then
    P_STATUS=cannot-read
    P_WHY="cannot parse the mysql-replicas list of $1"
    return 1
  fi
  if ((HL_N != 1)) || [[ $HL_NAME1 != "$want" || $HL_ADDR1 != "$addr" ]]; then
    P_STATUS='wait'
    P_WHY="$1 mysql-replicas lists $HL_N server(s) '$HL_LIST', first at '$HL_ADDR1'; want one server '$want' at '$addr' ($MV_OLD)"
    return 1
  fi
}

was_deleted() { # UID
  local u
  for u in "${MV_DELETED[@]}"; do
    if [[ $u == "$1" ]]; then return 0; fi
  done
  return 1
}

# Step 5.4: an empty append proves the results file opens before anything changes.
move_record_check() {
  if ! { : >>"$RESULTS_FILE"; } 2>/dev/null; then
    finish skip record-unwritable move-record-check "cannot open $RESULTS_FILE for append" 10 "$MV_OLD"
  fi
  log_note move-record-check "$RESULTS_FILE opens for append"
}

# Step 5.5: the marker holds the state before the takeover.
move_marker() {
  local text
  state_lines
  printf -v text '%s\n' "${STATE_LINES[@]}"
  # From here a signal no longer has its default action: the handler records it, and the guard
  # covers any exit but finish. If the write fails, the planned exit 21 ends the call and the
  # signal is not acted on. If it succeeds, the first checkpoint acts on the signal.
  set_sig_traps
  MV_PHASE=pre-moved
  MOVE_GUARDED=1
  if ! write_marker "${text%$'\n'}"; then
    finish stop marker-unpersisted move-marker "cannot write the stop marker for run $NM_RUN_ID" 21 "$MV_OLD"
  fi
  sig_check
}

readonly MV_ROLLBACK_REASON="cannot publish the stop metric; nothing changed and the marker is removed"

# Step 5.6, with row 3 of "Local write failures": without a published metric the move does not
# start, and the script removes only the marker this call wrote. If the marker may stay and the
# final publication's listing is complete, that listing decides the line. If that listing does
# not show the marker, the line says so and still stops (absent). If no complete listing decides,
# the line says that the marker stays only if a check showed it (seen). If no check showed it,
# the line names the failed check (failed).
move_publish() {
  local marker="$DBSW_STATE_DIR/db-switchover-stop/$NM_RUN_ID" removed=0 seen=0 absent=0 failed=''
  if publish_metric; then
    if ((! PUB_OK)); then
      finish stop marker-unpersisted move-metric "the publication could not list the marker directory, so the stop marker of run $NM_RUN_ID is not confirmed" 21 "$MV_OLD"
    fi
    if ((! PUB_OWN)); then
      finish stop marker-unpersisted move-metric "the publication did not list the stop marker of run $NM_RUN_ID" 21 "$MV_OLD"
    fi
    sig_check
    return 0
  fi
  if ((! WM_LINKED)); then
    failed="this call did not write it"
    # The failed publication's listing is newer than write_marker's check, which found the marker.
    if ((PUB_LISTED && PUB_OK && ! PUB_OWN)); then
      failed+=", and the listing of the failed publication does not show it"
      log_note move-metric "this call did not write $marker, and the listing of the failed publication does not show it"
    else
      seen=1
      log_note move-metric "this call did not write $marker, so it stays"
    fi
  else
    MV_PHASE=rollback
    # A child killed after its unlink exits with a signal status, so the probe decides.
    if ! withlock rm -- "$marker" 2>/dev/null; then log_note move-metric "rm of $marker exited non-zero"; fi
    marker_state "$marker"
    if [[ $MS_STATE == absent ]]; then
      removed=1
      log_note move-metric "removed the stop marker $marker that this call wrote"
    elif [[ $MS_STATE == present ]]; then
      seen=1 failed="the lookup after its rm shows the marker"
      log_note move-metric "cannot remove the stop marker $marker: the lookup after its rm shows it"
    else
      failed="the lookup after its rm failed"
      log_note move-metric "cannot look up the stop marker $marker after its rm"
    fi
  fi
  if ! publish_metric after; then log_note move-metric "the publication after the rollback failed"; fi
  if ((removed)); then
    marker_back
    if ((! MB_BACK)); then finish skip metric-unpublished move-metric "$MV_ROLLBACK_REASON" 10 "$MV_OLD"; fi
    if [[ -n $MB_UNSURE ]]; then
      log_note move-metric "cannot confirm that the stop marker $marker is gone: $MB_UNSURE"
      finish stop marker-present move-metric "cannot publish the stop metric, and cannot confirm that the stop marker $marker is gone: $MB_UNSURE" 20 "$MV_OLD"
    fi
    log_note move-metric "the stop marker $marker is back $MB_HOW"
    seen=1
  elif ((PUB_LISTED && PUB_OK)); then
    seen=0
    if final_listed "$NM_RUN_ID"; then seen=1; else absent=1; fi
  fi
  if ((seen)); then
    finish stop marker-present move-metric "cannot publish the stop metric, and the stop marker $marker stays" 20 "$MV_OLD"
  fi
  if ((absent)); then
    finish stop marker-present move-metric "cannot publish the stop metric; the final listing does not show the stop marker $marker, but $failed, so the script stops" 20 "$MV_OLD"
  fi
  finish stop marker-present move-metric "cannot publish the stop metric, and cannot confirm that the stop marker $marker is gone: $failed" 20 "$MV_OLD"
}

# move_downtime LIMIT: orchestrator repairs a read-only primary within about 1 s. During a takeover
# that makes the old primary writable again, and it can commit transactions that the new primary
# never gets (openark/orchestrator#1457). Orchestrator does not repair a downtimed server. One
# attempt: a retry could overwrite a downtime that someone else set in between. The downtime only
# expires: a takeover may still run after our client gave up, and after a promotion the repair
# could make the old primary writable beside the new one.
move_downtime() {
  local limit=$1 want="$MV_OLD$MYSQL_FQDN_SUFFIX:3306" secs=$((DBSW_TAKEOVER_WAIT + DOWNTIME_EXTRA)) out err
  if (($(epoch) + 15 < limit)); then limit=$(($(epoch) + 15)); fi
  if ! ensure_work_dir || ! out=$(unlocked mktemp "$WORK_DIR/downtime.XXXXXX" 2>/dev/null) ||
    ! err=$(unlocked mktemp "$WORK_DIR/downtime.XXXXXX" 2>/dev/null); then
    move_stop takeover "cannot create a temp file; the takeover did not start"
  fi
  sig_check
  run_bounded "$limit" "$out" "$err" kubectl -n databases exec "$MV_ORC" -c orchestrator -- \
    bash -c "$ORC_WRAP" orc -c begin-downtime -i "$want" -o db-switchover -r "$DOWNTIME_REASON" -u "${secs}s"
  if ((! RUN_STARTED)); then move_stop takeover "no time left to start the takeover"; fi
  if ((RUN_RC != 0)); then
    move_stop takeover "cannot downtime $MV_OLD in orchestrator: status $RUN_RC; the takeover did not start"
  fi
  # Perl compares the raw bytes: bash would drop a NUL byte from the reply.
  # shellcheck disable=SC2016 # Perl code
  if ! nolock perl -e 'open(my $f, "<", $ARGV[0]) or exit 1; local $/; my $s = <$f>;
      exit(defined $s && $s eq "$ARGV[1]\n" ? 0 : 1)' "$out" "$want" 2>/dev/null; then
    move_stop takeover "the downtime reply does not name $want; the takeover did not start"
  fi
  log_note takeover "orchestrator will not repair $MV_OLD for ${secs}s"
}

# Step 5.7: the takeover runs once. Its reply and stderr can hold what the authenticated client
# echoes, so they go to files and never to the log; the log gets the exit status only.
move_takeover() {
  local limit started out err raw line
  MV_FROM=$MV_OLD
  limit=$(($(epoch) + DBSW_TAKEOVER_WAIT))
  if ((DBSW_DEADLINE_AT < limit)); then limit=$DBSW_DEADLINE_AT; fi
  log_note takeover "takeover bound_at=$limit"
  move_downtime "$limit"
  if ! ensure_work_dir || ! out=$(unlocked mktemp "$WORK_DIR/takeover.XXXXXX" 2>/dev/null) ||
    ! err=$(unlocked mktemp "$WORK_DIR/takeover.XXXXXX" 2>/dev/null); then
    move_stop takeover "cannot create a temp file; the takeover did not start"
  fi
  started=$(epoch)
  # Open window: a signal after this checkpoint and before run_bounded forks lets the takeover
  # start; bash cannot block a signal across a fork. The checkpoint after the reply acts on it.
  sig_check
  run_bounded "$limit" "$out" "$err" kubectl -n databases exec "$MV_ORC" -c orchestrator -- \
    bash -c "$ORC_WRAP" orc -c graceful-master-takeover-auto -i "$MV_OLD$MYSQL_FQDN_SUFFIX:3306"
  if ((! RUN_STARTED)); then move_stop takeover "no time left to start the takeover"; fi
  log_note takeover "the takeover through $MV_ORC exited with status $RUN_RC after $(($(epoch) - started))s"
  if ((RUN_RC != 0)); then move_stop takeover "the takeover failed or timed out: status $RUN_RC"; fi
  # The "." keeps the trailing newlines that $(...) would drop; a NUL byte makes the reply invalid.
  # shellcheck disable=SC2016 # Perl code
  raw=$(unlocked perl -e 'open(my $f, "<", $ARGV[0]) or exit 1; local $/; my $s = <$f>;
      $s = "" unless defined $s; exit 1 if $s =~ /\0/; print $s, "."' "$out" 2>/dev/null) || raw=''
  line=${raw%.}
  line=${line%$'\n'}
  # =~ anchors ^ and $ to the whole string, so a reply of two lines does not match.
  if [[ $line =~ $TAKEOVER_RE ]]; then MV_TO=${BASH_REMATCH[1]}; fi
  if [[ -z $MV_TO ]]; then
    move_stop takeover "the takeover exited 0, but its reply is not one line <pod>$MYSQL_FQDN_SUFFIX:3306"
  fi
  if [[ $MV_TO != "$MV_NEW" ]]; then
    move_stop takeover "the takeover reply names $MV_TO, not the replica $MV_NEW"
  fi
  sig_check
}

# Step 5.8: poll postconditions 1-4 until they hold or DBSW_ENDPOINT_WAIT ends.
move_endpoint_wait() {
  local started bound poll=0
  started=$(epoch)
  bound=$((started + DBSW_ENDPOINT_WAIT))
  log_note endpoint "endpoint bound_at=$bound"
  while true; do
    sig_check
    poll=$((poll + 1))
    post_reads "$bound"
    case $P_STATUS in
    ok)
      log_note endpoint "postconditions 1-4 hold after $(($(epoch) - started))s and $poll poll(s)"
      return 0
      ;;
    two-writers) move_stop endpoint "poll $poll: $P_WHY" ;;
    deadline) move_stop endpoint "poll $poll: $P_WHY: the overall deadline passed" ;;
    cut) move_stop endpoint "the endpoint bound of ${DBSW_ENDPOINT_WAIT}s ended during poll $poll ($P_WHY)" ;;
    esac
    log_step endpoint wait "poll $poll: $P_WHY; $((bound - $(epoch)))s of ${DBSW_ENDPOINT_WAIT}s left"
    move_pause "$bound" endpoint endpoint "$P_WHY"
  done
}

# hap_poll_end BOUND POLL WHAT: after a HAProxy poll that did not finish its wait.
hap_poll_end() {
  case $P_STATUS in
  deadline) move_stop haproxy "poll $2 $3: $P_WHY: the overall deadline passed" ;;
  cut) move_stop haproxy "the HAProxy bound of ${DBSW_HAPROXY_WAIT}s ended during poll $2 $3 ($P_WHY)" ;;
  esac
  log_step haproxy wait "poll $2 $3: $P_WHY; $(($1 - $(epoch)))s of ${DBSW_HAPROXY_WAIT}s left"
  move_pause "$1" haproxy HAProxy "$P_WHY"
}

# hap_delete POD UID BOUND (step 5.9.2): once, bound to UID, so a pod that was replaced since
# the read is not deleted (the API server answers 409).
hap_delete() {
  local opts out err limit note
  # shellcheck disable=SC2016 # a jq program, not shell
  if ! ensure_work_dir || ! opts=$(unlocked mktemp "$WORK_DIR/delete.XXXXXX" 2>/dev/null) ||
    ! out=$(unlocked mktemp "$WORK_DIR/delete.XXXXXX" 2>/dev/null) ||
    ! err=$(unlocked mktemp "$WORK_DIR/delete.XXXXXX" 2>/dev/null) ||
    ! nolock jq -n --arg uid "$2" '{kind: "DeleteOptions", apiVersion: "v1", preconditions: {uid: $uid}}' >"$opts" 2>/dev/null; then
    move_stop haproxy "cannot write the DeleteOptions for $1; nothing deleted"
  fi
  limit=$3
  if ((DBSW_DEADLINE_AT < limit)); then limit=$DBSW_DEADLINE_AT; fi
  # The same open window as before the takeover.
  sig_check
  run_bounded "$limit" "$out" "$err" kubectl delete --raw "/api/v1/namespaces/databases/pods/$1" -f "$opts"
  if ((! RUN_STARTED)); then move_stop haproxy "no time left to delete $1"; fi
  if ((RUN_RC != 0)); then
    note=$(unlocked head -c 200 "$err" 2>/dev/null) || note=''
    move_stop haproxy "the delete of $1 uid=$2 failed with status $RUN_RC: $note"
  fi
  MV_DELETED+=("$2")
  log_note haproxy "deleted $1 uid=$2"
}

# Step 5.9: each HAProxy pod in turn, in name order, within one DBSW_HAPROXY_WAIT bound.
move_haproxy() {
  local started bound j pod other uid poll t0
  started=$(epoch)
  bound=$((started + DBSW_HAPROXY_WAIT))
  log_note haproxy "haproxy bound_at=$bound"
  for j in 0 1; do
    pod=${MV_HAP[j]}
    other=${MV_HAP[1 - j]}
    t0=$(epoch)
    poll=0
    while true; do
      sig_check
      poll=$((poll + 1))
      if hap_pods "$bound"; then
        if [[ -z ${HP_UID["$other"]:-} ]]; then
          P_STATUS='wait' P_WHY="the other HAProxy pod $other is not in the pod list"
        elif [[ ${HP_READY["$other"]} != ready || ${HP_LIVE["$other"]} != live ]]; then
          P_STATUS='wait' P_WHY="the other HAProxy pod $other is ${HP_READY["$other"]} and ${HP_LIVE["$other"]}"
        elif [[ -z ${HP_UID["$pod"]:-} ]]; then
          P_STATUS='wait' P_WHY="$pod is not in the pod list"
        else
          uid=${HP_UID["$pod"]}
          break
        fi
      fi
      hap_poll_end "$bound" "$poll" "before the delete of $pod"
    done
    hap_delete "$pod" "$uid" "$bound"
    poll=0
    while true; do
      sig_check
      poll=$((poll + 1))
      if hap_pods "$bound"; then
        uid=${HP_UID["$pod"]:-}
        if [[ -z $uid ]]; then
          P_STATUS='wait' P_WHY="$pod is not in the pod list yet"
        elif was_deleted "$uid"; then
          P_STATUS='wait' P_WHY="$pod still has the deleted UID $uid"
        elif [[ ${HP_READY["$pod"]} != ready || ${HP_LIVE["$pod"]} != live ]]; then
          P_STATUS='wait' P_WHY="the new $pod uid=$uid is ${HP_READY["$pod"]} and ${HP_LIVE["$pod"]}"
        elif hap_list_ok "$pod" "$bound"; then
          break
        fi
      fi
      hap_poll_end "$bound" "$poll" "after the delete of $pod"
    done
    log_note haproxy "$pod is back with uid=$uid, Ready, and lists $MV_OLD, after $(($(epoch) - t0))s"
  done
  log_note haproxy "both HAProxy pods refreshed after $(($(epoch) - started))s"
}

# valid_gtid_diff: "-" for an empty difference, or a GTID set. An empty reply is a failed read.
# shellcheck disable=SC2329
valid_gtid_diff() { [[ $1 == - || $1 =~ $GTID_SET_RE ]]; }

# move_lost_check: postcondition 7. The old primary must hold no transaction that the new one
# lacks: if its server restarts, the operator refuses to let it rejoin. post_reads read the old
# set, and the new primary answers a query sent after that, so replication cannot cause a false
# difference.
move_lost_check() {
  local old=${P_GTID[MV_W]}
  if [[ ! $old =~ $GTID_SET_RE ]]; then
    move_stop final-check "postcondition 7 not checked: cannot read the GTID set of $MV_OLD"
  fi
  READ_LABEL="the transactions that $MV_NEW lacks" read_cmd '' valid_gtid_diff \
    kubectl -n databases exec "$MV_NEW" -c mysql -- bash -c "$IN_POD" in-pod "$MYSQL_PW_FILE" -uroot -N -B \
    -e "SELECT IFNULL(NULLIF(REPLACE(GTID_SUBTRACT('$old', @@gtid_executed), CHAR(10), ''), ''), '-')"
  if ! move_read_status "the transactions that $MV_NEW lacks"; then
    move_stop final-check "postcondition 7 not checked: $P_WHY"
  fi
  if [[ $READ_OUT != - ]]; then
    move_stop final-check "postcondition 7: $MV_OLD holds transactions that $MV_NEW lacks: $READ_OUT; do not restart $MV_OLD before they are repaired"
  fi
  log_note final-check "postcondition 7 holds: $MV_NEW has every transaction of $MV_OLD"
}

# Step 5.10: every postcondition once, on fresh reads.
move_final_check() {
  local j pod i ip
  post_reads ''
  case $P_STATUS in
  ok) ;;
  deadline) move_stop final-check "$P_WHY: the overall deadline passed" ;;
  *) move_stop final-check "$P_WHY" ;;
  esac
  move_lost_check
  if ! hap_pods ''; then move_stop final-check "$P_WHY"; fi
  # The EndpointSlice and HAProxy checks compare against the snapshot IPs, so a MySQL pod that was
  # recreated with another IP would pass them while the routes still name the old address.
  for pod in "$MV_NEW" "$MV_OLD"; do
    if [[ $pod == "$MV_NEW" ]]; then ip=$MV_NEW_IP; else ip=$MV_OLD_IP; fi
    if [[ ${HP_IP["$pod"]:-absent} != "$ip" ]]; then
      move_stop final-check "the pod IP of $pod is '${HP_IP["$pod"]:-absent}', not the snapshot IP '$ip'"
    fi
  done
  for j in 0 1; do
    pod=${MV_HAP[j]}
    if [[ -z ${HP_UID["$pod"]:-} ]]; then move_stop final-check "postcondition 5: $pod is not in the pod list"; fi
    if [[ ${HP_READY["$pod"]} != ready || ${HP_LIVE["$pod"]} != live ]] || was_deleted "${HP_UID["$pod"]}"; then
      move_stop final-check "postcondition 5: $pod uid=${HP_UID["$pod"]} is ${HP_READY["$pod"]} and ${HP_LIVE["$pod"]}; deleted UIDs: ${MV_DELETED[*]}"
    fi
  done
  for j in 0 1; do
    if ! hap_list_ok "${MV_HAP[j]}" ''; then move_stop final-check "postcondition 5: $P_WHY"; fi
    HP_LIST[j]=$HL_LIST
  done
  for i in 0 1; do
    log_note move-after "state: mysql pod=${S_NAME[i]} read_only=${P_RO[i]} super_read_only=${P_SRO[i]} source=${P_SRC[i]} io=${P_IO[i]} sql=${P_APP[i]}"
  done
  log_note move-after "state: mysql orchestrator pod=$MV_ORC master=$P_MASTER"
  log_note move-after "state: mysql primary endpoints=$P_ENDPOINTS"
  for j in 0 1; do
    pod=${MV_HAP[j]}
    log_note move-after "state: mysql haproxy pod=$pod uid=${HP_UID["$pod"]} mysql-replicas=${HP_LIST[j]}"
  done
  log_note move-after "state: postgres not read here: pg-ready, pg-check and pg-wait log its state"
}

# c_sort_names: C_SORTED is MK_NAMES in C (byte) order, so the removal order does not depend on
# directory order. An insertion sort in bash starts no process that could hold the lock.
c_sort_names() {
  local LC_ALL=C name i
  C_SORTED=()
  for name in "${MK_NAMES[@]}"; do
    i=${#C_SORTED[@]}
    while ((i > 0)) && [[ ${C_SORTED[i - 1]} > $name ]]; do
      C_SORTED[i]=${C_SORTED[i - 1]}
      i=$((i - 1))
    done
    C_SORTED[i]=$name
  done
}

# Steps 5.12-5.14: other runs' markers first and this run's marker last, so a failed removal
# leaves this run's marker in place; then one publication. If a removal fails and the final
# publication's listing is complete, that listing decides the line. If that listing shows no
# marker, the line says so and still stops (absent). If no complete listing decides, the line says
# that a stop marker stays only if a check showed one that the cleanup left (seen). If no check
# showed one, the line names the failed check (failed).
move_cleanup() {
  local dir="$DBSW_STATE_DIR/db-switchover-stop" name removed=1 seen=0 absent=0 failed=''
  list_markers
  if ((! MK_OK)); then
    log_note cleanup "cannot list $dir, so the cleanup removes no stop marker"
    removed=0 failed="the cleanup listing failed"
  elif ((! MK_OWN)); then
    log_note cleanup "the cleanup listing does not show this run's marker"
  fi
  if ((removed)); then
    c_sort_names
    for name in "${C_SORTED[@]}"; do
      if [[ $name == "$NM_RUN_ID" ]]; then continue; fi
      # A child killed after its unlink exits with a signal status, so the probe decides.
      if ! withlock rm -- "$dir/$name" 2>/dev/null; then log_note cleanup "rm of the stop marker of run $name exited non-zero"; fi
      marker_state "$dir/$name"
      if [[ $MS_STATE != absent ]]; then
        if [[ $MS_STATE == present ]]; then
          seen=1 failed="the lookup after the rm of the stop marker of run $name shows it"
          log_note cleanup "cannot remove the stop marker of run $name: the lookup after its rm shows it"
        else
          failed="the lookup of the stop marker of run $name failed"
          log_note cleanup "cannot look up the stop marker of run $name after its rm"
        fi
        # This run's marker stays if the cleanup listing showed it: the loop ends before its rm.
        if ((MK_OWN)); then
          seen=1
          log_note cleanup "the cleanup listing showed this run's marker, so this run's marker stays"
        fi
        removed=0
        break
      fi
      log_note cleanup "removed the stop marker of run $name"
    done
  fi
  if ((removed)); then
    MV_PHASE=cleaned
    sig_check
    if ! withlock rm -- "$dir/$NM_RUN_ID" 2>/dev/null; then log_note cleanup "rm of the stop marker of run $NM_RUN_ID exited non-zero"; fi
    marker_state "$dir/$NM_RUN_ID"
    if [[ $MS_STATE == absent ]]; then
      log_note cleanup "removed the stop marker of run $NM_RUN_ID"
    else
      if [[ $MS_STATE == present ]]; then
        seen=1 failed="the lookup after the rm of the stop marker of run $NM_RUN_ID shows it"
        log_note cleanup "cannot remove the stop marker of run $NM_RUN_ID: the lookup after its rm shows it"
      else
        failed="the lookup after the rm of the stop marker of run $NM_RUN_ID failed"
        log_note cleanup "cannot look up the stop marker of run $NM_RUN_ID after its rm"
      fi
      removed=0
    fi
  fi
  if ! publish_metric after; then
    log_note cleanup "the metric publication after the cleanup failed; the next start republishes"
  fi
  if ((removed)); then
    marker_back
    if ((! MB_BACK)); then finish moved moved move "$MV_REASON" 0 "$MV_FROM" "$MV_TO"; fi
    if [[ -n $MB_UNSURE ]]; then
      log_note cleanup "cannot confirm that the stop marker of run $NM_RUN_ID is gone: $MB_UNSURE"
      finish_recorded stop marker-not-removed cleanup "moved and recorded, but cannot confirm that the stop markers in $dir are gone: $MB_UNSURE" 20 "$MV_FROM" "$MV_TO"
    fi
    log_note cleanup "the stop marker of run $NM_RUN_ID is back $MB_HOW"
    seen=1
  elif ((PUB_LISTED && PUB_OK)); then
    seen=0
    if ((${#MK_NAMES[@]} > 0)); then seen=1; else absent=1; fi
  fi
  if ((seen)); then
    finish_recorded stop marker-not-removed cleanup "moved and recorded, but a stop marker stays in $dir" 20 "$MV_FROM" "$MV_TO"
  fi
  if ((absent)); then
    finish_recorded stop marker-not-removed cleanup "moved and recorded; the final listing shows no stop marker in $dir, but $failed, so the script stops" 20 "$MV_FROM" "$MV_TO"
  fi
  finish_recorded stop marker-not-removed cleanup "moved and recorded, but cannot confirm that the stop markers in $dir are gone: $failed" 20 "$MV_FROM" "$MV_TO"
}

cmd_mysql_move() {
  prune_logs
  mysql_catchup
  check_headroom
  MV_STARTED=$(epoch)
  MV_W=$E_W MV_R=$E_R
  MV_OLD=${S_NAME[E_W]} MV_NEW=${S_NAME[E_R]} MV_OLD_IP=${S_IP[E_W]} MV_NEW_IP=${S_IP[E_R]}
  MV_ORC=$S_ORC MV_HAP=("${S_HAP[@]}") MV_FROM=$MV_OLD
  RESULTS_FILE="$DBSW_LOG_DIR/results/$NM_RUN_ID.log"
  log_state move-before
  move_record_check
  MV_STEP=move-marker
  move_marker
  MV_STEP=move-metric
  move_publish
  MV_STEP=takeover
  move_takeover
  MV_STEP=endpoint
  move_endpoint_wait
  MV_STEP=haproxy
  move_haproxy
  MV_STEP=final-check
  sig_check
  move_final_check
  MV_STEP=move-record
  # Step 5.11: the moved line goes to the results file first, then to stdout unchanged.
  MV_REASON="moved the MySQL primary from $MV_FROM to $MV_TO in $(($(epoch) - MV_STARTED))s"
  sig_check
  result_text moved moved move "$MV_REASON" "$MV_FROM" "$MV_TO"
  if ! append_result; then
    finish stop record-failed move-record "moved, but cannot append the result line to $RESULTS_FILE" 20 "$MV_FROM" "$MV_TO"
  fi
  MV_MOVED_LINE=$RESULT_TEXT
  MV_PHASE=post-moved
  log_note move-record "appended the result line to $RESULTS_FILE"
  MV_STEP=cleanup
  move_cleanup
}

# ---------------------------------------------------------------- Postgres (Task 2)

# The test harness keeps its own copy of this query; the fake psql answers only that text.
readonly PG_REPL_SQL='select application_name, state from pg_stat_replication'
readonly PG_HEALTHY_PHASE='Cluster in healthy state'
# jq: "name<TAB>node" for each CNPG instance pod (not the pooler), "-" for an empty node, because
# IFS=tab collapses empty fields.
readonly PG_INSTANCES='.items[]
  | select(.metadata.labels["cnpg.io/cluster"] == "main-postgres"
      and .metadata.labels["cnpg.io/podRole"] == "instance")
  | [.metadata.name, ((.spec.nodeName // "") | if . == "" then "-" else . end)] | @tsv'

# The fields pg_snapshot parses need their types, so a malformed reply goes through read_cmd's
# retries. Each field may be absent: the terms then fail on its empty value.
# Each healthy entry must be an instance pod name. \A and \z, not PG_POD_RE: in jq, $ also matches
# before a final newline.
# shellcheck disable=SC2329 # read_cmd calls it by name
valid_pg_cluster() {
  # shellcheck disable=SC2016 # a jq program, not shell
  nolock jq -e -s 'length == 1 and (.[0] | type == "object" and (.status | type) == "object"
    and (.status | (.phase == null or (.phase | type) == "string")
      and (.currentPrimary == null or (.currentPrimary | type) == "string")
      and (.targetPrimary == null or (.targetPrimary | type) == "string")
      and (.readyInstances == null or (.readyInstances | type) == "number")
      and (.instancesStatus == null or ((.instancesStatus | type) == "object"
        and all(.instancesStatus[]; type == "array" and all(.[]; type == "string"))))
      and all((.instancesStatus.healthy // [])[]; test($re))))' --arg re '\Amain-postgres-[0-9]+\z' \
    >/dev/null 2>&1 <<<"$1"
}

# Zero rows is a valid reply (no replica connected), not a failed read. Each line must be
# "application_name|state"; term 3 judges the name, so only a "|" inside it fails the read.
# shellcheck disable=SC2329 # read_cmd calls it by name
valid_pg_repl() {
  local line
  if [[ -z $1 ]]; then return 0; fi
  while IFS= read -r line; do
    if [[ ! $line =~ ^[^|]*\|[a-z]+$ ]]; then return 1; fi
  done <<<"$1"
}

pg_read() { # LABEL VALIDATOR CMD...
  local label=$1
  shift
  READ_LABEL=$label read_cmd "$PG_BOUND" "$@"
  if [[ $READ_RESULT == ok ]]; then return 0; fi
  if ((READ_CUT)); then PG_CUT=1; fi
  if [[ $READ_RESULT == deadline ]]; then PG_STATUS=deadline; else PG_STATUS=cannot-read; fi
  PG_WHY="cannot read $label"
  return 1
}

pg_fail() { # REASON
  PG_STATUS=cannot-read
  PG_WHY=$1
  return 1
}

pg_index() { # POD: its index in PG_NAME, or -1
  local i
  for i in "${!PG_NAME[@]}"; do
    if [[ ${PG_NAME[i]} == "$1" ]]; then
      printf '%s' "$i"
      return 0
    fi
  done
  printf '%s' -1
}

# pg_primary: currentPrimary at the last snapshot, if it read one; the from= of most results.
pg_primary() {
  if [[ $PG_CUR =~ $PG_POD_RE ]]; then printf '%s' "$PG_CUR"; fi
}

# pg_snapshot BOUND_AT: one snapshot into the PG_* values. PG_STATUS is ok, cannot-read or
# deadline; PG_CUT is 1 if BOUND_AT cut a read. The replication read runs only if term 2 holds:
# mid-switchover the exec would fail, and a cannot-read would hide the replica-unhealthy.
# PG_BEFORE_CHECK=1 makes the first pod list with exactly two instance pods end the call if
# --before names neither, before any further read.
pg_snapshot() {
  local out name node i
  PG_BOUND=$1 PG_STATUS=ok PG_WHY='' PG_CUT=0 PG_NAME=() PG_NODE=() PG_PHASE='' PG_CUR=''
  PG_TGT='' PG_READY='' PG_HEALTHY='' PG_REPL=() PG_CLUSTER_READ=0 PG_REPL_READ=0 PG_WANT=''
  pg_read "the pod list" valid_pod_list kubectl -n databases get pods -o json || return 0
  if ! out=$(unlocked jq -r "$PG_INSTANCES" 2>/dev/null <<<"$READ_OUT"); then
    pg_fail "cannot parse the pod list" || return 0
  fi
  while IFS=$'\t' read -r name node; do
    if [[ -z $name ]]; then continue; fi
    if [[ ! $name =~ $PG_POD_RE ]]; then pg_fail "an instance pod name does not match $PG_POD_RE" || return 0; fi
    if [[ $(pg_index "$name") != -1 ]]; then pg_fail "the pod list names $name twice" || return 0; fi
    PG_NAME+=("$name")
    PG_NODE+=("$node")
  done <<<"$out"
  if ((PG_BEFORE_CHECK && ${#PG_NAME[@]} == 2)); then
    PG_BEFORE_CHECK=0
    if [[ $(pg_index "$BEFORE") == -1 ]]; then
      finish skip cannot-read wait "--before $BEFORE is not one of the instance pods ${PG_NAME[*]}" 10
    fi
  fi
  # Term 1 already fails: pg_eval says so without further reads.
  if ((${#PG_NAME[@]} != 2)) || [[ " ${PG_NODE[*]} " == *" - "* ]]; then return 0; fi
  # One sort per snapshot: if pg_eval sorted the names again, a successful retry could hide this failure.
  # jq sorts both lists by code point; sort(1) would follow the locale.
  # shellcheck disable=SC2016 # a jq program, not shell
  if ! PG_WANT=$(unlocked jq -nr '$ARGS.positional | sort | join(",")' --args "${PG_NAME[@]}"); then
    pg_fail "cannot sort the instance pod names" || return 0
  fi
  pg_read "the Postgres cluster" valid_pg_cluster \
    kubectl -n databases get clusters.postgresql.cnpg.io main-postgres -o json || return 0
  # shellcheck disable=SC2016 # a jq program, not shell
  if ! out=$(unlocked jq -r '.status | [.phase, .currentPrimary, .targetPrimary,
      (.readyInstances | if . == null then null else tostring end),
      ((.instancesStatus.healthy // []) | sort | join(","))]
      | map(if . == null or . == "" then "-" else . end) | @tsv' 2>/dev/null <<<"$READ_OUT"); then
    pg_fail "cannot parse the Postgres cluster" || return 0
  fi
  IFS=$'\t' read -r PG_PHASE PG_CUR PG_TGT PG_READY PG_HEALTHY <<<"$out"
  PG_CLUSTER_READ=1
  for i in PG_PHASE PG_CUR PG_TGT PG_READY PG_HEALTHY; do
    if [[ ${!i} == - ]]; then printf -v "$i" '%s' ''; fi
  done
  if ! pg_term2; then return 0; fi
  pg_read "pg_stat_replication on $PG_CUR" valid_pg_repl kubectl -n databases exec "$PG_CUR" -c postgres -- \
    psql -XAtq -v ON_ERROR_STOP=1 -F '|' -c "$PG_REPL_SQL" || return 0
  PG_REPL_READ=1
  if [[ -n $READ_OUT ]]; then mapfile -t PG_REPL <<<"$READ_OUT"; fi
}

pg_set() { # TERM CODE DETAIL
  PE_TERM=$1
  PE_CODE=$2
  PE_DETAIL=$3
}

# pg_term2: returns 1 and sets PE_* if term 2 fails. pg_snapshot calls it before the
# replication read, pg_eval after term 1.
pg_term2() {
  if [[ $PG_PHASE != "$PG_HEALTHY_PHASE" ]]; then
    pg_set 2 replica-unhealthy "phase is '$PG_PHASE'"
    return 1
  fi
  if [[ -z $PG_CUR || $PG_CUR != "$PG_TGT" ]]; then
    pg_set 2 replica-unhealthy "currentPrimary '$PG_CUR' is not targetPrimary '$PG_TGT'"
    return 1
  fi
  if [[ $PG_READY != 2 ]]; then
    pg_set 2 replica-unhealthy "readyInstances is '$PG_READY', not 2"
    return 1
  fi
  if [[ $PG_HEALTHY != "$PG_WANT" ]]; then
    pg_set 2 replica-unhealthy "instancesStatus.healthy lists '$PG_HEALTHY', not $PG_WANT"
    return 1
  fi
  if [[ $(pg_index "$PG_CUR") == -1 ]]; then
    pg_set 2 replica-unhealthy "currentPrimary $PG_CUR is not a listed instance pod"
    return 1
  fi
}

# pg_eval MODE: the terms in the table's order; ready skips term 4, the location. Sets PE_CODE
# (ok or a reason code), PE_TERM and PE_DETAIL.
pg_eval() {
  local i row app state
  pg_set 0 ok ''
  if [[ $PG_STATUS != ok ]]; then
    pg_set 1 cannot-read "$PG_WHY"
    return 0
  fi
  if ((${#PG_NAME[@]} != 2)); then
    pg_set 1 cannot-read "the pod list has ${#PG_NAME[@]} instance pods, not 2"
    return 0
  fi
  for i in 0 1; do
    if [[ ${PG_NODE[i]} == - ]]; then
      pg_set 1 cannot-read "${PG_NAME[i]} runs on no node (empty spec.nodeName)"
      return 0
    fi
  done
  if ! pg_term2; then return 0; fi
  i=$(pg_index "$PG_CUR")
  if ((${#PG_REPL[@]} != 1)); then
    pg_set 3 replica-unhealthy "pg_stat_replication on $PG_CUR has ${#PG_REPL[@]} rows, not 1"
    return 0
  fi
  row=${PG_REPL[0]}
  app=${row%%|*}
  state=${row#*|}
  if [[ $app != "${PG_NAME[1 - i]}" ]]; then
    pg_set 3 replica-unhealthy "pg_stat_replication on $PG_CUR names '$app', not ${PG_NAME[1 - i]}"
    return 0
  fi
  if [[ $state != streaming ]]; then
    pg_set 3 replica-unhealthy "the replica ${PG_NAME[1 - i]} is '$state', not streaming"
    return 0
  fi
  if [[ $1 != ready && ${PG_NODE[i]} == "$WORKER" ]]; then
    pg_set 4 primary-on-worker "the primary $PG_CUR runs on $WORKER"
  fi
}

# pg_state_lines: what the last snapshot read, for the log and for report.
pg_state_lines() {
  local i role repl
  STATE_LINES=()
  for i in "${!PG_NAME[@]}"; do
    role=replica
    if ((! PG_CLUSTER_READ)) || [[ -z $PG_CUR ]]; then role='?'; elif [[ ${PG_NAME[i]} == "$PG_CUR" ]]; then role=primary; fi
    STATE_LINES+=("postgres pod=${PG_NAME[i]} node=${PG_NODE[i]} role=$role")
  done
  STATE_LINES+=("postgres cluster phase=${PG_PHASE:-?} current=${PG_CUR:-?} target=${PG_TGT:-?} ready=${PG_READY:-?} healthy=${PG_HEALTHY:-?}")
  repl="not read"
  if ((PG_REPL_READ)); then
    repl=$(join_comma "${PG_REPL[@]}")
    repl=${repl:-none}
  fi
  STATE_LINES+=("postgres replication on ${PG_CUR:-?}: $repl")
  if [[ $PG_STATUS != ok ]]; then STATE_LINES+=("postgres read $PG_STATUS: $PG_WHY"); fi
}

pg_log_state() { # STEP
  local line
  pg_state_lines
  for line in "${STATE_LINES[@]}"; do log_note "$1" "state: $line"; done
}

# pg_poll STEP MODE WAIT: fresh snapshots until every term of MODE holds, for at most WAIT s.
# A failed term polls again, cannot-read included, because a switchover makes reads fail for a
# few seconds. The overall deadline ends the call at once. At the bound, the call skips with the
# last poll's code.
pg_poll() {
  local step=$1 mode=$2 wait=$3 started bound poll=1 limit left left_us
  local last_code=cannot-read last_detail='no poll finished' last_from=''
  started=$(epoch)
  bound=$((started + wait))
  log_note "$step" "poll bound_at=$bound"
  # The first snapshot is not a wait, so only the overall deadline bounds it.
  pg_snapshot ''
  while true; do
    if ((PG_CLUSTER_READ)); then last_from=$(pg_primary); fi
    if [[ $PG_STATUS == deadline ]]; then
      pg_log_state "$step"
      finish skip deadline "$step" "$PG_WHY: the overall deadline passed" 10 "$last_from"
    fi
    if ((PG_CUT)); then
      pg_log_state "$step"
      finish skip "$last_code" "$step" "the bound of ${wait}s ended during poll $poll ($PG_WHY); last poll: $last_detail" 10 "$last_from"
    fi
    pg_eval "$mode"
    if [[ $PE_CODE == ok ]]; then
      pg_log_state "$step"
      log_note "$step" "the terms hold after $(($(epoch) - started))s and $poll poll(s)"
      return 0
    fi
    last_code=$PE_CODE
    last_detail="term $PE_TERM: $PE_DETAIL"
    if ((poll == 1)); then pg_log_state "$step"; fi
    left=$((bound - $(epoch)))
    log_step "$step" wait "poll $poll: term $PE_TERM failed ($PE_CODE); ${left}s of ${wait}s left: $PE_DETAIL"
    limit=$bound
    if ((DBSW_DEADLINE_AT < limit)); then limit=$DBSW_DEADLINE_AT; fi
    left_us=$(usec_left "$limit")
    if ((left_us > POLL_US)); then left_us=$POLL_US; fi
    if ((left_us > 0)); then nolock sleep "$(fmt_usec "$left_us")"; fi
    if (($(epoch) >= DBSW_DEADLINE_AT)); then
      pg_log_state "$step"
      finish skip deadline "$step" "the overall deadline passed during the wait; last poll: $last_detail" 10 "$last_from"
    fi
    if (($(epoch) >= bound)); then
      pg_log_state "$step"
      finish skip "$last_code" "$step" "the bound of ${wait}s ended; last poll: $last_detail" 10 "$last_from"
    fi
    poll=$((poll + 1))
    pg_snapshot "$bound"
  done
}

cmd_pg_check() {
  local from
  pg_snapshot ''
  pg_log_state check
  from=$(pg_primary)
  if [[ $PG_STATUS == deadline ]]; then
    finish skip deadline check "$PG_WHY: the overall deadline passed" 10 "$from"
  fi
  pg_eval check
  if [[ $PE_CODE == ok ]]; then
    finish no-op no-op check "the primary $PG_CUR runs elsewhere than $WORKER and its replica streams" 0 "$from"
  fi
  finish skip "$PE_CODE" check "term $PE_TERM: $PE_DETAIL" 10 "$from"
}

cmd_pg_ready() {
  pg_poll ready ready "$DBSW_PG_REJOIN_WAIT"
  finish no-op no-op ready "the replica streams from the primary $PG_CUR" 0 "$(pg_primary)"
}

# pg-wait appends only a moved line. An empty append before the first poll proves the results file
# opens; a final append that fails is event-unrecorded, a skip whose line still names the move.
cmd_pg_wait() {
  local reason
  RESULTS_FILE="$DBSW_LOG_DIR/results/$NM_RUN_ID.log"
  if ! { : >>"$RESULTS_FILE"; } 2>/dev/null; then
    finish skip record-unwritable wait-record-check "cannot open $RESULTS_FILE for append" 10
  fi
  if [[ -n $BEFORE ]]; then PG_BEFORE_CHECK=1; fi
  pg_poll wait wait "$DBSW_PG_WAIT"
  if [[ -n $BEFORE && $BEFORE != "$PG_CUR" ]]; then
    reason="the Postgres primary moved from $BEFORE to $PG_CUR"
    result_text moved moved wait "$reason" "$BEFORE" "$PG_CUR"
    if ! append_result; then
      finish skip event-unrecorded wait-record "$reason, but cannot append the line to $RESULTS_FILE" 10 "$BEFORE" "$PG_CUR"
    fi
    finish moved moved wait "$reason" 0 "$BEFORE" "$PG_CUR"
  fi
  finish no-op no-op wait "the primary $PG_CUR runs elsewhere than $WORKER and its replica streams" 0 "$PG_CUR"
}

# report_pg: the Postgres state from one snapshot on stdout; fails, as report_mysql does, if a
# read failed, the deadline passed or term 1 fails.
report_pg() {
  local line
  pg_snapshot ''
  if [[ $PG_STATUS == deadline ]]; then
    echo "postgres: deadline: $PG_WHY"
    return 1
  fi
  pg_state_lines
  for line in "${STATE_LINES[@]}"; do printf '%s\n' "$line"; done
  pg_eval ready
  if [[ $PE_CODE == ok ]]; then
    echo "postgres terms 1-3: ok (terms 1-3 hold)"
  else
    printf 'postgres terms 1-3: %s (term %s: %s)\n' "$PE_CODE" "$PE_TERM" "$(clean_text "$PE_DETAIL")"
  fi
  [[ $PG_STATUS == ok && $PE_CODE != cannot-read ]]
}

# ---------------------------------------------------------------- dispatch

# check 6: takes the maintenance lock in this process and holds it until the process exits.
take_lock() {
  local wait=$1 rc
  if ! { exec {LOCK_FD}>>"$DBSW_LOCK_FILE"; } 2>/dev/null; then refuse dispatch-lock "lock error: cannot open $DBSW_LOCK_FILE"; fi
  log_note dispatch-lock "waiting up to ${wait}s for $DBSW_LOCK_FILE"
  # The waiting flock must not keep the caller's stdout. {RESULT_FD}>&- closes it for flock alone;
  # if RESULT_FD is still 1, it would close flock's stdout instead, so that case keeps it.
  if ((RESULT_FD == 1)); then
    if flock -E 75 -w "$wait" "$LOCK_FD"; then rc=0; else rc=$?; fi
  elif flock -E 75 -w "$wait" "$LOCK_FD" {RESULT_FD}>&-; then rc=0; else rc=$?; fi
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
  log_note dispatch "command=$CMD lock_held=${DBSW_LOCK_HELD:-0} deadline_at=$DBSW_DEADLINE_AT catchup_wait=$DBSW_CATCHUP_WAIT takeover_wait=$DBSW_TAKEOVER_WAIT endpoint_wait=$DBSW_ENDPOINT_WAIT haproxy_wait=$DBSW_HAPROXY_WAIT move_headroom=$DBSW_MOVE_HEADROOM pg_wait=$DBSW_PG_WAIT pg_rejoin_wait=$DBSW_PG_REJOIN_WAIT"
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

# check_headroom (step 5.3): a move that starts later could time out after the marker, a stop,
# not a skip.
check_headroom() {
  local left_us
  left_us=$(usec_left "$DBSW_DEADLINE_AT")
  if ((left_us == 0 || left_us < DBSW_MOVE_HEADROOM * 1000000)); then
    finish skip deadline move-headroom "$(fmt_usec "$left_us")s left before the deadline; a move needs ${DBSW_MOVE_HEADROOM}s" 10 "$(writer_name)"
  fi
}

cmd_mysql_check() {
  read_snapshot ''
  if [[ $S_STATUS == deadline ]]; then
    finish skip deadline check "$S_WHY: the overall deadline passed" 10 "$(writer_name)"
  fi
  eval_terms check
  case $E_CODE in
  no-op) finish no-op no-op check "$E_DETAIL" 0 "$(writer_name)" ;;
  primary-on-worker) finish skip primary-on-worker check "$E_DETAIL" 10 "$(writer_name)" ;;
  *) finish skip "$E_CODE" check "term $E_TERM: $E_DETAIL" 10 "$(writer_name)" ;;
  esac
}

# report_mysql: the MySQL state from one snapshot on stdout; fails if a read failed or the
# deadline passed.
report_mysql() {
  local line
  read_snapshot ''
  if [[ $S_STATUS == deadline ]]; then
    echo "mysql: deadline: $S_WHY"
    return 1
  fi
  state_lines
  for line in "${STATE_LINES[@]}"; do printf '%s\n' "$line"; done
  eval_terms report
  printf 'mysql terms 1-4: %s (term %s: %s)\n' "$E_CODE" "$E_TERM" "$(clean_text "$E_DETAIL")"
  [[ $S_STATUS == ok && $E_CODE != cannot-read ]]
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
  if ! report_mysql; then listed=0; fi
  if ! report_pg; then listed=0; fi
  if ((! listed)); then exit 3; fi
  exit 0
}

cmd_clear_stop() {
  local marker="$DBSW_STATE_DIR/db-switchover-stop/$CLEAR_ID" first rm_ok=1
  if [[ -z $DBSW_LOCK_HELD ]]; then take_lock "$LOCK_WAIT_MAX"; fi
  marker_state "$marker"
  first=$MS_STATE
  if [[ $first == absent ]]; then
    log_note clear-stop "no stop marker for run $CLEAR_ID"
    exit 3
  fi
  # A child killed after its unlink exits with a signal status, so the probe decides.
  if ! withlock rm -- "$marker" 2>/dev/null; then
    rm_ok=0
    log_note clear-stop "rm of $marker exited non-zero"
  fi
  marker_state "$marker"
  # After the rm attempt, an exit 3 republishes first: publish_metric lists the markers itself.
  if [[ $MS_STATE != absent ]]; then
    log_note clear-stop "cannot remove $marker, or cannot look it up"
    publish_metric || true
    exit 3
  fi
  # If the first lookup failed and rm failed, the marker may never have existed.
  if [[ $first == unknown ]] && ((! rm_ok)); then
    log_note clear-stop "cannot tell whether run $CLEAR_ID had a stop marker"
    publish_metric || true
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
  if [[ $CMD == report ]]; then cmd_report; fi
  # Only report prints to fd 1. Every other command keeps the caller's stdout on RESULT_FD alone,
  # which unlocked closes, so a child left running after a SIGKILL does not hold it open.
  exec {RESULT_FD}>&1 >/dev/null
  case $CMD in
  publish-metric)
    if ! publish_metric; then exit 3; fi
    exit 0
    ;;
  clear-stop) cmd_clear_stop ;;
  esac
  db_dispatch
  case $CMD in
  mysql-move) cmd_mysql_move ;;
  mysql-check) cmd_mysql_check ;;
  pg-check) cmd_pg_check ;;
  pg-ready) cmd_pg_ready ;;
  pg-wait) cmd_pg_wait ;;
  *) not_implemented ;;
  esac
}

# main runs only when the file is executed: the harness sources it to call write_marker.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
