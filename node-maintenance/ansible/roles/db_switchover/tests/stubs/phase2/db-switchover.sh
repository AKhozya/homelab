#!/usr/bin/env bash
# Scenario stub of db-switchover.sh for test-db-switchover-phase2.sh. Each database command takes
# the next scenario file $SCEN_DIR/<n>, n counting from 1, with key=value lines:
#   rc=<status>      the exit status (default 0)
#   line=<text>      the stdout line; @RUN@ expands to NM_RUN_ID and @W@ to the worker argument.
#                    Without a line key, stdout stays empty
#   raw=<file>       copy this file to stdout byte for byte, in place of line
#   marker=<worker>  write the stop marker $DBSW_STATE_DIR/db-switchover-stop/$NM_RUN_ID naming
#                    <worker>; marker=garbage writes a marker with no worker= line
#   child=1          leave `sleep 30` running with this call's stdout and stderr open; its PID goes
#                    to $SCEN_DIR/child.pid and this call's exit time to $SCEN_DIR/exit.time
# publish-metric takes no scenario file and exits with the content of $SCEN_DIR/publish_rc
# (default 0). Every call appends "<argv> | NM_RUN_ID=<v> DBSW_LOCK_HELD=<v> DBSW_DEADLINE_AT=<v>"
# to $SCEN_DIR/calls.log; a call with no scenario file logs NO-SCENARIO and exits 99.
set -uo pipefail

printf '%s | NM_RUN_ID=%s DBSW_LOCK_HELD=%s DBSW_DEADLINE_AT=%s\n' "$*" "${NM_RUN_ID-<unset>}" \
  "${DBSW_LOCK_HELD-<unset>}" "${DBSW_DEADLINE_AT-<unset>}" >>"$SCEN_DIR/calls.log"
echo "stub db-switchover.sh: $*" >&2

if [[ ${1:-} == publish-metric ]]; then
  exit "$(cat "$SCEN_DIR/publish_rc" 2>/dev/null || echo 0)"
fi

n=$(($(cat "$SCEN_DIR/count" 2>/dev/null || echo 0) + 1))
echo "$n" >"$SCEN_DIR/count"
f="$SCEN_DIR/$n"
if [[ ! -f $f ]]; then
  echo NO-SCENARIO >>"$SCEN_DIR/calls.log"
  exit 99
fi

rc=0 line='' has_line=0 raw='' marker='' child=0
while IFS= read -r kv || [[ -n $kv ]]; do
  k=${kv%%=*}
  v=${kv#*=}
  case $k in
  rc) rc=$v ;;
  line)
    line=$v
    has_line=1
    ;;
  raw) raw=$v ;;
  marker) marker=$v ;;
  child) child=$v ;;
  esac
done <"$f"

if [[ -n $marker ]]; then
  m="$DBSW_STATE_DIR/db-switchover-stop/$NM_RUN_ID"
  if [[ $marker == garbage ]]; then
    printf 'not a marker\n' >"$m"
  else
    printf 'run=%s\nworker=%s\nstate before the takeover\n' "$NM_RUN_ID" "$marker" >"$m"
  fi
fi
if [[ -n $raw ]]; then
  cat "$raw"
elif ((has_line)); then
  line=${line//@RUN@/${NM_RUN_ID-}}
  printf '%s\n' "${line//@W@/${2:-}}"
fi
if ((child)); then
  sleep 30 &
  echo "$!" >"$SCEN_DIR/child.pid"
  printf '%s\n' "${EPOCHREALTIME/[.,]/}" >"$SCEN_DIR/exit.time"
fi
exit "$rc"
