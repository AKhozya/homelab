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
CLEAR_ID=''
CTX_DB=''
LOG_OPEN=0
PENDING_LOG=()
WORK_DIR=''
# DBSW_POLL_INTERVAL in microseconds: the pause between read attempts and between polls. init_env
# sets it; a caller that sources the script without init_env gets the production 2 s.
POLL_US=2000000

# shellcheck disable=SC2329 # called by the EXIT trap
on_exit() {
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
  : "${DBSW_POLL_INTERVAL:=2}"
  export NM_RUN_ID DBSW_LOG_DIR DBSW_STATE_DIR DBSW_METRIC_FILE DBSW_LOCK_FILE DBSW_DEADLINE_AT \
    DBSW_CATCHUP_WAIT DBSW_TAKEOVER_WAIT DBSW_ENDPOINT_WAIT DBSW_HAPROXY_WAIT DBSW_MOVE_HEADROOM \
    DBSW_POLL_INTERVAL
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

snap_haproxy() {
  local j list line n names
  local -a srv
  for j in 0 1; do
    snap_read "the mysql-replicas list of ${S_HAP[j]}" valid_hap_list kubectl -n databases exec "${S_HAP[j]}" -c haproxy -- \
      sed -n '/backend mysql-replicas/,/backend mysql-x/p' /etc/haproxy/mysql/haproxy.cfg || return 1
    # pin.sh replica_servers reads field 2, the server name: the pod IP with dashes. Field 3 is
    # the address HAProxy connects to.
    # shellcheck disable=SC2016 # an awk program, not shell
    if ! list=$(unlocked awk '$1 == "backend" { f = ($2 == "mysql-replicas"); next } f && $1 == "server" { print $2, $3 }' <<<"$READ_OUT"); then
      snap_fail "cannot parse the mysql-replicas list of ${S_HAP[j]}"
      return 1
    fi
    mapfile -t srv <<<"$list"
    n=0
    names=''
    for line in "${srv[@]}"; do
      if [[ -z $line ]]; then continue; fi
      if ((n == 0)); then
        S_HAPNAME1[j]=${line%% *}
        S_HAPADDR1[j]=${line#* }
      fi
      n=$((n + 1))
      names+="${names:+ }${line%% *}"
    done
    S_HAPN[j]=$n
    S_HAPLIST[j]=$names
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
  log_note "$1" "state: postgres not read: Task 2 adds the Postgres state block"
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

# check_headroom (step 5.3): a move that starts later could time out after the marker, a stop,
# not a skip.
check_headroom() {
  local left_us
  left_us=$(usec_left "$DBSW_DEADLINE_AT")
  if ((left_us == 0 || left_us < DBSW_MOVE_HEADROOM * 1000000)); then
    finish skip deadline move-headroom "$(fmt_usec "$left_us")s left before the deadline; a move needs ${DBSW_MOVE_HEADROOM}s" 10 "$(writer_name)"
  fi
}

cmd_mysql_move() {
  prune_logs
  mysql_catchup
  check_headroom
  log_state move-before
  log_note move "not implemented: step 5.4"
  echo "db-switchover.sh: not implemented: step 5.4" >&2
  exit 2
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
  echo "postgres: not implemented yet (Task 2)"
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
  mysql-check) cmd_mysql_check ;;
  *) not_implemented ;;
  esac
}

# main runs only when the file is executed: the harness sources it to call write_marker.
if [[ ${BASH_SOURCE[0]} == "$0" ]]; then main "$@"; fi
