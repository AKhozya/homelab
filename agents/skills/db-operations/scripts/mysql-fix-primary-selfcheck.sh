#!/usr/bin/env bash
# Self-check for mysql-fix-primary.sh. A stub kubectl answers from per-pod state files,
# accepts only the exact change statements, and logs each one; each case asserts the exit
# code, the number of changes and the reason. Fixture values (GTID set, hostnames, IO error)
# come from the 2026-11-29 incident output; the healthy row matches a live report.
# Usage: mysql-fix-primary-selfcheck.sh   (exit 0 = all cases pass)
set -euo pipefail

HERE="$(cd "$(dirname "$0")" && pwd)"
SUT="$HERE/mysql-fix-primary.sh"
TMP="$(mktemp -d)"
trap 'rm -rf "$TMP"' EXIT INT TERM

GTID='9347c6d8-dacd-11f0-8104-c213a6123a07:1-23734281,aab958e1-dacd-11f0-8e57-269c53001087:1-47040120,d61cd045-9115-11f1-a392-9ef30870e0fa:1-5974106,e73d3f49-da0b-11f0-be34-d620e9289428:mysqlsh:1-4,f0bc1681-da0b-11f0-858d-d620e9289428:1-26617:1000001-1087381:mysqlsh:1-93'
ERRMSG="Error reconnecting to source 'replication@main-mysql-mysql-0.main-mysql-mysql.databases:3306'. This was attempt 3/3, with a delay of 60 seconds between attempts. Message: Unknown MySQL server host 'main-mysql-mysql-0.main-mysql-mysql.databases' (-2)"
SRC0='main-mysql-mysql-0.main-mysql-mysql.databases'
SRC1='main-mysql-mysql-1.main-mysql-mysql.databases'

mkdir -p "$TMP/bin"
cat >"$TMP/bin/kubectl" <<'STUB'
#!/usr/bin/env bash
# Stub: kubectl -n NS exec -i POD -c mysql -- (bash -c ... -e SQL | getent hosts NAME)
# Per-pod files: state (one row), subset, later + later-after (state replaced once, on read N+1),
# unreadable, unreadable-after (N reads), fail-io, applier-dies, goes-writable.
# $FIX/dns lists the names that resolve. A GTID set holding STALE is not a subset; one
# holding QFAIL makes the comparison query fail.
set -euo pipefail
pod=""
for ((k = 1; k <= $#; k++)); do
	if [[ ${!k} == -i ]]; then
		n=$((k + 1))
		pod="${!n}"
		break
	fi
done
d="$FIX/$pod"
[[ -f $d/unreadable ]] && exit 1
if [[ " $* " == *" getent hosts "* ]]; then
	name="${!#}"
	grep -qxF -- "$name" "$FIX/dns" 2>/dev/null || exit 2
	echo "10.42.0.1 $name"
	exit 0
fi
q="${!#}"
set_field() { awk -F'\t' -v OFS='\t' -v f="$1" -v v="$2" '{$f=v; print}' "$d/state" >"$d/state.new" && mv "$d/state.new" "$d/state"; }
case "$q" in
"SELECT @@read_only"*)
	reads=$(($(cat "$d/reads" 2>/dev/null || echo 0) + 1))
	echo "$reads" >"$d/reads"
	if [[ -f $d/later ]] && ((reads == $(cat "$d/later-after") + 1)); then cp "$d/later" "$d/state"; fi
	if [[ -f $d/unreadable-after ]] && ((reads > $(cat "$d/unreadable-after"))); then exit 1; fi
	cat "$d/state"
	;;
"SELECT GTID_SUBSET"*)
	if [[ $q == *QFAIL* ]]; then exit 1; fi
	if [[ $q == *STALE* ]]; then echo 0; else cat "$d/subset"; fi
	;;
"SET GLOBAL super_read_only=0; SET GLOBAL read_only=0;")
	echo "$pod: $q" >>"$FIX/log"
	set_field 1 0
	set_field 2 0
	;;
"STOP REPLICA IO_THREAD FOR CHANNEL ''; START REPLICA IO_THREAD FOR CHANNEL '';")
	echo "$pod: $q" >>"$FIX/log"
	[[ -f $d/fail-io ]] && exit 1
	set_field 4 ON
	set_field 8 -
	if [[ -f $d/applier-dies ]]; then set_field 5 OFF; fi
	if [[ -f $d/goes-writable ]]; then
		set_field 1 0
		set_field 2 0
	fi
	;;
*)
	echo "stub: unexpected SQL: $q" >&2
	exit 99
	;;
esac
STUB
chmod +x "$TMP/bin/kubectl"

# row RO SRO SOURCE IO APPLIER GTID NAMED_CHANNELS ERR
row() { printf '%s\t%s\t%s\t%s\t%s\t%s\t%s\t%s\n' "$@"; }

fail=0
# case_run NAME EXPECTED_RC EXPECTED_CHANGES EXPECTED_TEXT [args]; build the fixture first.
# The text pins the reason: several checks exit 10 with no change.
case_run() {
  local name=$1 want_rc=$2 want_log=$3 want_text=$4 rc=0 got_log
  shift 4
  PATH="$TMP/bin:$PATH" FIX="$FIX" MYSQL_SETTLE="${SETTLE:-0}" bash "$SUT" "$@" >"$FIX/out" 2>&1 || rc=$?
  got_log=0
  [[ -f $FIX/log ]] && got_log=$(wc -l <"$FIX/log" | tr -d ' ')
  if [[ $rc == "$want_rc" && $got_log == "$want_log" ]] && grep -qF -- "$want_text" "$FIX/out"; then
    echo "PASS $name (rc=$rc, changes=$got_log)"
  else
    echo "FAIL $name: rc=$rc want $want_rc, changes=$got_log want $want_log, text '$want_text'"
    sed 's/^/    | /' "$FIX/out"
    fail=1
  fi
}
must_log() {
  grep -qxF -- "$1" "$FIX/log" || {
    echo "FAIL $2: missing change '$1'"
    fail=1
  }
}

P0=main-mysql-mysql-0
P1=main-mysql-mysql-1
SET_RW="SET GLOBAL super_read_only=0; SET GLOBAL read_only=0;"
IO_RESTART="STOP REPLICA IO_THREAD FOR CHANNEL ''; START REPLICA IO_THREAD FOR CHANNEL '';"

fixture() {
  FIX="$TMP/$1"
  mkdir -p "$FIX/$P0" "$FIX/$P1"
  echo 1 >"$FIX/$P0/subset"
  echo 1 >"$FIX/$P1/subset"
  printf '%s\n%s\n' "$SRC0" "$SRC1" >"$FIX/dns"
}
s0() { row "$@" >"$FIX/$P0/state"; }
s1() { row "$@" >"$FIX/$P1/state"; }
incident() {
  fixture "$1"
  s0 1 1 - - - "$GTID" 0 -
  s1 1 1 "$SRC0" OFF ON "$GTID" 0 "$ERRMSG"
}

incident incident-report
case_run "incident, report only" 11 0 "Run with --apply"

incident incident-apply
case_run "incident, --apply fixes both" 0 2 "FIXED" --apply
must_log "$P0: $SET_RW" "incident apply"
must_log "$P1: $IO_RESTART" "incident apply"

fixture swapped-apply
s0 1 1 "$SRC1" OFF ON "$GTID" 0 "$ERRMSG"
s1 1 1 - - - "$GTID" 0 -
case_run "roles swapped, --apply targets mysql-1 as primary" 0 2 "FIXED" --apply
must_log "$P1: $SET_RW" "swapped"
must_log "$P0: $IO_RESTART" "swapped"

fixture healthy
s0 0 0 - - - "$GTID" 0 -
s1 1 1 "$SRC0" ON ON "$GTID" 0 -
case_run "healthy, --apply changes nothing" 0 0 "Nothing to fix" --apply

fixture healthy-svc-fqdn
s0 0 0 - - - "$GTID" 0 -
s1 1 1 "$SRC0.svc.cluster.local" ON ON "$GTID" 0 -
case_run "healthy with a .svc.cluster.local source" 0 0 "Nothing to fix" --apply

fixture only-readonly
s0 1 1 - - - "$GTID" 0 -
s1 1 1 "$SRC0" ON ON "$GTID" 0 -
case_run "IO ON, primary read-only: one change" 0 1 "FIXED" --apply
must_log "$P0: $SET_RW" "only-readonly"

fixture writable-replica
s0 1 1 - - - "$GTID" 0 -
s1 0 0 "$SRC0" OFF ON "$GTID" 0 "$ERRMSG"
case_run "writable replica, refused" 10 0 "is writable" --apply

fixture both-writable
s0 0 0 - - - "$GTID" 0 -
s1 0 0 "$SRC0" ON ON "$GTID" 0 -
case_run "both writable, refused (not healthy)" 10 0 "is writable" --apply

fixture circular
s0 1 1 "$SRC1" OFF ON "$GTID" 0 "$ERRMSG"
s1 1 1 "$SRC0" ON ON "$GTID" 0 -
case_run "circular (2026-09-12) refused" 10 0 "both pods replicate" --apply

fixture no-replica
s0 1 1 - - - "$GTID" 0 -
s1 1 1 - - - "$GTID" 0 -
case_run "neither replicates, refused" 10 0 "neither pod replicates" --apply

fixture wrong-namespace
s0 1 1 - - - "$GTID" 0 -
s1 1 1 "main-mysql-mysql-0.main-mysql-mysql.other-ns" OFF ON "$GTID" 0 "$ERRMSG"
case_run "same pod name, other namespace, refused" 10 0 "replicates from 'main-mysql-mysql-0.main-mysql-mysql.other-ns'" --apply

fixture named-channel
s0 1 1 - - - "$GTID" 1 -
s1 1 1 "$SRC0" OFF ON "$GTID" 0 "$ERRMSG"
case_run "named channel, refused" 10 0 "named replication channel" --apply

fixture empty-host
s0 1 1 - - - "$GTID" 0 -
s1 1 1 "?" OFF ON "$GTID" 0 "$ERRMSG"
case_run "empty source host, refused" 10 0 "empty source host" --apply

fixture empty-gtid
s0 1 1 - - - "$GTID" 0 -
s1 1 1 "$SRC0" OFF ON - 0 "$ERRMSG"
case_run "empty replica GTID set, refused" 10 0 "could not compare GTID sets" --apply

incident not-subset
echo 0 >"$FIX/$P0/subset"
case_run "replica has extra GTIDs, refused" 10 0 "holds transactions that main-mysql-mysql-0 lacks" --apply

fixture applier-off
s0 1 1 - - - "$GTID" 0 -
s1 1 1 "$SRC0" OFF OFF "$GTID" 0 "$ERRMSG"
case_run "applier stopped, refused" 10 0 "SQL thread" --apply

fixture connecting
s0 1 1 - - - "$GTID" 0 -
s1 1 1 "$SRC0" CONNECTING ON "$GTID" 0 "$ERRMSG"
case_run "IO CONNECTING, refused" 10 0 "still retries by itself" --apply

fixture io-unknown
s0 1 1 - - - "$GTID" 0 -
s1 1 1 "$SRC0" - ON "$GTID" 0 "$ERRMSG"
case_run "IO state missing, refused" 10 0 "unknown state" --apply

incident no-dns
printf '%s\n' "$SRC1" >"$FIX/dns"
case_run "configured source does not resolve, refused" 10 0 "does not resolve" --apply

incident unreadable
touch "$FIX/$P1/unreadable"
case_run "pod unreadable" 3 0 "could not read $P1" --apply

incident race
# After the first read, orchestrator promotes mysql-1: writable, replicating from nobody.
row 0 0 - - - "$GTID" 0 - >"$FIX/$P1/later"
echo 1 >"$FIX/$P1/later-after"
case_run "failover between checks and change, refused" 10 0 "roles changed" --apply

incident io-fails
touch "$FIX/$P1/fail-io"
case_run "IO restart fails after the first change" 13 2 "restarting the IO thread on $P1 failed" --apply

incident applier-dies
touch "$FIX/$P1/applier-dies"
case_run "applier stops after the restart, not FIXED" 12 2 "not healthy" --apply

incident replica-goes-writable
touch "$FIX/$P1/goes-writable"
case_run "replica writable after the restart, not FIXED" 12 2 "not healthy" --apply

# Reads per pod: 1 = first read, 2 = re-read before the write-enable step,
# 3 = re-read before the IO restart, 4 = final read. later-after=N replaces the state on read N+1.
incident io-goes-on
row 1 1 "$SRC0" ON ON "$GTID" 0 - >"$FIX/$P1/later"
echo 1 >"$FIX/$P1/later-after"
case_run "IO back ON before the changes: no IO restart" 0 1 "FIXED" --apply
must_log "$P0: $SET_RW" "io-goes-on"

incident io-goes-connecting
row 1 1 "$SRC0" CONNECTING ON "$GTID" 0 "$ERRMSG" >"$FIX/$P1/later"
echo 1 >"$FIX/$P1/later-after"
case_run "IO CONNECTING before the first change, refused" 10 0 "is now CONNECTING" --apply

incident io-connecting-after-set
row 1 1 "$SRC0" CONNECTING ON "$GTID" 0 "$ERRMSG" >"$FIX/$P1/later"
echo 2 >"$FIX/$P1/later-after"
case_run "IO CONNECTING after the first change: exit 13" 13 1 "is now CONNECTING" --apply

fixture io-only
s0 0 0 - - - "$GTID" 0 -
s1 1 1 "$SRC0" OFF ON "$GTID" 0 "$ERRMSG"
case_run "primary writable, IO OFF: IO restart only" 0 1 "FIXED" --apply
must_log "$P1: $IO_RESTART" "io-only"

fixture io-only-race
s0 0 0 - - - "$GTID" 0 -
s1 1 1 "$SRC0" OFF ON "$GTID" 0 "$ERRMSG"
row 0 0 - - - "$GTID" 0 - >"$FIX/$P1/later"
echo 2 >"$FIX/$P1/later-after"
case_run "roles change before the only change: exit 10" 10 0 "Nothing changed" --apply

incident reread-fails
echo 2 >"$FIX/$P1/unreadable-after"
case_run "re-read fails after the first change: exit 13" 13 1 "could not re-read the pods after 1 change" --apply

incident gtid-stale
row 1 1 "$SRC0" OFF ON "$GTID,STALE:1" 0 "$ERRMSG" >"$FIX/$P1/later"
echo 1 >"$FIX/$P1/later-after"
case_run "replica GTID set grows past the primary's, refused" 10 0 "no longer a subset" --apply

incident final-read-fails
echo 3 >"$FIX/$P1/unreadable-after"
case_run "final re-read fails after both changes: exit 13" 13 2 "final re-read failed" --apply

fixture io-on-to-off-no-dns
s0 1 1 - - - "$GTID" 0 -
s1 1 1 "$SRC0" ON ON "$GTID" 0 -
row 1 1 "$SRC0" OFF ON "$GTID" 0 "$ERRMSG" >"$FIX/$P1/later"
echo 2 >"$FIX/$P1/later-after"
printf '%s\n' "$SRC1" >"$FIX/dns"
case_run "IO turns OFF after the first change, source does not resolve: exit 13" 13 1 "does not resolve" --apply

fixture io-on-to-off
s0 1 1 - - - "$GTID" 0 -
s1 1 1 "$SRC0" ON ON "$GTID" 0 -
row 1 1 "$SRC0" OFF ON "$GTID" 0 "$ERRMSG" >"$FIX/$P1/later"
echo 2 >"$FIX/$P1/later-after"
case_run "IO turns OFF after the first change: restarted" 0 2 "FIXED" --apply
must_log "$P1: $IO_RESTART" "io-on-to-off"

incident gtid-recheck-fails
row 1 1 "$SRC0" OFF ON "$GTID,QFAIL:1" 0 "$ERRMSG" >"$FIX/$P1/later"
echo 1 >"$FIX/$P1/later-after"
case_run "second GTID comparison fails: exit 10, not a divergence claim" 10 0 "could not compare GTID sets again" --apply

incident recovered
row 0 0 - - - "$GTID" 0 - >"$FIX/$P0/later"
echo 1 >"$FIX/$P0/later-after"
row 1 1 "$SRC0" ON ON "$GTID" 0 - >"$FIX/$P1/later"
echo 1 >"$FIX/$P1/later-after"
case_run "pair recovers before any change: RECOVERED, not FIXED" 0 0 "RECOVERED" --apply

fixture io-only-gtid-stale
s0 0 0 - - - "$GTID" 0 -
s1 1 1 "$SRC0" OFF ON "$GTID" 0 "$ERRMSG"
row 1 1 "$SRC0" OFF ON "$GTID,STALE:1" 0 "$ERRMSG" >"$FIX/$P1/later"
echo 2 >"$FIX/$P1/later-after"
case_run "GTID grows before the only change (IO restart): exit 10" 10 0 "no longer a subset" --apply

fixture io-only-gtid-qfail
s0 0 0 - - - "$GTID" 0 -
s1 1 1 "$SRC0" OFF ON "$GTID" 0 "$ERRMSG"
row 1 1 "$SRC0" OFF ON "$GTID,QFAIL:1" 0 "$ERRMSG" >"$FIX/$P1/later"
echo 2 >"$FIX/$P1/later-after"
case_run "GTID query fails before the only change (IO restart): exit 10" 10 0 "could not compare GTID sets again" --apply

incident gtid-stale-after-set
row 1 1 "$SRC0" OFF ON "$GTID,STALE:1" 0 "$ERRMSG" >"$FIX/$P1/later"
echo 2 >"$FIX/$P1/later-after"
case_run "GTID grows after the write-enable, before the IO restart: exit 13" 13 1 "no longer a subset" --apply

incident two-args
case_run "extra argument" 2 0 "usage:" --apply --dry-run

incident bad-arg
case_run "unknown argument" 2 0 "usage:" --force

incident bad-settle
SETTLE=abc case_run "non-numeric MYSQL_SETTLE, refused before any change" 2 0 "MYSQL_SETTLE" --apply

exit "$fail"
