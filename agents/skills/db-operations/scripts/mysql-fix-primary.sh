#!/usr/bin/env bash
# Repair "no writable primary" on the Percona async cluster main-mysql (2 pods).
# The state it repairs (2026-11-28, 2026-11-29): the pod that replicates from nobody is
# super_read_only=1, and the other pod replicates from it, read-only, with its IO thread OFF
# or ON. Orchestrator 3.2.6-19 makes a read-only master writable only while a replica
# replicates, so with the IO thread OFF this state never clears without help.
# The root password stays in the pod, as in mysql-exec.sh.
#
# Usage:
#   mysql-fix-primary.sh            report and verdict; changes nothing
#   mysql-fix-primary.sh --apply    report, checks, then make the primary writable if it is
#                                   read-only, and restart the replica's IO thread if it is OFF
#
# Prerequisite for --apply: no orchestrator takeover (for example db-primary-pin) runs at the
# same time. The script re-reads both pods before each change but cannot lock out a takeover.
#
# Exit codes:
#   0   healthy, or --apply fixed it
#   2   usage
#   3   could not read a pod
#   10  a check refused: a state this script does not repair; nothing changed
#   11  report only: a fix is due, re-run with --apply
#   12  --apply ran, but the re-read is not healthy
#   13  if a change command fails. Also if a later check refuses or a later state read
#       fails. If a re-read succeeds, the script prints both pods' states
#
# Override: MYSQL_NS=databases MYSQL_PODS="main-mysql-mysql-0 main-mysql-mysql-1"
#           MYSQL_SVC=main-mysql-mysql MYSQL_PW_FILE=/etc/mysql/mysql-users-secret/root
#           MYSQL_SETTLE=5 (seconds to wait before the re-read)
set -euo pipefail

NS="${MYSQL_NS:-databases}"
read -r -a PODS <<<"${MYSQL_PODS:-main-mysql-mysql-0 main-mysql-mysql-1}"
SVC="${MYSQL_SVC:-main-mysql-mysql}"
PW_FILE="${MYSQL_PW_FILE:-/etc/mysql/mysql-users-secret/root}"
SETTLE="${MYSQL_SETTLE:-5}"

usage() {
  echo "usage: $0 [--apply]" >&2
  exit 2
}
apply=false
if (($# > 1)); then usage; fi
case "${1:-}" in
"") ;;
--apply) apply=true ;;
*) usage ;;
esac
if ((${#PODS[@]} != 2)); then
  echo "MYSQL_PODS must name exactly 2 pods" >&2
  exit 2
fi
if [[ ! $SETTLE =~ ^[0-9]+$ ]]; then
  echo "MYSQL_SETTLE must be a whole number of seconds" >&2
  exit 2
fi

# shellcheck disable=SC2016 # expands inside the pod, so the password never leaves it
IN_POD='MYSQL_PWD=$(<"$1") || exit 1; export MYSQL_PWD; shift; exec mysql "$@"'

sql() {
  kubectl -n "$NS" exec -i "$1" -c mysql -- bash -c "$IN_POD" in-pod "$PW_FILE" -uroot -N -B -e "$2"
}

# One tab-separated row. IFS=tab collapses empty fields, so no field may be empty:
#   read_only super_read_only source io applier gtid named_channels last_io_error
# source: '-' = no default channel, '?' = an empty HOST. gtid: '-' = empty set.
STATE_SQL="SELECT @@read_only, @@super_read_only,
 IFNULL((SELECT IF(HOST = '', '?', HOST) FROM performance_schema.replication_connection_configuration WHERE CHANNEL_NAME = ''), '-'),
 IFNULL((SELECT SERVICE_STATE FROM performance_schema.replication_connection_status WHERE CHANNEL_NAME = ''), '-'),
 IFNULL((SELECT SERVICE_STATE FROM performance_schema.replication_applier_status WHERE CHANNEL_NAME = ''), '-'),
 IFNULL(NULLIF(REPLACE(@@gtid_executed, CHAR(10), ''), ''), '-'),
 (SELECT COUNT(*) FROM performance_schema.replication_connection_configuration WHERE CHANNEL_NAME <> ''),
 IFNULL(NULLIF(REPLACE((SELECT LAST_ERROR_MESSAGE FROM performance_schema.replication_connection_status WHERE CHANNEL_NAME = ''), CHAR(9), ' '), ''), '-')"

RO=() SRO=() SRC=() IO=() APPLIER=() GTID=() CHANNELS=() ERR=()

read_state() {
  local i=$1 row
  if ! row="$(sql "${PODS[i]}" "$STATE_SQL")"; then
    echo "ERROR: could not read ${PODS[i]}" >&2
    return 1
  fi
  IFS=$'\t' read -r "RO[i]" "SRO[i]" "SRC[i]" "IO[i]" "APPLIER[i]" "GTID[i]" "CHANNELS[i]" "ERR[i]" <<<"$row"
  if [[ ! ${RO[i]} =~ ^[01]$ || ! ${SRO[i]} =~ ^[01]$ || ! ${CHANNELS[i]} =~ ^[0-9]+$ || -z ${ERR[i]} ]]; then
    echo "ERROR: unexpected row from ${PODS[i]}: $row" >&2
    return 1
  fi
}

read_all() {
  read_state 0 && read_state 1
}

report() {
  local i
  for i in 0 1; do
    echo "=== ${PODS[i]}"
    echo "  read_only=${RO[i]} super_read_only=${SRO[i]} named_channels=${CHANNELS[i]}"
    if [[ ${SRC[i]} == - ]]; then
      echo "  replicates from: nobody"
    else
      echo "  replicates from: ${SRC[i]}  IO=${IO[i]} SQL=${APPLIER[i]}"
      echo "  last IO error: ${ERR[i]}"
    fi
    echo "  gtid_executed: ${GTID[i]}"
  done
}

refuse() {
  echo "STOP: $*" >&2
  echo "Nothing changed. See memory gotcha_percona_no_writable_primary for other states." >&2
  exit 10
}

# A source host must be the pod's headless-Service name, not merely start with the pod name.
is_pod_fqdn() {
  local host=$1 base="$2.$SVC.$NS"
  [[ $host == "$base" || $host == "$base.svc" || $host == "$base.svc.cluster.local" ]]
}

# p = primary index, r = replica index.
healthy() {
  [[ ${RO[p]} == 0 && ${SRO[p]} == 0 && ${SRC[p]} == - ]] &&
    [[ ${RO[r]} == 1 && ${SRO[r]} == 1 && ${IO[r]} == ON && ${APPLIER[r]} == ON ]] &&
    is_pod_fqdn "${SRC[r]}" "${PODS[p]}" &&
    [[ ${CHANNELS[p]} == 0 && ${CHANNELS[r]} == 0 ]]
}

# Returns 0 if the replica's current GTID set is a subset of the primary's, 1 if not,
# 2 if the set is malformed or the query fails.
gtid_subset_ok() {
  local subset
  if [[ ${GTID[r]} == - || ! ${GTID[r]} =~ ^[0-9A-Za-z_:,-]+$ ]]; then return 2; fi
  if ! subset="$(sql "${PODS[p]}" "SELECT GTID_SUBSET('${GTID[r]}', @@gtid_executed)")"; then return 2; fi
  [[ $subset == 1 ]]
}

changed=0

# During --apply: stop. Exit 10 if nothing ran yet, else 13 with the state now.
stop_apply() {
  echo "STOP: $*" >&2
  if ((changed == 0)); then
    echo "Nothing changed." >&2
    exit 10
  fi
  echo "$changed change(s) already ran. The state now:" >&2
  if read_all; then report; fi
  exit 13
}

# Re-read both pods before each change. This narrows, but cannot close, the window in which
# a promotion (orchestrator, or a db-primary-pin takeover) makes the wrong pod writable: the
# operator must run no takeover while --apply runs.
recheck() {
  if ! read_all; then
    if ((changed == 0)); then exit 3; fi
    echo "ERROR: could not re-read the pods after $changed change(s)" >&2
    exit 13
  fi
  if [[ ${SRC[p]} != - || ${SRC[r]} != "$want_src" || ${RO[r]} != 1 || ${SRO[r]} != 1 ]] ||
    [[ ${APPLIER[r]} != ON || ${CHANNELS[p]} != 0 || ${CHANNELS[r]} != 0 ]]; then
    stop_apply "the roles changed since the first read; read the new state first"
  fi
  case "${IO[r]}" in
  ON | OFF) ;;
  *) stop_apply "the IO thread on ${PODS[r]} is now ${IO[r]}" ;;
  esac
}

if ! read_all; then exit 3; fi
report
echo

for i in 0 1; do
  if ((CHANNELS[i] > 0)); then
    refuse "${PODS[i]} has ${CHANNELS[i]} named replication channel(s); this script reads the default channel only"
  fi
  if [[ ${SRC[i]} == "?" ]]; then
    refuse "${PODS[i]} has a default channel with an empty source host"
  fi
done

# Roles come from replication state, not pod names: after a failover either pod can be primary.
p="" r=""
for i in 0 1; do
  if [[ ${SRC[i]} == - ]]; then p+="$i"; else r+="$i"; fi
done
case "$p" in
"") refuse "both pods replicate (the circular state of 2026-09-12); choose the primary by gtid_executed by hand" ;;
01) refuse "neither pod replicates; there is no topology to repair" ;;
esac
want_src="${SRC[r]}"

if ! is_pod_fqdn "${SRC[r]}" "${PODS[p]}"; then
  refuse "${PODS[r]} replicates from '${SRC[r]}', not from ${PODS[p]}.$SVC.$NS"
fi
if [[ ${RO[r]} != 1 || ${SRO[r]} != 1 ]]; then
  refuse "the replica ${PODS[r]} is writable (read_only=${RO[r]} super_read_only=${SRO[r]}); a second writable server could split the data"
fi

if healthy; then
  echo "OK: ${PODS[p]} is writable and ${PODS[r]} replicates from it. Nothing to fix."
  exit 0
fi

if [[ ${APPLIER[r]} != ON ]]; then
  refuse "the SQL thread on ${PODS[r]} is ${APPLIER[r]}: an applier failure, which this script does not repair"
fi
case "${IO[r]}" in
ON) fix_io=false ;;
OFF) fix_io=true ;;
CONNECTING) refuse "the IO thread on ${PODS[r]} is CONNECTING, so it still retries by itself; run this again in a minute" ;;
*) refuse "the IO thread on ${PODS[r]} is in an unknown state '${IO[r]}'" ;;
esac
fix_ro=false
if [[ ${RO[p]} != 0 || ${SRO[p]} != 0 ]]; then fix_ro=true; fi

rc=0
gtid_subset_ok || rc=$?
case $rc in
1) refuse "${PODS[r]} holds transactions that ${PODS[p]} lacks; making ${PODS[p]} the primary would lose them" ;;
2) refuse "could not compare GTID sets (replica gtid_executed: ${GTID[r]})" ;;
esac

if $fix_io && ! kubectl -n "$NS" exec -i "${PODS[r]}" -c mysql -- getent hosts "${SRC[r]}"; then
  refuse "${SRC[r]} does not resolve from ${PODS[r]}; the IO thread would fail again. Run this again once DNS answers"
fi

echo "Checks passed: ${PODS[r]} replicates read-only from ${PODS[p]}, and its GTIDs are a subset of ${PODS[p]}'s."
if ! $apply; then
  if $fix_ro; then echo "Would make ${PODS[p]} writable."; fi
  if $fix_io; then echo "Would restart the IO thread on ${PODS[r]}."; fi
  echo "Run with --apply to fix."
  exit 11
fi

step_failed() {
  echo "ERROR: $1 failed. The state after it:" >&2
  if read_all; then report; fi
  exit 13
}

recheck
if [[ ${RO[p]} != 0 || ${SRO[p]} != 0 ]]; then
  rc=0
  gtid_subset_ok || rc=$?
  case $rc in
  1) stop_apply "the replica's GTID set changed and is no longer a subset of ${PODS[p]}'s" ;;
  2) stop_apply "could not compare GTID sets again (replica gtid_executed: ${GTID[r]})" ;;
  esac
  echo "=== making ${PODS[p]} writable"
  changed=$((changed + 1))
  sql "${PODS[p]}" "SET GLOBAL super_read_only=0; SET GLOBAL read_only=0;" || step_failed "making ${PODS[p]} writable"
fi
recheck
if [[ ${IO[r]} == OFF ]]; then
  rc=0
  gtid_subset_ok || rc=$?
  case $rc in
  1) stop_apply "the replica's GTID set changed and is no longer a subset of ${PODS[p]}'s" ;;
  2) stop_apply "could not compare GTID sets again (replica gtid_executed: ${GTID[r]})" ;;
  esac
  if ! kubectl -n "$NS" exec -i "${PODS[r]}" -c mysql -- getent hosts "${SRC[r]}"; then
    stop_apply "${SRC[r]} does not resolve from ${PODS[r]}; the IO thread would fail again. Run this again once DNS answers"
  fi
  echo "=== restarting the IO thread on ${PODS[r]}"
  changed=$((changed + 1))
  sql "${PODS[r]}" "STOP REPLICA IO_THREAD FOR CHANNEL ''; START REPLICA IO_THREAD FOR CHANNEL '';" ||
    step_failed "restarting the IO thread on ${PODS[r]}"
fi

sleep "$SETTLE"
echo
echo "=== after"
if ! read_all; then
  if ((changed == 0)); then exit 3; fi
  echo "ERROR: $changed change command(s) ran, but the final re-read failed; the state is unknown" >&2
  exit 13
fi
report
if healthy; then
  echo
  if ((changed == 0)); then
    echo "RECOVERED: the pair became healthy before the script changed anything."
  else
    echo "FIXED. Next, check HAProxy and the apps: memory gotcha_percona_no_writable_primary."
  fi
  exit 0
fi
echo "ERROR: the re-read is not healthy." >&2
exit 12
