#!/usr/bin/env bash
# Run a list of mutants through mutate.sh, one call per mutant.
#
# Usage
#   mutate-list.sh --list <json> --test <cmd> (--check <cmd> | --no-check)
#                  [--timeout <sec>]
#
#   --timeout goes to each mutate.sh call: it limits one run, not the whole list.
#
#   <json> is an array of objects:
#     {"file": "src/a.ts", "anchor": "x >= 0", "replace": "x > 0", "label": "boundary"}
#   "label" is optional. Anchors and replacements may span lines; each one reaches
#   mutate.sh through --anchor-file / --replace-file, never through the shell.
#
# Only the first call runs the baseline suite. One --test per list, because one
# baseline proves only one suite.
#
# Exit 0 every mutant KILLED
#      1 at least one SURVIVED, and no VOID
#      2 a VOID or another mutate.sh exit stopped the list, or the input is invalid
#
# If mutate.sh exits with anything other than 0 or 1, the list stops. The calls
# after the first skip the baseline. So if the suite starts to fail between calls,
# a later call can report KILLED for a failure the mutant did not cause.
# A SURVIVED does not stop the list, because mutate.sh restores the file before
# it exits 1.

set -euo pipefail

here="$(CDPATH='' cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
MUTATE="$here/mutate.sh"

LIST=""
TEST_CMD=""
CHECK_CMD=""
NO_CHECK=0
CHECK_SET=0
LIMIT=""
LIMIT_SET=0

usage() {
  sed -n '2,26p' "$0" >&2
  exit 2
}

need_val() {
  [[ "$1" -ge 2 ]] || {
    printf '%s needs a value\n' "$2" >&2
    exit 2
  }
}

while [[ $# -gt 0 ]]; do
  case "$1" in
  --list)
    need_val $# "$1"
    LIST="$2"
    shift 2
    ;;
  --test)
    need_val $# "$1"
    TEST_CMD="$2"
    shift 2
    ;;
  --check)
    need_val $# "$1"
    CHECK_CMD="$2"
    CHECK_SET=1
    shift 2
    ;;
  --no-check)
    NO_CHECK=1
    shift
    ;;
  --timeout)
    need_val $# "$1"
    LIMIT="$2"
    LIMIT_SET=1
    shift 2
    ;;
  -h | --help) usage ;;
  *)
    printf 'unknown argument: %s\n' "$1" >&2
    usage
    ;;
  esac
done

[[ -n "$LIST" && -n "$TEST_CMD" ]] || usage
if [[ "$CHECK_SET" == 1 && "$NO_CHECK" == 1 ]]; then
  printf -- '--check and --no-check exclude each other\n' >&2
  exit 2
fi
if [[ -z "$CHECK_CMD" && "$NO_CHECK" == 0 ]]; then
  printf -- '--check <cmd> is required (or pass --no-check for a language with no build step)\n' >&2
  exit 2
fi
[[ -x "$MUTATE" ]] || {
  printf 'no executable mutate.sh next to this script\n' >&2
  exit 2
}

# A relative TMPDIR gets "./", so mktemp cannot read a leading "-" as an option.
TMP_BASE="${TMPDIR:-/tmp}"
case "$TMP_BASE" in
/*) ;;
*) TMP_BASE="./$TMP_BASE" ;;
esac
TMP="$(mktemp -d "$TMP_BASE/mutate-list.XXXXXX")" || exit 2
trap 'rm -rf "$TMP"' EXIT

# Check the whole list before the first run, so a typo in entry 9 does not
# surface after eight suite runs.
if ! COUNT="$(
  python3 -I - "$LIST" "$TMP" <<'PY'
import json, os, sys
path, out = sys.argv[1], sys.argv[2]
def fail(msg):
    print(f"{path}: {msg}", file=sys.stderr)
    sys.exit(2)
try:
    with open(path, encoding="utf-8") as f:
        items = json.load(f)
except (OSError, ValueError) as e:
    fail(f"cannot read the list: {e}")
if not isinstance(items, list) or not items:
    fail("the list must be a non-empty JSON array")
for n, item in enumerate(items, 1):
    if not isinstance(item, dict):
        fail(f"entry {n} is not an object")
    extra = set(item) - {"file", "anchor", "replace", "label"}
    if extra:
        fail(f"entry {n} has unknown keys: {sorted(extra)}")
    for key in ("file", "anchor", "replace"):
        if not isinstance(item.get(key), str):
            fail(f"entry {n} needs a string {key!r}")
    if not item["anchor"]:
        fail(f"entry {n} has an empty anchor")
    if "label" in item and not isinstance(item["label"], str):
        fail(f"entry {n} has a label that is not a string")
    for key in ("file", "label"):
        if "\0" in item.get(key, ""):
            fail(f"entry {n}: {key} holds a NUL byte, which no argument can carry")
    if not os.path.isfile(item["file"]):
        fail(f"entry {n}: no such file: {item['file']}")
    d = os.path.join(out, str(n))
    os.mkdir(d)
    # A leading "./" keeps a name such as "-sample" from reaching cp as an option.
    if not os.path.isabs(item["file"]):
        item["file"] = os.path.join(".", item["file"])
    # file and label end in NUL: bash reads them with read -d '', which keeps
    # trailing newlines that $(<file) would strip.
    for key, end in (("file", "\0"), ("anchor", ""), ("replace", ""), ("label", "\0")):
        if key in item:
            with open(os.path.join(d, key), "w", encoding="utf-8", newline="") as f:
                f.write(item[key] + end)
print(len(items))
PY
)"; then
  exit 2
fi

base=(--test "$TEST_CMD")
if [[ "$NO_CHECK" == 1 ]]; then
  base+=(--no-check)
else
  base+=(--check "$CHECK_CMD")
fi

if [[ "$LIMIT_SET" == 1 ]]; then
  base+=(--timeout "$LIMIT")
fi

killed=0
survived=0
for ((i = 1; i <= COUNT; i++)); do
  d="$TMP/$i"
  if ! IFS= read -r -d '' file <"$d/file"; then
    printf 'cannot read the staged file name for entry %d\n' "$i" >&2
    exit 2
  fi
  args=(--file "$file" --anchor-file "$d/anchor" --replace-file "$d/replace" "${base[@]}")
  if [[ -f "$d/label" ]]; then
    if ! IFS= read -r -d '' label <"$d/label"; then
      printf 'cannot read the staged label for entry %d\n' "$i" >&2
      exit 2
    fi
    args+=(--label "$label")
  fi
  if ((i > 1)); then
    args+=(--no-baseline)
  fi
  rc=0
  "$MUTATE" "${args[@]}" || rc=$?
  case "$rc" in
  0) killed=$((killed + 1)) ;;
  1) survived=$((survived + 1)) ;;
  *)
    printf 'STOPPED  at entry %d of %d (mutate.sh exit %d); %d killed, %d survived, %d not run\n' \
      "$i" "$COUNT" "$rc" "$killed" "$survived" "$((COUNT - i))"
    exit 2
    ;;
  esac
done

printf 'DONE  %d killed, %d survived\n' "$killed" "$survived"
if ((survived > 0)); then
  exit 1
fi
exit 0
