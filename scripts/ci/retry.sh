# shellcheck shell=bash
# Source this file. retry <command...>: run the command until it succeeds, at most once more than
# RETRY_DELAYS has entries. Each entry is a wait in seconds. Returns the last attempt's status.
#
# For downloads only: a registry or GitHub can refuse a request that it accepts seconds later.
retry() {
  local attempt=1 rc delay
  # The unquoted list is meant to split into one word per wait.
  # shellcheck disable=SC2086
  for delay in ${RETRY_DELAYS-5 15} last; do
    rc=0
    "$@" || rc=$?
    [ "$rc" -ne 0 ] || return 0
    [ "$delay" != last ] || break
    echo "retry: attempt $attempt failed with exit $rc, next in ${delay}s: $*" >&2
    attempt=$((attempt + 1))
    sleep "$delay"
  done
  return "$rc"
}
