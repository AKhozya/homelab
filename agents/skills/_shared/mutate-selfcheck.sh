#!/usr/bin/env bash
# $F reaches the suite through the environment, so a quote in a file name cannot
# break the suite command.
set -uo pipefail
exec </dev/null

here="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
m="$here/mutate.sh"
[[ -x "$m" ]] || {
  echo "no executable mutate.sh next to this script" >&2
  exit 2
}
base=${TMPDIR:-/tmp}
[[ $base == /* ]] || base="./$base"
tmp=$(mktemp -d "$base/mutate-selfcheck.XXXXXX") || exit 2
tmp=$(CDPATH='' cd -- "$tmp" && pwd -P) || exit 2
# mutate.sh calls mktemp, so a relative TMPDIR must not follow the cd.
export TMPDIR="$tmp"
trap 'chmod -R u+w "$tmp" 2>/dev/null; rm -rf "$tmp"' EXIT
cd "$tmp" || exit 2
pass=0 fail=0

printf 'alpha\ngamma\n' >original
# $F expands in the suite's shell, not here. "./" keeps grep from reading "-" as
# standard input.
# shellcheck disable=SC2016
suite='echo run >>runs; grep -qx alpha -- "./$F"'
# The check passes only on the mutant, so a check that runs before the mutation
# fails. $F expands in the check's shell.
# shellcheck disable=SC2016
marked_check='echo check >>checks; grep -qx ALPHA -- "./$F"'
export F

ok() {
  pass=$((pass + 1))
  printf 'ok   %s\n' "$1"
}
bad() {
  fail=$((fail + 1))
  printf 'FAIL %s\n' "$1"
  sed 's/^/     out: /' out
  sed 's/^/     err: /' err | awk 'NR<=8'
}
lines() { wc -l <"$1" | tr -d ' '; }
# If stdout must be empty, test its size: grep needs a line to match.
out_ok() {
  if [[ $1 == EMPTY ]]; then
    [[ ! -s out ]]
  else
    grep -Eq -- "$1" out
  fi
}
# check <name> <file> <want exit> <want runs> <want checks> <stdout pattern> <args...>
# The file stays a bare name in this folder: a name that starts with "-" or "="
# must reach mutate.sh as the caller typed it.
check() {
  local name=$1 f=$2 wantrc=$3 wantruns=$4 wantchecks=$5 pattern=$6 rc=0
  shift 6
  cp -- original "$f"
  : >runs
  : >checks
  F="$f" "$m" --file "$f" --test "$suite" "$@" >out 2>err || rc=$?
  if [[ $rc -eq $wantrc && $(lines runs) -eq $wantruns && $(lines checks) -eq $wantchecks ]] &&
    out_ok "$pattern" && cmp -s -- "./$f" original; then
    ok "$name"
  else
    bad "$name: rc=$rc runs=$(lines runs) checks=$(lines checks)"
  fi
}

check "a covered mutant is KILLED" plain.txt 0 2 0 '^KILLED ' \
  --anchor alpha --replace ALPHA --no-check
check "an uncovered mutant SURVIVES" plain.txt 1 2 0 '^SURVIVED ' \
  --anchor gamma --replace GAMMA --no-check
check "--check alone runs the check once, on the mutant" plain.txt 0 2 1 '^KILLED ' \
  --anchor alpha --replace ALPHA --check "$marked_check"
check "a file name that starts with - is not an option" -sample 0 2 0 '^KILLED ' \
  --anchor alpha --replace ALPHA --no-check
check "a file named - is not standard input" - 0 2 0 '^KILLED ' \
  --anchor alpha --replace ALPHA --no-check
check "a quote in a file name" "O'Brien" 0 2 0 '^KILLED ' \
  --anchor alpha --replace ALPHA --no-check
check "--check with --no-check is rejected before any run" plain.txt 2 0 0 EMPTY \
  --anchor alpha --replace ALPHA --check "$marked_check" --no-check
check "an empty --check with --no-check is rejected" plain.txt 2 0 0 EMPTY \
  --anchor alpha --replace ALPHA --check '' --no-check
printf alpha >./-anchor
printf ALPHA >./-replace
check "anchor and replacement files whose names start with -" plain.txt 0 2 0 '^KILLED ' \
  --anchor-file -anchor --replace-file -replace --no-check
mkdir ./-scratch
TMPDIR=-scratch check "a relative TMPDIR that starts with -" plain.txt 0 2 0 '^KILLED ' \
  --anchor alpha --replace ALPHA --no-check

# The suite signals mutate.sh, then passes: the trap must not turn that pass into exit 0.
# A background job without job control inherits an ignored SIGINT, and bash cannot trap
# a signal ignored at entry, so python resets each disposition before it runs mutate.sh.
dfl='import os, signal, sys
for s in (signal.SIGINT, signal.SIGPIPE, signal.SIGTERM):
    signal.signal(s, signal.SIG_DFL)
os.execv(sys.argv[1], sys.argv[1:])'
for sig in INT:130 PIPE:141 TERM:143; do
  cp -- original plain.txt
  rc=0
  python3 -I -c "$dfl" "$m" --file plain.txt --anchor alpha --replace ALPHA --no-check --no-baseline \
    --test "kill -${sig%%:*} \"\$PPID\"; exit 0" >out 2>err || rc=$?
  if [[ $rc -eq ${sig#*:} ]] && cmp -s -- plain.txt original && [[ ! -s out ]]; then
    ok "${sig%%:*} during the suite exits ${sig#*:} with the file restored"
  else
    bad "${sig%%:*} during the suite: rc=$rc"
  fi
done

# The suite removes write permission from the file and from the folder: cp -f can
# replace a read-only file by unlinking it, but not inside a read-only folder.
# Each printed command must restore the file in bash and in zsh, where a bare
# "=ls" operand expands to the path of ls.
if [[ $(id -u) -eq 0 ]]; then
  echo "skip failed-restore cases: root ignores read-only modes"
else
  for name in "my file.txt" "=ls"; do
    mkdir lock
    cp -- original "lock/$name"
    rc=0
    (cd lock && "$m" --file "$name" --anchor alpha --replace ALPHA --no-check \
      --no-baseline --test "chmod a-w -- \"\$PWD/$name\" \"\$PWD\"; false") \
      >out 2>err || rc=$?
    chmod u+w lock "lock/$name"
    recover=$(sed -n 's/^  recover with:   //p' err)
    restored=1
    for sh in bash zsh; do
      printf 'ALPHA\ngamma\n' >"lock/$name"
      (cd lock && "$sh" -c "$recover") >/dev/null 2>&1 || restored=0
      cmp -s -- "lock/$name" original || restored=0
    done
    if [[ $rc -eq 2 && $restored -eq 1 ]] && grep -q '^VOID  restore failed' out; then
      ok "a failed restore prints a command that works in bash and zsh: $name"
    else
      bad "failed restore of $name: rc=$rc recover=[$recover]"
    fi
    rm -rf lock
  done
fi

printf '%d passed, %d failed\n' "$pass" "$fail"
[[ $fail -eq 0 ]]
