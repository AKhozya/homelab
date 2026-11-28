#!/usr/bin/env bash
set -euo pipefail

# Checks codex-hygiene.sh against fake brokers: bash processes whose argv
# matches BROKER_RE. It runs on macOS (ps and lsof) and on Linux (/proc).
#
# Every sweep sets CODEX_HYGIENE_ARGV_PREFIX to this run's temp directory, so it
# can reach only this run's fakes. HOME points at an empty directory, so the
# sweep reads and changes no real job record.

here="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
hyg="$here/codex-hygiene.sh"
[[ -x "$hyg" ]] || {
  echo "no executable codex-hygiene.sh next to this script" >&2
  exit 2
}

tmp="$(mktemp -d "${TMPDIR:-/tmp}/codex-hygiene-selfcheck.XXXXXX")"
tmp="$(CDPATH='' cd -P -- "$tmp" && pwd -P)"
# Only jobs that bash still sees running: a pid the sweep killed and bash
# reaped may belong to another process by now.
cleanup() {
  local live
  live="$(jobs -rp)"
  # shellcheck disable=SC2086  # one pid per word
  [[ -z $live ]] || kill -KILL $live 2>/dev/null || true
  wait 2>/dev/null || true
  rm -rf "$tmp"
}
trap cleanup EXIT
mkdir -p "$tmp/home"

pass=0
fail=0
check() {
  local name="$1" want="$2" got="$3"
  if [[ "$want" == "$got" ]]; then
    printf 'ok   %-44s %s\n' "$name" "$got"
    pass=$((pass + 1))
  else
    printf 'FAIL %-44s want=%s got=%s\n' "$name" "$want" "$got"
    fail=$((fail + 1))
  fi
}

# fake <name> <argv0>: starts bash with that argv0 and no arguments, in
# $tmp/<name>, and sets $fake_pid. Bash reads its script from a FIFO that a
# writer holds open, so the argv stays exactly argv0 and the process waits.
fake() {
  local d="$tmp/$1"
  mkdir -p "$d"
  mkfifo "$tmp/$1.fifo"
  (cd "$d" && exec -a "$2" bash <"$tmp/$1.fifo") &
  fake_pid=$!
  sleep 600 >"$tmp/$1.fifo" &
}
alive() { kill -0 "$1" 2>/dev/null && echo alive || echo gone; }
sweep() { HOME="$tmp/home" CODEX_HYGIENE_ARGV_PREFIX="$tmp/" "$hyg" "$@" 2>&1; }
line_for() { grep -E "broker pid $1( |$)" | head -1 | awk '{print $1}'; }

# A broker whose working directory is gone is STALE. The argv ends in
# codex-code-mode-host, which BROKER_RE anchors at the end.
fake stale "$tmp/bin/codex-code-mode-host"
stale_pid=$fake_pid
fake live "$tmp/live/app-server-broker.mjs serve"
live_pid=$fake_pid
fake outside "outside$tmp/bin/codex-code-mode-host"
outside_pid=$fake_pid
sleep 2
rmdir "$tmp/stale" "$tmp/outside"

fake "nl"$'\n' "$tmp/nl/app-server-broker.mjs serve"
nl_pid=$fake_pid
out="$(sweep)"
check "dry run: stale broker" STALE "$(line_for "$stale_pid" <<<"$out")"
check "dry run: live broker" LIVE "$(line_for "$live_pid" <<<"$out")"
check "dry run: live broker age reads 0h" yes "$(grep -E "broker pid $live_pid +age 0h +cwd $tmp/live\$" <<<"$out" >/dev/null && echo yes || echo no)"
o="$(line_for "$outside_pid" <<<"$out" || true)"
check "dry run: out-of-scope broker unlisted" none "${o:-none}"
check "dry run: nothing killed" alive "$(alive "$stale_pid")"

# With a 0-hour limit and no running job, an old broker with a live directory
# is IDLE. The broker is 2 seconds old, so the age must read above 0.
out="$(sweep --max-age-hours 0)"
check "dry run, 0h limit: live broker is idle" IDLE "$(line_for "$live_pid" <<<"$out")"

out="$(sweep --apply --max-age-hours 999999)" && rc=0 || rc=$?
check "apply: rc" 0 "$rc"
check "apply: stale broker killed" yes "$(grep -qE "^KILLED +broker pid $stale_pid \\(STALE\\)" <<<"$out" && echo yes || echo no)"
check "apply: stale broker is gone" gone "$(alive "$stale_pid")"
check "apply: live broker kept" alive "$(alive "$live_pid")"
check "apply: out-of-scope stale broker kept" alive "$(alive "$outside_pid")"
check "apply: broker in a newline-named directory kept" alive "$(alive "$nl_pid")"

# The sweep never kills its own ancestor. The fake broker runs the sweep as a
# child; the commands after it keep bash from exec'ing into it and pass on its
# status. macOS pgrep leaves its ancestors out of the match, so there the
# broker gets no line at all.
mkdir -p "$tmp/selfdir"
(cd "$tmp/selfdir" && exec -a "$tmp/selfdir/app-server-broker.mjs serve" bash -c \
  'HOME="$1" CODEX_HYGIENE_ARGV_PREFIX="$2" "$3" --max-age-hours 0 >"$4" 2>&1; s=$?; exit "$s"' \
  _ "$tmp/home" "$tmp/" "$hyg" "$tmp/self.out") && rc=0 || rc=$?
check "ancestor case: sweep rc" 0 "$rc"
self_line="$(grep -E "cwd $tmp/selfdir\$" "$tmp/self.out" | awk '{print $1}' || true)"
want=none
[[ -r /proc/$$/stat ]] && want=SELF
check "an ancestor broker is SELF or unlisted" "$want" "${self_line:-none}"

# On Linux the age needs CLK_TCK. If getconf gives none, the sweep stops.
if [[ -r /proc/$$/stat ]]; then
  mkdir -p "$tmp/badbin"
  printf '#!/bin/sh\nexit 0\n' >"$tmp/badbin/getconf"
  chmod 755 "$tmp/badbin/getconf"
  PATH="$tmp/badbin:$PATH" sweep >"$tmp/clk.out" && rc=0 || rc=$?
  check "no CLK_TCK: rc" 2 "$rc"
  check "no CLK_TCK: message" yes "$(grep -qF 'cannot read CLK_TCK' "$tmp/clk.out" && echo yes || echo no)"
fi

printf '\n%s passed, %s failed\n' "$pass" "$fail"
[[ $fail -eq 0 ]]
