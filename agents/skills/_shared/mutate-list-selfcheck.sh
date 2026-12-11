#!/usr/bin/env bash
# The cases that call the real mutate.sh count suite runs through a file the test
# command appends to: one baseline plus one run per mutant that reached the suite.
set -uo pipefail
exec </dev/null

here="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ml="$here/mutate-list.sh"
[[ -x "$ml" && -x "$here/mutate.sh" ]] || {
  echo "no executable mutate-list.sh and mutate.sh next to this script" >&2
  exit 2
}
tmp_base="${TMPDIR:-/tmp}"
case "$tmp_base" in
/*) ;;
*) tmp_base="./$tmp_base" ;;
esac
tmp=$(mktemp -d "$tmp_base/mutate-list-selfcheck.XXXXXX") || exit 2
tmp=$(CDPATH='' cd -- "$tmp" && pwd -P) || exit 2
# The scripts under test call mktemp, so a relative TMPDIR must not follow the cd.
export TMPDIR="$tmp"
trap 'rm -rf "$tmp"' EXIT
# Relative paths from here on keep the temp path out of shell source and JSON.
cd "$tmp" || exit 2
pass=0 fail=0

printf 'alpha\nbeta\ngamma\n' >target.txt
# "delta" occurs twice, so an anchor cut to its first line matches two places.
printf 'delta\nepsilon\ndelta\n' >second.txt
printf 'zeta\n' >$'conf\n'
printf 'alpha\n' >conf
printf 'theta\n' >-sample
mkdir originals
cp -- target.txt second.txt $'conf\n' conf -sample originals/
# The suite checks alpha, beta and epsilon only, so other mutants survive.
suite='echo run >>runs; grep -qx alpha target.txt && grep -qx beta target.txt && grep -qx epsilon second.txt'

restored() {
  local f
  for f in target.txt second.txt $'conf\n' conf -sample; do
    cmp -s -- "$f" "originals/$f" || return 1
  done
}
# EMPTY wants no stdout; grep cannot match an empty file.
out_ok() {
  if [[ $1 == EMPTY ]]; then
    [[ ! -s out ]]
  else
    grep -Eq -- "$1" out
  fi
}
bad() {
  fail=$((fail + 1))
  printf 'FAIL %s\n' "$1"
}
# check <name> <want exit> <want runs> <stdout pattern or EMPTY> <args...>
check() {
  local name=$1 wantrc=$2 wantruns=$3 pattern=$4 rc=0 runs
  shift 4
  : >runs
  "$ml" "$@" >out 2>err || rc=$?
  runs=$(wc -l <runs | tr -d ' ')
  if [[ $rc -eq $wantrc && $runs -eq $wantruns ]] && out_ok "$pattern" && restored; then
    pass=$((pass + 1))
    printf 'ok   %s\n' "$name"
  else
    bad "$name: rc=$rc runs=$runs"
    sed 's/^/     out: /' out
    sed 's/^/     err: /' err | awk 'NR<=8'
  fi
}
list() { printf '%s' "$1" >list.json; }
run() { check "$@" --list list.json --test "$suite" --no-check; }

list '[{"file":"target.txt","anchor":"alpha","replace":"ALPHA","label":"m1"},
       {"file":"target.txt","anchor":"beta","replace":"BETA","label":"m2"}]'
run "all killed: baseline once, exit 0" 0 3 '^DONE  2 killed, 0 survived$'
mkdir -- -scratch
TMPDIR=-scratch run "a relative TMPDIR that starts with - is not an option" 0 3 '^DONE  2 killed, 0 survived$'

list '[{"file":"target.txt","anchor":"gamma","replace":"GAMMA","label":"m1"},
       {"file":"target.txt","anchor":"alpha","replace":"ALPHA","label":"m2"}]'
run "a survivor does not stop the list, exit 1" 1 3 '^DONE  1 killed, 1 survived$'

list '[{"file":"target.txt","anchor":"alpha","replace":"ALPHA","label":"m1"},
       {"file":"target.txt","anchor":"omega","replace":"X","label":"m2"},
       {"file":"target.txt","anchor":"beta","replace":"BETA","label":"m3"}]'
run "a VOID stops the list, later entries never run" 2 2 '^STOPPED  at entry 2 of 3 .*1 killed, 0 survived, 1 not run$'
grep -q m3 out && bad "entry 3 ran after the VOID"

# A first-line cut of the anchor matches two places (VOID); a first-line cut of
# the replacement removes epsilon (KILLED). Only the whole text gives SURVIVED.
list '[{"file":"second.txt","anchor":"delta\nepsilon","replace":"x\nepsilon","label":"m1"}]'
run "multi-line anchor and replacement reach mutate.sh whole" 1 2 '^SURVIVED  m1$'

list '[{"file":"target.txt","anchor":"gamma","replace":"GAMMA"}]'
run "no label: mutate.sh names the file and anchor" 1 2 '^SURVIVED  \./target\.txt: gamma$'

list '[{"file":"target.txt","anchor":"gamma","replace":"GAMMA","label":"\n"}]'
run "a newline-only label stays a label" 1 2 '^SURVIVED  $'
grep -q target.txt out && bad "the newline-only label fell back to the default"

list '[{"file":"conf\n","anchor":"zeta","replace":"ZETA","label":"m1"}]'
run "a trailing newline in a file name is kept" 1 2 '^SURVIVED  m1$'

list '[{"file":"-sample","anchor":"theta","replace":"THETA","label":"m1"}]'
run "a file name that starts with - is not an option" 1 2 '^SURVIVED  m1$'

list '[{"file":"target.txt","anchor":"gamma","replace":"GAMMA","label":"m1"}]'
check "a red baseline stops at entry 1" 2 1 '^STOPPED  at entry 1 of 1' \
  --list list.json --test 'echo run >>runs; false' --no-check
check "--check reaches mutate.sh: a failing check stops at entry 1" 2 1 '^STOPPED  at entry 1 of 1' \
  --list list.json --test "$suite" --check false
check "the runner rejects --check with --no-check" 2 0 EMPTY \
  --list list.json --test "$suite" --check true --no-check
check "the runner rejects an empty --check with --no-check" 2 0 EMPTY \
  --list list.json --test "$suite" --check '' --no-check
check "--check or --no-check is required" 2 0 EMPTY --list list.json --test "$suite"

list '[{"file": '
run "malformed JSON: exit 2, no run" 2 0 EMPTY
list '[]'
run "empty list: exit 2, no run" 2 0 EMPTY
list '[{"file":"target.txt","anchor":"alpha"}]'
run "missing replace: exit 2, no run" 2 0 EMPTY
list '[{"file":"target.txt","anchor":"","replace":"x"}]'
run "empty anchor: exit 2, no run" 2 0 EMPTY
list '[{"file":"target.txt","anchor":"alpha","replace":"x","extra":1}]'
run "unknown key: exit 2, no run" 2 0 EMPTY
list '[{"file":"target.txt","anchor":"alpha","replace":"x","label":"a\u0000b"}]'
run "a NUL in a label: exit 2, no run" 2 0 EMPTY
list '[{"file":"target.txt","anchor":"alpha","replace":"ALPHA"},
       {"file":"missing.txt","anchor":"a","replace":"b"}]'
run "a missing file in entry 2 stops before any run" 2 0 EMPTY

# The stand-in mutate.sh exits with the code its label names. The real script
# returns 3 or 130 only on a crash or a signal. A label "rm-file" or "rm-label"
# makes the stand-in empty that staged file of the next entry. The file stays, so
# the runner reads it, and read -d '' fails at the end before any NUL.
mkdir fake
cp "$ml" fake/mutate-list.sh
cat >fake/mutate.sh <<'EOF'
#!/usr/bin/env bash
while [[ $# -gt 0 ]]; do
  [[ $1 == --label ]] && label=$2
  [[ $1 == --anchor-file ]] && anchor=$2
  shift
done
echo "$label" >>ran
echo "FAKE  $label"
case $label in
rm-*)
  : >"$(dirname "$anchor")/../2/${label#rm-}"
  exit 0
  ;;
esac
exit "${label#rc}"
EOF
chmod +x fake/mutate.sh
for code in 3 130; do
  : >ran
  list "[{\"file\":\"target.txt\",\"anchor\":\"a\",\"replace\":\"b\",\"label\":\"rc0\"},
         {\"file\":\"target.txt\",\"anchor\":\"a\",\"replace\":\"b\",\"label\":\"rc$code\"},
         {\"file\":\"target.txt\",\"anchor\":\"a\",\"replace\":\"b\",\"label\":\"rc0\"}]"
  rc=0
  fake/mutate-list.sh --list list.json --test true --no-check >out 2>err || rc=$?
  if [[ $rc -eq 2 && $(wc -l <ran | tr -d ' ') -eq 2 ]] &&
    grep -q "^STOPPED  at entry 2 of 3 (mutate.sh exit $code)" out; then
    pass=$((pass + 1))
    printf 'ok   %s\n' "mutate.sh exit $code stops the list"
  else
    bad "mutate.sh exit $code: rc=$rc ran=$(tr '\n' ' ' <ran)"
  fi
done

for staged in file label; do
  : >ran
  list "[{\"file\":\"target.txt\",\"anchor\":\"a\",\"replace\":\"b\",\"label\":\"rm-$staged\"},
         {\"file\":\"target.txt\",\"anchor\":\"a\",\"replace\":\"b\",\"label\":\"rc0\"}]"
  rc=0
  fake/mutate-list.sh --list list.json --test true --no-check >out 2>err || rc=$?
  if [[ $rc -eq 2 && $(wc -l <ran | tr -d ' ') -eq 1 ]] && grep -q "cannot read the staged" err; then
    pass=$((pass + 1))
    printf 'ok   %s\n' "an empty staged $staged (no NUL before the end) stops with exit 2"
  else
    bad "empty staged $staged (no NUL before the end): rc=$rc ran=$(tr '\n' ' ' <ran)"
  fi
done

printf '%d passed, %d failed\n' "$pass" "$fail"
[[ $fail -eq 0 ]]
