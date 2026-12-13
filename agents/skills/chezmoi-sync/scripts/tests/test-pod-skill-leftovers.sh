#!/usr/bin/env bash
# Tests pod-skill-leftovers.sh on the Mac: --local cases against a disposable home and source,
# and pod cases through a stub kubectl that runs the received script locally.
# Usage: test-pod-skill-leftovers.sh [case-name...]   (no name: every case)
#        VERBOSE=1 prints the output of failed cases; VERBOSE=all of every case
# Env: DOTFILES_SOURCE, the dotfiles repo that holds the Batch A commit (default ~/.local/share/chezmoi)
# Exit: 0 every case passed | 1 a case failed | 2 the fixture could not be built
set -euo pipefail

HERE="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
SUT="$HERE/../pod-skill-leftovers.sh"
[[ -e "$SUT" ]] || SUT="$HERE/../executable_pod-skill-leftovers.sh"
printf 'testing %s\n' "$SUT"

BATCH_A=4ad11a1a7d3082dd4839499271d9cba046160006
DOTFILES="${DOTFILES_SOURCE:-$HOME/.local/share/chezmoi}"
REAL_GIT="$(command -v git)"
REAL_CHEZMOI="$(command -v chezmoi)"
REAL_BASH="$(command -v bash)"
REAL_FIND="$(command -v find)"
REAL_CAT="$(command -v cat)"
REAL_WC="$(command -v wc)"
REAL_PERL="$(command -v perl)"
REAL_DATE="$(command -v date)"
REAL_MKTEMP="$(command -v mktemp)"
export REAL_GIT REAL_CHEZMOI REAL_FIND REAL_CAT REAL_WC REAL_PERL REAL_DATE REAL_MKTEMP
# A caller's exported values would change the --wait cases.
unset LEFTOVER_WAIT_POLL LEFTOVER_WAIT_LIMIT KSTUB_MKTEMP_BLOCK KSTUB_CATCHUP_AT KSTUB_CATCHUP_TO \
  KSTUB_PUSH_AT KSTUB_MOVE_AFTER KSTUB_PODS_AFTER KSTUB_PROBE_RC KSTUB_PROBE_FMT KSTUB_PROBE_COST \
  KSTUB_MAX_PROBES KSTUB_CLOCK_TICK KSTUB_CLOCK_FAIL_AT STUB_WC_FAIL_CALL

BLOCK20=(
  .agents/skills/_shared/tests
  .agents/skills/autofix
  .agents/skills/code-review
  .agents/skills/codex-review-dispatch
  .agents/skills/find-skills
  .agents/skills/gitops-verify/scripts/check-kyverno.sh
  .agents/skills/k3s-upgrade/scripts
  .agents/skills/monitoring-check/scripts/check-kyverno.sh
  .agents/skills/secrets-rotation/reference-home-assistant-dsn.md
  .claude/skills/autofix
  .claude/skills/code-review
  .claude/skills/find-skills
  .claude/skills/homelab-gitops-patterns.md
  .claude/skills/rebuilderd-progress
  .claude/skills/skillopt-sleep-learned
  .codex/skills/android-cli
  .codex/skills/autofix
  .codex/skills/code-review
  .codex/skills/find-skills
  .claude/skills/learned
)
OPENER='{{ if eq .chezmoi.os "linux" }}'
LABEL='diagnostic only: rerun before any edit'
INCOMPLETE='check failed: incomplete response from the pod'

ROOT="$(mktemp -d)"
cleanup() {
  chmod -R u+rwx "$ROOT" 2>/dev/null || true
  rm -rf "$ROOT"
}
trap cleanup EXIT

export HOME="$ROOT/machome" TMPDIR="$ROOT/tmp"
export GIT_CONFIG_GLOBAL="$ROOT/gitconfig" GIT_CONFIG_NOSYSTEM=1
mkdir -p "$HOME" "$TMPDIR" "$ROOT/cases"
git config --file "$GIT_CONFIG_GLOBAL" user.name test
git config --file "$GIT_CONFIG_GLOBAL" user.email test@example.invalid
git config --file "$GIT_CONFIG_GLOBAL" commit.gpgsign false
git config --file "$GIT_CONFIG_GLOBAL" init.defaultBranch master

fixture_fail() {
  printf 'fixture: %s\n' "$1" >&2
  exit 2
}

# --- stubs -------------------------------------------------------------------------------

mkdir -p "$ROOT/stub-kubectl" "$ROOT/stub-chezmoi" "$ROOT/stub-git" "$ROOT/stub-rm" "$ROOT/stub-find" \
  "$ROOT/stub-cat" "$ROOT/stub-bash" "$ROOT/stub-wc" "$ROOT/stub-wait" "$ROOT/stub-mktemp"
# A probe is an exec of a bare `bash -s`: --wait reads the pod's HEAD with it. After the raw line of
# each exec, the stub logs `probe` or `full`, so `events` can order them. Fixture commands write
# to $KSTUB_LOG.fixture, so their output never reaches the probe's answer.
cat >"$ROOT/stub-kubectl/kubectl" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
{ printf '%s ' "$@" && printf '\n'; } >>"$KSTUB_LOG" || exit 98
probes() { cat "$KSTUB_LOG.probes" 2>/dev/null || printf '0\n'; }
clock_add() {
  local c
  c="$(cat "$KSTUB_CLOCK")" || exit 98
  printf '%s\n' "$((c + $1))" >"$KSTUB_CLOCK" || exit 98
}
push_new() { # push_new <n>: pushes a new commit to the pod checkout's origin; writes its ID to $KSTUB_PUSHED
  local bare c="$KSTUB_LOG.clone.$1"
  {
    bare="$("$REAL_GIT" -C "$POD_SRC" remote get-url origin)" &&
      "$REAL_GIT" clone -q "$bare" "$c" &&
      printf '%s\n' "$1" >"$c/pushed-$1.txt" &&
      "$REAL_GIT" -C "$c" add . &&
      "$REAL_GIT" -C "$c" commit -q -m "pushed $1" &&
      "$REAL_GIT" -C "$c" push -q origin HEAD:refs/heads/master &&
      "$REAL_GIT" -C "$c" rev-parse HEAD >"$KSTUB_PUSHED"
  } >>"$KSTUB_LOG.fixture" 2>&1
}
probe() {
  local n to rc
  POD_SRC="$KSTUB_HOME/.local/share/chezmoi"
  n=$(($(probes) + 1))
  printf '%s\n' "$n" >"$KSTUB_LOG.probes" || exit 98
  printf 'probe\n' >>"$KSTUB_LOG" || exit 98
  if ((n > ${KSTUB_MAX_PROBES:-20})); then
    cat >/dev/null
    exit 96
  fi
  if [[ "${KSTUB_CATCHUP_AT:-}" == "$n" ]]; then
    to="$KSTUB_CATCHUP_TO"
    if [[ "$to" == pushed ]]; then to="$(cat "$KSTUB_PUSHED")" || exit 98; fi
    "$REAL_GIT" -C "$POD_SRC" reset -q --hard "$to" >>"$KSTUB_LOG.fixture" 2>&1 || exit 98
  fi
  if [[ "${KSTUB_PUSH_AT:-}" == "$n" ]]; then push_new "$n" || exit 98; fi
  if [[ -n "${KSTUB_PROBE_RC:-}${KSTUB_PROBE_FMT:-}" ]]; then
    cat >/dev/null
    # shellcheck disable=SC2059 # the format holds the escapes the case asks for
    printf "${KSTUB_PROBE_FMT:-}"
    rc="${KSTUB_PROBE_RC:-0}"
  else
    env HOME="$KSTUB_HOME" bash -s
    rc=$?
  fi
  clock_add "${KSTUB_PROBE_COST:-0}"
  if [[ "${KSTUB_MOVE_AFTER:-}" == "$n" ]]; then
    {
      printf 'moved\n' >"$POD_SRC/moved-$n.txt" &&
        "$REAL_GIT" -C "$POD_SRC" add "moved-$n.txt" &&
        "$REAL_GIT" -C "$POD_SRC" commit -q -m "moved $n"
    } >>"$KSTUB_LOG.fixture" 2>&1 || exit 98
  fi
  exit "$rc"
}
case "${1:-}" in
get)
  if [[ "${KSTUB_GET_RC:-0}" != 0 ]]; then exit "$KSTUB_GET_RC"; fi
  if [[ -n "${KSTUB_PODS_AFTER:-}" ]] && (($(probes) >= ${KSTUB_PODS_AFTER%%:*})); then
    cat "${KSTUB_PODS_AFTER#*:}" || exit 98
  else
    cat "$KSTUB_PODS" || exit 98
  fi
  exit 0
  ;;
exec)
  cmd=("$@")
  while ((${#cmd[@]})) && [[ "${cmd[0]}" != -- ]]; do cmd=("${cmd[@]:1}"); done
  if ((${#cmd[@]} == 3)) && [[ "${cmd[1]}" == bash && "${cmd[2]}" == -s ]]; then
    want=(exec -i -n claude-telegram claude-telegram-56c8bf4687-n8zdz -c sync -- bash -s)
    if [[ "$(printf '%q ' "$@")" != "$(printf '%q ' "${want[@]}")" ]]; then
      printf 'stub kubectl: unexpected probe command: %s\n' "$*" >&2
      exit 97
    fi
    probe
  fi
  printf 'full\n' >>"$KSTUB_LOG"
  if [[ "${KSTUB_EXEC:-run}" == canned ]]; then
    cat >/dev/null
    if [[ -f "${KSTUB_OUT:-}" ]]; then cat "$KSTUB_OUT"; fi
    if [[ -f "${KSTUB_ERR:-}" ]]; then cat "$KSTUB_ERR" >&2; fi
    exit "${KSTUB_RC:-0}"
  fi
  while (($#)) && [[ "$1" != -- ]]; do shift; done
  shift
  if (($# != 4)) || [[ "$1" != env || "$2" != EXPECTED=* || "$3" != bash || "$4" != -s ]]; then
    printf 'stub kubectl: unexpected exec command: %s\n' "$*" >&2
    exit 97
  fi
  exec env HOME="$KSTUB_HOME" PATH="${KSTUB_POD_PATH:+$KSTUB_POD_PATH:}$PATH" \
    TMPDIR="${KSTUB_POD_TMPDIR:-$TMPDIR}" "$@"
  ;;
esac
exit 99
STUB

cat >"$ROOT/stub-chezmoi/chezmoi" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
sub=
dest=
prev=
for a in "$@"; do
  if [[ "$prev" == --destination ]]; then dest="$a"; fi
  prev="$a"
  case "$a" in unmanaged | managed | target-path)
    sub="$a"
    break
    ;;
  esac
done
case "${STUB_CHEZMOI_MODE:-}:$sub" in
fail-unmanaged:unmanaged | fail-managed:managed) exit 1 ;;
rm-after-unmanaged:unmanaged)
  "$REAL_CHEZMOI" "$@"
  rc=$?
  rm -rf -- "$STUB_RM_PATH"
  exit "$rc"
  ;;
commit-before-unmanaged:unmanaged)
  printf 'moved\n' >"$STUB_SRC/moved.txt"
  "$REAL_GIT" -C "$STUB_SRC" add moved.txt && "$REAL_GIT" -C "$STUB_SRC" commit -q -m moved || exit 98
  ;;
x-then-fail-newline:target-path)
  for a in "$@"; do
    if [[ "$a" == *$'\n'* ]]; then
      printf '%s/.agents/skills/find-skills\nx' "$dest"
      exit 1
    fi
  done
  ;;
unreadable:*) # The stub breaks the list named $STUB_UNREADABLE as the find stub does.
  "$REAL_CHEZMOI" "$@"
  rc=$?
  for f in "$TMPDIR"/pod-skill-leftovers.*/"$STUB_UNREADABLE"; do
    if [[ ! -f "$f" ]]; then continue; fi
    case "${STUB_LIST_MODE:-write-only}" in
    write-only) chmod 200 "$f" ;;
    folder) rm -f "$f" && mkdir "$f" ;;
    unfinished) printf 'unfinished' >>"$f" ;;
    stray-nul) printf '\0' >>"$f" ;;
    esac
  done
  exit "$rc"
  ;;
esac
exec "$REAL_CHEZMOI" "$@"
STUB

# STUB_UNREADABLE names one of the pod part's temp lists. After the real find has written it, the
# stub breaks it as STUB_LIST_MODE says. In write-only mode, the stub makes the open fail. In
# folder mode, the stub puts a folder there, which opens and then fails the read. In unfinished
# mode, the stub adds a last record without its delimiter. In stray-nul mode (chezmoi stub only),
# the stub adds one NUL byte after the last record.
cat >"$ROOT/stub-find/find" <<'STUB'
#!/usr/bin/env bash
"$REAL_FIND" "$@"
rc=$?
for f in "$TMPDIR"/pod-skill-leftovers.*/"${STUB_UNREADABLE:-none}"; do
  if [[ ! -f "$f" ]]; then continue; fi
  case "${STUB_LIST_MODE:-write-only}" in
  write-only) chmod 200 "$f" ;;
  folder) rm -f "$f" && mkdir "$f" ;;
  unfinished) printf 'unfinished' >>"$f" ;;
  esac
done
exit "$rc"
STUB

# The Mac part reads the pod's response with cat. In prefix-fail mode, a read of that response
# prints only its first $STUB_CAT_BYTES bytes, then fails.
cat >"$ROOT/stub-cat/cat" <<'STUB'
#!/usr/bin/env bash
if [[ "${STUB_CAT_MODE:-}" == prefix-fail && $# == 1 && "$1" == */pod-skill-leftovers.*/out ]]; then
  head -c "$STUB_CAT_BYTES" "$1"
  exit 1
fi
exec "$REAL_CAT" "$@"
STUB

# The correct count isolates the exit-status check. Bash accepts hexadecimal in arithmetic, so the
# hex case isolates the decimal-format check.
cat >"$ROOT/stub-wc/wc" <<'STUB'
#!/usr/bin/env bash
if [[ -n "${STUB_WC_FAIL_CALL:-}" ]]; then
  n=$(($(cat "$STUB_WC_COUNT" 2>/dev/null || printf '0') + 1))
  printf '%s\n' "$n" >"$STUB_WC_COUNT" || exit 98
  if ((n == STUB_WC_FAIL_CALL)); then
    "$REAL_WC" "$@"
    exit 1
  fi
fi
case "${STUB_WC_MODE:-}" in
count-then-fail)
  "$REAL_WC" "$@"
  exit 1
  ;;
hex)
  printf '0x%x\n' "$("$REAL_WC" "$@")"
  exit 0
  ;;
esac
exec "$REAL_WC" "$@"
STUB

cat >"$ROOT/stub-bash/bash" <<'STUB'
#!/bin/sh
printf 'ran\n' >>"$STUB_BASH_LOG"
exec /bin/bash "$@"
STUB

cat >"$ROOT/stub-git/git" <<'STUB'
#!/usr/bin/env bash
set -uo pipefail
has() {
  local w="$1" a
  shift
  for a in "$@"; do [[ "$a" == "$w" ]] && return 0; done
  return 1
}
case "${STUB_GIT_MODE:-}" in
partial-checkout)
  if has checkout-index "$@"; then
    args=()
    for a in "$@"; do [[ "$a" == -a ]] || args+=("$a"); done
    "$REAL_GIT" "${args[@]}" -- .chezmoiremove
    exit 1
  fi
  ;;
fail-read-tree)
  if has read-tree "$@"; then
    "$REAL_GIT" "$@"
    exit 1
  fi
  if has checkout-index "$@"; then printf '%s\n' "$*" >>"$STUB_LOG"; fi
  ;;
fail-origin-rev-parse)
  if has 'refs/remotes/origin/master^{commit}' "$@"; then exit 1; fi
  ;;
status-128)
  if has status "$@"; then exit 128; fi
  ;;
log-fetch)
  if has fetch "$@"; then printf 'fetch\n' >>"$KSTUB_LOG"; fi
  ;;
unreadable-marker)
  if has checkout-index "$@"; then
    "$REAL_GIT" "$@" || exit
    for a in "$@"; do
      if [[ "$a" == --prefix=* ]]; then find "${a#--prefix=}" -type f -path "$STUB_MARKER_PATH" -exec chmod 200 {} +; fi
    done
    exit 0
  fi
  ;;
esac
exec "$REAL_GIT" "$@"
STUB

# The --wait stubs share one test clock, $KSTUB_CLOCK, in whole seconds. The perl stub answers the
# script's monotonic clock reader from it. The sleep stub logs its argument and adds it to the
# clock without sleeping. The date stub returns a fixed time, so a wall-clock reader never reaches
# its deadline. KSTUB_CLOCK_FAIL_AT=<read>:<rc|junk|nonl|twonl> breaks one clock read.
cat >"$ROOT/stub-wait/perl" <<'STUB'
#!/usr/bin/env bash
if (($# == 3)) && [[ "$1" == -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC && "$2" == -e &&
  "$3" == 'printf "%d\n", clock_gettime(CLOCK_MONOTONIC)' ]]; then
  n=$(($(cat "$KSTUB_CLOCK.reads" 2>/dev/null || printf '0') + 1))
  printf '%s\n' "$n" >"$KSTUB_CLOCK.reads"
  c="$(cat "$KSTUB_CLOCK")" || exit 98
  if [[ "${KSTUB_CLOCK_FAIL_AT:-}" == "$n:"* ]]; then
    case "${KSTUB_CLOCK_FAIL_AT#*:}" in
    rc) exit 1 ;;
    junk) printf '12x\n' ;;
    nonl) printf '%s' "$c" ;;
    twonl) printf '%s\n\n' "$c" ;;
    esac
    exit 0
  fi
  printf '%s\n' "$c"
  if [[ "${KSTUB_CLOCK_TICK:-}" == 1 ]]; then printf '%s\n' "$((c + 1))" >"$KSTUB_CLOCK"; fi
  exit 0
fi
exec "$REAL_PERL" "$@"
STUB

cat >"$ROOT/stub-wait/sleep" <<'STUB'
#!/usr/bin/env bash
printf 'sleep %s\n' "$*" >>"$KSTUB_LOG"
c="$(cat "$KSTUB_CLOCK")" || exit 98
printf '%s\n' "$((c + $1))" >"$KSTUB_CLOCK"
STUB

# KSTUB_MKTEMP_BLOCK=<name> puts a folder at <name> in the new folder, so a write to that file
# fails. stub-mktemp holds only this stub, for runs that need none of the other stub-wait stubs.
cat >"$ROOT/stub-wait/mktemp" <<'STUB'
#!/usr/bin/env bash
d="$("$REAL_MKTEMP" "$@")" || exit 1
if [[ -n "${KSTUB_MKTEMP_BLOCK:-}" ]]; then mkdir "$d/$KSTUB_MKTEMP_BLOCK" || exit 98; fi
printf '%s\n' "$d"
STUB

cat >"$ROOT/stub-wait/date" <<'STUB'
#!/usr/bin/env bash
if (($# == 1)) && [[ "$1" == +%s ]]; then
  printf '2000000000\n'
  exit 0
fi
exec "$REAL_DATE" "$@"
STUB

printf '#!/usr/bin/env bash\nexit 1\n' >"$ROOT/stub-rm/rm"
chmod +x "$ROOT/stub-kubectl/kubectl" "$ROOT/stub-chezmoi/chezmoi" "$ROOT/stub-git/git" "$ROOT/stub-rm/rm" \
  "$ROOT/stub-find/find" "$ROOT/stub-cat/cat" "$ROOT/stub-bash/bash" "$ROOT/stub-wc/wc" \
  "$ROOT/stub-wait/perl" "$ROOT/stub-wait/sleep" "$ROOT/stub-wait/date" "$ROOT/stub-wait/mktemp"
ln -s "$ROOT/stub-wait/mktemp" "$ROOT/stub-mktemp/mktemp"

# The response of `kubectl get pods -n claude-telegram -l app=claude-telegram -o json` on
# 2026-12-05, with only the fields the pod selector reads plus apiVersion, kind, name and labels.
cat >"$ROOT/pods-one.json" <<'JSON'
{
  "apiVersion": "v1",
  "items": [
    {
      "apiVersion": "v1",
      "kind": "Pod",
      "metadata": {
        "labels": {
          "app": "claude-telegram",
          "pod-template-hash": "56c8bf4687"
        },
        "name": "claude-telegram-56c8bf4687-n8zdz"
      },
      "status": {
        "conditions": [
          {
            "status": "True",
            "type": "PodReadyToStartContainers"
          },
          {
            "status": "True",
            "type": "Initialized"
          },
          {
            "status": "True",
            "type": "Ready"
          },
          {
            "status": "True",
            "type": "ContainersReady"
          },
          {
            "status": "True",
            "type": "PodScheduled"
          }
        ]
      }
    }
  ],
  "kind": "List"
}
JSON

# pod_json <name>:<ready>:<deleting>[:<containers ready>]...: copies of the captured pod, one per
# spec. ContainersReady follows Ready unless the spec gives it.
pod_json() {
  printf '%s\n' "$@" | jq --slurpfile cap "$ROOT/pods-one.json" -R -s '
    $cap[0] as $c
    | $c + {items: [split("\n")[] | select(length > 0) | split(":") as [$n, $r, $d, $cr]
        | $c.items[0]
        | .metadata.name = $n
        | .status.conditions |= map(
            if .type == "Ready" then .status = $r
            elif .type == "ContainersReady" then .status = ($cr // $r)
            else . end)
        | if $d == "yes" then .metadata.deletionTimestamp = "2026-12-03T00:00:00Z" else . end]}'
}

# --- base source and home ----------------------------------------------------------------

git -C "$DOTFILES" cat-file -e "$BATCH_A^{commit}" 2>/dev/null ||
  fixture_fail "$DOTFILES does not hold the Batch A commit $BATCH_A; set DOTFILES_SOURCE"
GIT_INDEX_FILE="$ROOT/base-index" git -C "$DOTFILES" read-tree "$BATCH_A" ||
  fixture_fail "cannot read the Batch A tree"
GIT_INDEX_FILE="$ROOT/base-index" git -C "$DOTFILES" checkout-index -a --prefix="$ROOT/base-src/" ||
  fixture_fail "cannot extract the Batch A tree"
git -C "$ROOT/base-src" init -q
git -C "$ROOT/base-src" add -A
git -C "$ROOT/base-src" commit -q -m "Batch A tree"
# Each case copies this repo; gc packs its loose objects into one pack file before the copies.
git -C "$ROOT/base-src" gc -q

mkdir -p "$ROOT/base-home/.agents" "$ROOT/base-home/.claude" "$ROOT/base-home/.codex" "$ROOT/czfill"
: >"$ROOT/czfill/chezmoi.toml"
chezmoi --source "$ROOT/base-src" --destination "$ROOT/base-home" --config "$ROOT/czfill/chezmoi.toml" \
  --persistent-state "$ROOT/czfill/state.boltdb" --cache "$ROOT/czfill/cache" \
  apply --exclude scripts --force --no-tty \
  "$ROOT/base-home/.agents/skills" "$ROOT/base-home/.claude/skills" "$ROOT/base-home/.codex/skills" ||
  fixture_fail "chezmoi apply of the base home failed"

mkdir -p "$ROOT/elsewhere"
git -C "$ROOT/elsewhere" init -q

# --- case helpers ------------------------------------------------------------------------

new_case() { # new_case local|remote
  CASE="$ROOT/cases/$CASE_NAME"
  mkdir -p "$CASE"
  HOMEDIR="$CASE/home"
  cp -a "$ROOT/base-home" "$HOMEDIR"
  if [[ "$1" == remote ]]; then
    SRC="$HOMEDIR/.local/share/chezmoi"
    mkdir -p "$HOMEDIR/.local/share"
    cp -a "$ROOT/base-src" "$SRC"
    BARE="$CASE/bare.git"
    git clone -q --bare "$SRC" "$BARE"
    git -C "$SRC" remote add origin "$BARE"
  else
    SRC="$CASE/src"
    cp -a "$ROOT/base-src" "$SRC"
  fi
}

commit_all() { # commit_all <message>
  git -C "$SRC" add -A
  git -C "$SRC" commit -q -m "$1"
}

publish() { git -C "$SRC" push -q origin HEAD:refs/heads/master; }

home_add() { # home_add <relative path> [content]: a file, with its folders
  mkdir -p "$(dirname "$HOMEDIR/$1")"
  printf '%s\n' "${2:-x}" >"$HOMEDIR/$1"
}

src_add() { # src_add <relative path> [content]
  mkdir -p "$(dirname "$SRC/$1")"
  printf '%s\n' "${2:-x}" >"$SRC/$1"
}

block_add() { # block_add <line>: inserts the line before the Linux block's {{ end }}
  L="$1" awk '$0 == "{{ end }}" && !done { print ENVIRON["L"]; done = 1 } { print }' \
    "$SRC/.chezmoiremove" >"$CASE/remove.new"
  mv "$CASE/remove.new" "$SRC/.chezmoiremove"
}

block_replace() { # block_replace <old line> <new line>
  O="$1" N="$2" awk '$0 == ENVIRON["O"] { print ENVIRON["N"]; next } { print }' \
    "$SRC/.chezmoiremove" >"$CASE/remove.new"
  mv "$CASE/remove.new" "$SRC/.chezmoiremove"
}

global_lines() {
  printf '%s\n' '# If a target leaves the source, chezmoi apply keeps the installed copy.' \
    .agents/skills/_shared/codex-review.sh .agents/skills/_shared/codex-review-selfcheck.sh \
    .agents/skills/codex-review-dispatch/SKILL.md .claude/skills/codex-review-dispatch
}

restore_find_skills() { src_add dot_agents/skills/find-skills/SKILL.md '# find-skills'; }

k3s_as_link() {
  git -C "$SRC" rm -q -r dot_agents/skills/k3s-upgrade
  printf 'bash-scripting\n' >"$SRC/dot_agents/skills/symlink_k3s-upgrade"
  commit_all "k3s-upgrade becomes a link"
}

k3s_as_file() {
  git -C "$SRC" rm -q -r dot_agents/skills/k3s-upgrade
  printf 'not a folder\n' >"$SRC/dot_agents/skills/k3s-upgrade"
  commit_all "k3s-upgrade becomes a file"
}

s9_link() { printf '../../.agents/skills/s9\n' >"$SRC/dot_claude/skills/symlink_s9"; }

# README.md's index entry differs from both HEAD and the working tree. So run_local's index
# check fails if the snapshot reads HEAD into the source's own index or stages the working tree.
split_index() {
  [[ -e "$CASE/.split" ]] && return 0
  printf 'staged\n' >>"$SRC/README.md"
  git -C "$SRC" add README.md
  printf 'working\n' >>"$SRC/README.md"
  : >"$CASE/.split"
}

run_local() { # run_local [VAR=value...]: runs --local against HOMEDIR and SRC
  local before after
  split_index
  before="$(git -C "$SRC" ls-files --stage)"
  set +e
  (cd "$ROOT/elsewhere" && env "$@" "$REAL_BASH" "$SUT" --local "$HOMEDIR" "$SRC") >"$CASE/out" 2>"$CASE/err"
  RC=$?
  set -e
  after="$(git -C "$SRC" ls-files --stage)"
  check "the run left the source's index alone" test "$before" == "$after"
}

# run_remote [VAR=value...] [-- <script argument...>]: the Mac side, with the stub kubectl first on
# PATH. A caller's PATH would replace this one, so a case asks for more stubs with WAIT_STUBS=1,
# STUB_WC_FAIL_CALL=<n> or MAC_RM_FAILS=1.
run_remote() {
  local -a vars=() args=() extra=()
  local path="$ROOT/stub-kubectl:$PATH" v
  while (($#)) && [[ "$1" != -- ]]; do
    vars+=("$1")
    shift
  done
  if (($#)); then
    shift
    args=("$@")
  fi
  rm -f "$CASE/kubectl.log.probes" "$CASE/clock.reads" "$CASE/wc.count"
  for v in "${vars[@]}"; do
    case "$v" in
    WAIT_STUBS=1)
      path="$ROOT/stub-git:$ROOT/stub-wait:$path"
      printf '1000\n' >"$CASE/clock"
      : >"$CASE/kubectl.log"
      extra+=(STUB_GIT_MODE=log-fetch KSTUB_CLOCK="$CASE/clock" KSTUB_PUSHED="$CASE/pushed")
      ;;
    STUB_WC_FAIL_CALL=*)
      path="$ROOT/stub-wc:$path"
      extra+=(STUB_WC_COUNT="$CASE/wc.count")
      ;;
    MAC_RM_FAILS=1) path="$ROOT/stub-rm:$path" ;;
    esac
  done
  set +e
  (cd "$ROOT/elsewhere" && env HOME="$HOMEDIR" PATH="$path" \
    KSTUB_LOG="$CASE/kubectl.log" KSTUB_PODS="$ROOT/pods-one.json" KSTUB_HOME="$HOMEDIR" \
    KSTUB_EXEC=run "${extra[@]}" "${vars[@]}" "$REAL_BASH" "$SUT" "${args[@]}") >"$CASE/out" 2>"$CASE/err"
  RC=$?
  set -e
}

canned() { # canned <stdout text> <stderr text> <exit code>: the stub's exec answers with these
  printf '%s' "$1" >"$CASE/canned.out"
  printf '%s' "$2" >"$CASE/canned.err"
  CANNED=(KSTUB_EXEC=canned KSTUB_OUT="$CASE/canned.out" KSTUB_ERR="$CASE/canned.err" KSTUB_RC="$3")
}

canned_fmt() { # canned_fmt <printf format for stdout> <stderr text> <exit code>
  # A bash argument cannot hold a NUL byte; a \0 escape in the format can write one.
  # shellcheck disable=SC2059
  printf "$1" >"$CASE/canned.out"
  printf '%s' "$2" >"$CASE/canned.err"
  CANNED=(KSTUB_EXEC=canned KSTUB_OUT="$CASE/canned.out" KSTUB_ERR="$CASE/canned.err" KSTUB_RC="$3")
}

# --- assertions --------------------------------------------------------------------------

check() { # check <description> <command...>: records a failure if the command fails
  local d="$1"
  shift
  if ! "$@"; then
    printf 'FAIL %s: %s\n' "$CASE_NAME" "$d"
    CASE_FAILED=1
  fi
}

rc_is() { [[ "$RC" == "$1" ]]; }
out_has() { grep -Fq -- "$1" "$CASE/out"; }
# not_found <search...>: passes only on status 1, a search that finished with no match. A failed read
# must not pass.
not_found() {
  local rc=0
  "$@" || rc=$?
  ((rc == 1))
}
absent() { not_found grep -q "$@"; }
out_lacks() { not_found out_has "$1"; }
err_has() { grep -Fq -- "$1" "$CASE/err"; }
err_is() { printf '%s\n' "$1" | cmp -s - "$CASE/err"; }
# awk may skip a file it cannot read and still run END, whose status would read as "no match".
out_readable() { [[ -f "$CASE/out" && -r "$CASE/out" ]]; }
out_empty() { out_readable && [[ ! -s "$CASE/out" ]]; }
labelled() { grep -Fxq -- "$LABEL" "$CASE/out"; }
unlabelled() { not_found labelled; }
result_last() { [[ "$(tail -n 1 "$CASE/out")" == "RESULT $RC" ]]; }
no_lists() { absent -E '^(unmanaged|ignored|conflict|obstructed|drop|inspect):' "$CASE/out"; }
list() { sed -n "s/^$1: //p" "$CASE/out"; }
list_has() { # list_has <list> <entry>
  out_readable || return 2
  P="$1: " L="$2" awk 'index($0, ENVIRON["P"]) == 1 && substr($0, length(ENVIRON["P"]) + 1) == ENVIRON["L"] { f = 1 }
    END { exit !f }' "$CASE/out"
}
list_lacks() { not_found list_has "$@"; }

list_is() { # list_is <list> <expected entry...>: the entries, compared as a sorted set
  local want got
  want="$(if (($# > 1)); then printf '%s\n' "${@:2}"; fi | LC_ALL=C sort)"
  got="$(list "$1" | LC_ALL=C sort)" || return 1
  [[ "$got" == "$want" ]]
}

block_without() { # prints BLOCK20 without the given line
  local l
  for l in "${BLOCK20[@]}"; do [[ "$l" == "$1" ]] || printf '%s\n' "$l"; done
}

drop_is_block_without() {
  local rest=()
  mapfile -t rest < <(block_without "$1")
  list_is drop "${rest[@]}"
}

line_has() { # line_has <prefix> <text...>: one stdout line starts with the prefix and holds every text
  local p="$1"
  shift
  out_readable || return 2
  local IFS=$'\037'
  P="$p" S="$*" awk 'BEGIN { n = split(ENVIRON["S"], s, "\037") }
    index($0, ENVIRON["P"]) == 1 { ok = 1; for (i = 1; i <= n; i++) if (!index($0, s[i])) ok = 0; if (ok) f = 1 }
    END { exit !f }' "$CASE/out"
}
no_line_has() { not_found line_has "$@"; }

count_lines() { # count_lines <exact line>: prints how many stdout lines equal it
  L="$1" awk '$0 == ENVIRON["L"] { n++ } END { print n + 0 }' "$CASE/out"
}

same_report_as() { # same_report_as <case folder>
  cmp -s "$CASE/out" "$1/out" && cmp -s "$CASE/err" "$1/err" && [[ "$RC" == "$(cat "$1/rc")" ]]
}

base_report() { # runs the unchanged --local fixture into $ROOT/cases/<name>.ref; prints its folder
  local name="$CASE_NAME" ref="$ROOT/cases/$CASE_NAME.ref"
  (
    CASE_NAME="$name.ref"
    CASE_FAILED=0
    new_case local
    run_local
    printf '%s' "$RC" >"$CASE/rc"
  ) >/dev/null
  printf '%s' "$ref"
}

# --- cases: --local ----------------------------------------------------------------------

c_no_extra() {
  new_case local
  run_local
  check "exit 0" rc_is 0
  check "RESULT 0 is the last line" result_last
  check "no ignored entry" list_is ignored
  check "the drop list holds the 20 block lines" list_is drop "${BLOCK20[@]}"
  check "no inspect entry" list_is inspect
  check "no unmanaged entry" list_is unmanaged
  check "no label" unlabelled
  check "empty stderr" test ! -s "$CASE/err"
}

c_extra_each_root() {
  new_case local
  home_add .agents/skills/extra-a/SKILL.md
  home_add .claude/skills/extra-c/SKILL.md
  home_add .codex/skills/extra-x/SKILL.md
  home_add .agents/skills/bash-scripting/extra.md
  run_local
  check "exit 1" rc_is 1
  check "the four unmanaged paths" list_is unmanaged .agents/skills/extra-a .claude/skills/extra-c \
    .codex/skills/extra-x .agents/skills/bash-scripting/extra.md
  check "the drop list is still printed" list_is drop "${BLOCK20[@]}"
}

c_codex_system() {
  new_case local
  home_add .codex/skills/.system/SKILL.md
  run_local
  check "exit 0" rc_is 0
  check "the ignored list holds .codex/skills/.system" list_is ignored .codex/skills/.system
}

c_autofix_present() {
  new_case local
  home_add .claude/skills/autofix/SKILL.md
  run_local
  check "exit 1" rc_is 1
  check "autofix is unmanaged" list_is unmanaged .claude/skills/autofix
  check "the drop list holds 19 lines, without autofix" drop_is_block_without .claude/skills/autofix
}

c_home_changed() {
  new_case local
  home_add .claude/skills/autofix/SKILL.md
  run_local PATH="$ROOT/stub-chezmoi:$PATH" STUB_CHEZMOI_MODE=rm-after-unmanaged \
    STUB_RM_PATH="$HOMEDIR/.claude/skills/autofix"
  check "exit 2" rc_is 2
  check "the home-changed diagnostic" err_has 'check failed: the home changed during the check'
  check "labelled" labelled
}

c_find_skills_restored() {
  new_case local
  restore_find_skills
  commit_all "restore find-skills"
  run_local
  check "exit 1" rc_is 1
  check "the conflict names the line, the tracked path and nothing in the home" line_has 'conflict: ' \
    'the remove line .agents/skills/find-skills covers' '.agents/skills/find-skills/SKILL.md' \
    'the home holds at .agents/skills/find-skills: nothing'
}

c_find_skills_link() {
  new_case local
  restore_find_skills
  commit_all "restore find-skills"
  home_add elsewhere/fs/SKILL.md
  ln -s "$HOMEDIR/elsewhere/fs" "$HOMEDIR/.agents/skills/find-skills"
  run_local
  check "exit 1" rc_is 1
  check "the conflict names the link and that the apply removes the link only" line_has 'conflict: ' \
    'the remove line .agents/skills/find-skills covers' 'the home holds at .agents/skills/find-skills: a link to' \
    'removes the link only'
}

c_find_skills_and_extra() {
  new_case local
  restore_find_skills
  commit_all "restore find-skills"
  home_add .agents/skills/extra-a/SKILL.md
  run_local
  check "exit 1" rc_is 1
  check "the conflict" line_has 'conflict: ' 'the remove line .agents/skills/find-skills covers'
  check "the unmanaged folder" list_is unmanaged .agents/skills/extra-a
}

c_not_a_directory_line() {
  new_case local
  global_lines >"$SRC/.chezmoiremove"
  printf '%s\n' "$OPENER" .agents/skills/old/file '{{ end }}' >>"$SRC/.chezmoiremove"
  commit_all "one block line below a file"
  home_add .agents/skills/old
  home_add .agents/skills/extra-a/SKILL.md
  run_local
  check "exit 1" rc_is 1
  check "the unmanaged folder is listed" line_has 'unmanaged: ' .agents/skills/extra-a
  check "the drop list holds only the line" list_is drop .agents/skills/old/file
  check "no failed lookup" err_lacks_lookup
  check "no label" unlabelled
}
err_lacks_lookup() { not_found err_has 'cannot look up'; }

c_s5_dangling() {
  new_case local
  printf '../../.agents/skills/old/child\n' >"$SRC/dot_claude/skills/symlink_s5"
  block_add .claude/skills/s5/file
  commit_all "s5 link and its line"
  home_add .agents/skills/old
  ln -s ../../.agents/skills/old/child "$HOMEDIR/.claude/skills/s5"
  run_local
  check "exit 1" rc_is 1
  check "the line lies inside the tracked link" line_has 'conflict: ' \
    'the remove line .claude/skills/s5/file lies inside the tracked link .claude/skills/s5'
  check "the apply cannot reach it: .claude/skills/s5 is a dangling link" line_has 'conflict: ' \
    'cannot reach .claude/skills/s5/file' 'at .claude/skills/s5: a dangling link'
  check "no failed lookup" err_lacks_lookup
}

c_tracked_name_ends_in_newline() {
  local ref
  ref="$(base_report)"
  new_case local
  src_add $'dot_agents/skills/find-skills\n'
  commit_all "a name that ends in a line break"
  run_local
  check "exit 0, as the unchanged fixture" rc_is 0
  check "the same exit status and report as the unchanged fixture" same_report_as "$ref"
}

c_sentinel_failure() {
  new_case local
  src_add $'dot_agents/skills/find-skills\n'
  commit_all "a name that ends in a line break"
  run_local PATH="$ROOT/stub-chezmoi:$PATH" STUB_CHEZMOI_MODE=x-then-fail-newline
  check "exit 2" rc_is 2
  check "labelled" labelled
}

c_find_skills_empty_folder() {
  new_case local
  restore_find_skills
  commit_all "restore find-skills"
  mkdir "$HOMEDIR/.agents/skills/find-skills"
  run_local
  check "exit 1" rc_is 1
  check "a real folder at the line's path, which the apply deletes" line_has 'conflict: ' \
    'the remove line .agents/skills/find-skills covers' 'the home holds at .agents/skills/find-skills: a real folder' \
    'deletes it with all its contents'
}

c_k3s_link_to_empty_folder() {
  new_case local
  k3s_as_link
  mkdir -p "$HOMEDIR/elsewhere/empty"
  rm -rf "$HOMEDIR/.agents/skills/k3s-upgrade"
  ln -s "$HOMEDIR/elsewhere/empty" "$HOMEDIR/.agents/skills/k3s-upgrade"
  run_local
  check "exit 1" rc_is 1
  check "the line and the tracked link" line_has 'conflict: ' \
    'the remove line .agents/skills/k3s-upgrade/scripts lies inside the tracked link .agents/skills/k3s-upgrade'
  check "a link to a folder at the link's path" line_has 'conflict: ' \
    'the home holds at .agents/skills/k3s-upgrade: a link to' 'which names a folder'
  check "the apply reaches the line's path; nothing there, no effect" line_has 'conflict: ' \
    'a Linux apply reaches .agents/skills/k3s-upgrade/scripts' 'nothing' 'has no effect there'
}

s9_fixture() {
  s9_link
  block_add .claude/skills/s9/SKILL.md
  commit_all "s9 link and its line"
}

c_s9_two_runs() {
  new_case local
  s9_fixture
  ln -s ../../.agents/skills/s9 "$HOMEDIR/.claude/skills/s9"
  run_local
  check "run 1: exit 1" rc_is 1
  check "run 1: a conflict for the line" line_has 'conflict: ' \
    'the remove line .claude/skills/s9/SKILL.md lies inside the tracked link .claude/skills/s9'
  check "run 1: the live link, whose target equals the committed one" line_has 'conflict: ' \
    'the home holds at .claude/skills/s9:' 'its target equals the committed one'
  check "run 1: no snapshot item" no_line_has 'conflict: ' 'in the snapshot'
  src_add dot_agents/skills/s9/SKILL.md
  commit_all "s9 skill"
  run_local
  check "run 2: exit 1" rc_is 1
  check "run 2: the live link, whose target equals the committed one" line_has 'conflict: ' \
    'the home holds at .claude/skills/s9:' 'its target equals the committed one'
  check "run 2: the snapshot item names the tracked target" line_has 'conflict: ' \
    'in the snapshot' 'the tracked target .agents/skills/s9/SKILL.md'
}

s9_with_skill() {
  s9_fixture
  src_add dot_agents/skills/s9/SKILL.md
  commit_all "s9 skill"
}

c_s9_no_home_link() {
  new_case local
  s9_with_skill
  run_local
  check "exit 1" rc_is 1
  check "the snapshot item" line_has 'conflict: ' 'in the snapshot' 'the tracked target .agents/skills/s9/SKILL.md'
  check "nothing at the link's path" line_has 'conflict: ' 'the home holds at .claude/skills/s9: nothing'
  check "the apply cannot reach the line's path" line_has 'conflict: ' 'cannot reach .claude/skills/s9/SKILL.md'
}

c_s9_other_link() {
  new_case local
  s9_with_skill
  home_add elsewhere/s9x/SKILL.md
  ln -s "$HOMEDIR/elsewhere/s9x" "$HOMEDIR/.claude/skills/s9"
  run_local
  check "exit 1" rc_is 1
  check "the snapshot item" line_has 'conflict: ' 'in the snapshot' 'the tracked target .agents/skills/s9/SKILL.md'
  check "the live link, its target, and that it differs" line_has 'conflict: ' \
    "the home holds at .claude/skills/s9: a link to $HOMEDIR/elsewhere/s9x" 'its target differs from the committed one'
}

c_k3s_link_real_scripts() {
  new_case local
  k3s_as_link
  mkdir -p "$HOMEDIR/elsewhere/k3s/scripts"
  rm -rf "$HOMEDIR/.agents/skills/k3s-upgrade"
  ln -s "$HOMEDIR/elsewhere/k3s" "$HOMEDIR/.agents/skills/k3s-upgrade"
  run_local
  check "exit 1" rc_is 1
  check "a real folder at the line's path, reached through the link, deleted" line_has 'conflict: ' \
    'a Linux apply reaches .agents/skills/k3s-upgrade/scripts' 'a real folder' 'deletes it with all its contents'
}

k3s_home_entry() { # k3s_home_entry file|dangling|link-to-file
  rm -rf "$HOMEDIR/.agents/skills/k3s-upgrade"
  case "$1" in
  file) home_add .agents/skills/k3s-upgrade ;;
  dangling) ln -s "$HOMEDIR/elsewhere/none" "$HOMEDIR/.agents/skills/k3s-upgrade" ;;
  link-to-file)
    home_add elsewhere/plain
    ln -s "$HOMEDIR/elsewhere/plain" "$HOMEDIR/.agents/skills/k3s-upgrade"
    ;;
  esac
}

c_k3s_link_home_file() {
  new_case local
  k3s_as_link
  k3s_home_entry file
  run_local
  check "exit 1" rc_is 1
  check "a file at the link's path; the apply cannot reach the line" line_has 'conflict: ' \
    'cannot reach .agents/skills/k3s-upgrade/scripts' 'at .agents/skills/k3s-upgrade: a file'
}

c_k3s_link_home_dangling() {
  new_case local
  k3s_as_link
  k3s_home_entry dangling
  run_local
  check "exit 1" rc_is 1
  check "a dangling link at the link's path; the apply cannot reach the line" line_has 'conflict: ' \
    'cannot reach .agents/skills/k3s-upgrade/scripts' 'at .agents/skills/k3s-upgrade: a dangling link'
}

c_k3s_link_home_link_to_file() {
  new_case local
  k3s_as_link
  k3s_home_entry link-to-file
  run_local
  check "exit 1" rc_is 1
  check "a link to a file at the link's path; the apply cannot reach the line" line_has 'conflict: ' \
    'cannot reach .agents/skills/k3s-upgrade/scripts' 'at .agents/skills/k3s-upgrade: a link to' 'which names a file'
}

c_k3s_link_home_real_folder() {
  new_case local
  k3s_as_link
  mkdir -p "$HOMEDIR/.agents/skills/k3s-upgrade/scripts"
  run_local
  check "exit 1" rc_is 1
  check "a real folder at the link's path" line_has 'conflict: ' \
    'the home holds at .agents/skills/k3s-upgrade: a real folder'
  check "a real folder at the line's path, deleted" line_has 'conflict: ' \
    'a Linux apply reaches .agents/skills/k3s-upgrade/scripts' 'a real folder' 'deletes it with all its contents'
}

c_k3s_link_deeper_line() {
  new_case local
  git -C "$SRC" rm -q -r dot_agents/skills/k3s-upgrade
  printf 'bash-scripting\n' >"$SRC/dot_agents/skills/symlink_k3s-upgrade"
  block_add .agents/skills/k3s-upgrade/scripts/lib/old.sh
  commit_all "k3s-upgrade becomes a link; a deeper line"
  home_add elsewhere/k3sf/scripts
  rm -rf "$HOMEDIR/.agents/skills/k3s-upgrade"
  ln -s "$HOMEDIR/elsewhere/k3sf" "$HOMEDIR/.agents/skills/k3s-upgrade"
  run_local
  check "exit 1" rc_is 1
  check "scripts is a file, so the apply cannot reach the deeper line" line_has 'conflict: ' \
    'cannot reach .agents/skills/k3s-upgrade/scripts/lib/old.sh' 'at .agents/skills/k3s-upgrade/scripts' ': a file'
}

c_locked_drop_candidate() {
  new_case local
  block_add .agents/skills/locked/gone
  commit_all "a line below a locked folder"
  mkdir "$HOMEDIR/.agents/skills/locked"
  chmod 600 "$HOMEDIR/.agents/skills/locked"
  run_local
  check "exit 2" rc_is 2
  check "labelled" labelled
  check "not a drop candidate" list_lacks drop .agents/skills/locked/gone
  check "the failed lookup names the line" err_has 'check failed: cannot look up .agents/skills/locked/gone'
}

c_locked_conflict_line() {
  new_case local
  restore_find_skills
  block_replace .agents/skills/find-skills .agents/skills/find-skills/SKILL.md
  commit_all "restore find-skills; the line names its file"
  mkdir "$HOMEDIR/.agents/skills/find-skills"
  chmod 600 "$HOMEDIR/.agents/skills/find-skills"
  run_local
  check "exit 2" rc_is 2
  check "stderr is exactly the failed lookup" err_is 'check failed: cannot look up .agents/skills/find-skills/SKILL.md'
  check "labelled" labelled
  check "no claim about what the apply does" no_line_has 'conflict: ' \
    '.agents/skills/find-skills/SKILL.md' 'a Linux apply'
}

c_export_ignore() {
  new_case local
  restore_find_skills
  printf 'dot_agents/skills/find-skills/SKILL.md export-ignore\n' >"$SRC/.gitattributes"
  commit_all "restore find-skills, export-ignore"
  run_local
  check "exit 1" rc_is 1
  check "a conflict for the line" line_has 'conflict: ' 'the remove line .agents/skills/find-skills covers'
  check "not a drop candidate" list_lacks drop .agents/skills/find-skills
}

c_dot_component_line() {
  new_case local
  restore_find_skills
  block_add .agents/skills/./find-skills
  commit_all "restore find-skills; a dot-component line"
  run_local
  check "the line is in the inspection list" list_has inspect .agents/skills/./find-skills
  check "not a drop candidate" list_lacks drop .agents/skills/./find-skills
}

c_locked_link_target() {
  new_case local
  k3s_as_link
  rm -rf "$HOMEDIR/.agents/skills/k3s-upgrade"
  mkdir -p "$HOMEDIR/locked/target"
  ln -s "$HOMEDIR/locked/target" "$HOMEDIR/.agents/skills/k3s-upgrade"
  chmod 600 "$HOMEDIR/locked"
  run_local
  check "exit 2" rc_is 2
  check "the diagnostic names the link" err_has 'check failed: cannot look up .agents/skills/k3s-upgrade'
  check "the report does not call it dangling" out_lacks dangling
}

c_locked_obstructing_file() {
  new_case local
  restore_find_skills
  block_add .agents/skills/find-skills/SKILL.md/extra
  commit_all "restore find-skills; a line inside its file"
  mkdir "$HOMEDIR/.agents/skills/find-skills"
  chmod 600 "$HOMEDIR/.agents/skills/find-skills"
  run_local
  check "exit 2" rc_is 2
  check "stderr is exactly the failed lookup" err_is 'check failed: cannot look up .agents/skills/find-skills/SKILL.md'
  check "labelled" labelled
}

c_worktree_deletion() {
  new_case local
  restore_find_skills
  commit_all "restore find-skills"
  rm "$SRC/dot_agents/skills/find-skills/SKILL.md"
  run_local
  check "exit 1" rc_is 1
  check "the conflict from EXPECTED stays" line_has 'conflict: ' 'the remove line .agents/skills/find-skills covers'
}

c_ignored_tracked_target() {
  new_case local
  restore_find_skills
  printf '.agents/skills/find-skills/SKILL.md\n' >>"$SRC/.chezmoiignore"
  commit_all "restore find-skills and ignore it"
  run_local
  check "exit 1" rc_is 1
  check "the conflict names the line" line_has 'conflict: ' 'the remove line .agents/skills/find-skills covers'
}

c_tracked_newline_name() {
  local q
  new_case local
  src_add $'dot_agents/skills/find-skills/a\nb.md'
  commit_all "a line-break name under find-skills"
  printf -v q '%q' $'.agents/skills/find-skills/a\nb.md'
  run_local
  check "exit 1" rc_is 1
  check "the conflict names the line and the tracked path in printf %q form" line_has 'conflict: ' \
    'the remove line .agents/skills/find-skills covers' "$q"
}

K3S_OBSTRUCTED='the remove line .agents/skills/k3s-upgrade/scripts lies inside the tracked file .agents/skills/k3s-upgrade; the home holds at .agents/skills/k3s-upgrade: '

# obstruction_is <home entry>: the obstructed list is exactly the k3s-upgrade line with that
# entry, so it holds no claim about what the next apply does.
obstruction_is() { list_is obstructed "$K3S_OBSTRUCTED$1"; }

c_k3s_file_obstruction() {
  new_case local
  k3s_as_file
  rm -rf "$HOMEDIR/.agents/skills/k3s-upgrade"
  mkdir "$HOMEDIR/.agents/skills/k3s-upgrade"
  run_local
  check "exit 1" rc_is 1
  check "no unmanaged entry" list_is unmanaged
  check "no conflict" list_is conflict
  check "the obstruction names the line, the tracked file and a folder" obstruction_is 'a real folder'
}

c_k3s_file_home_file() {
  new_case local
  k3s_as_file
  rm -rf "$HOMEDIR/.agents/skills/k3s-upgrade"
  home_add .agents/skills/k3s-upgrade
  run_local
  check "exit 1" rc_is 1
  check "the obstruction names a file" obstruction_is 'a file'
}

c_k3s_file_home_link() {
  local q
  new_case local
  k3s_as_file
  k3s_home_entry link-to-file
  printf -v q '%q' "$HOMEDIR/elsewhere/plain"
  run_local
  check "exit 1" rc_is 1
  check "the obstruction names a link, its target, and that the target is a file" \
    obstruction_is "a link to $q, which names a file"
}

c_k3s_file_home_nothing() {
  new_case local
  k3s_as_file
  rm -rf "$HOMEDIR/.agents/skills/k3s-upgrade"
  run_local
  check "exit 1" rc_is 1
  check "the obstruction names nothing" obstruction_is nothing
}

c_k3s_file_drop_list() {
  new_case local
  k3s_as_file
  rm -rf "$HOMEDIR/.agents/skills/k3s-upgrade"
  mkdir "$HOMEDIR/.agents/skills/k3s-upgrade"
  run_local
  check "the drop list holds the other 19 lines" drop_is_block_without .agents/skills/k3s-upgrade/scripts
}

c_k3s_file_ignored() {
  new_case local
  git -C "$SRC" rm -q -r dot_agents/skills/k3s-upgrade
  printf 'not a folder\n' >"$SRC/dot_agents/skills/k3s-upgrade"
  printf '.agents/skills/k3s-upgrade\n' >>"$SRC/.chezmoiignore"
  commit_all "k3s-upgrade becomes an ignored file"
  rm -rf "$HOMEDIR/.agents/skills/k3s-upgrade"
  mkdir "$HOMEDIR/.agents/skills/k3s-upgrade"
  run_local
  check "exit 1" rc_is 1
  check "the same obstruction, and nothing more" obstruction_is 'a real folder'
  check "no obstruction line predicts the apply" no_line_has 'obstructed: ' 'apply'
}

c_k3s_file_dangling() {
  new_case local
  k3s_as_file
  rm -rf "$HOMEDIR/.agents/skills/k3s-upgrade"
  ln -s nowhere "$HOMEDIR/.agents/skills/k3s-upgrade"
  run_local
  check "exit 1" rc_is 1
  check "the obstruction names a symlink and its dangling target" obstruction_is 'a dangling link to nowhere'
}

c_tracked_file_at_line() {
  new_case local
  src_add dot_agents/skills/find-skills
  commit_all "a file at find-skills"
  run_local
  check "exit 1" rc_is 1
  check "the conflict names the line and the same tracked path" line_has 'conflict: ' \
    'the remove line .agents/skills/find-skills covers the tracked target .agents/skills/find-skills;'
  check "the drop list leaves it out" list_lacks drop .agents/skills/find-skills
}

c_uncommitted_block_line() {
  new_case local
  block_add .agents/skills/uncommitted-extra
  run_local
  check "exit 0" rc_is 0
  check "the drop list holds the 20 committed lines" list_is drop "${BLOCK20[@]}"
  check "the extra line is in no list" out_lacks uncommitted-extra
}

# broken_block parses|unparsable <line...>: commits .chezmoiremove as the global lines and these
# lines. If chezmoi cannot parse the file as a template, its listings fail too.
broken_block() {
  local parse="$1"
  shift
  new_case local
  {
    global_lines
    printf '%s\n' "$@"
  } >"$SRC/.chezmoiremove"
  commit_all "a broken block"
  run_local
  check "exit 2" rc_is 2
  if [[ "$parse" == parses ]]; then
    check "stderr is exactly the block diagnostic" err_is 'check failed: cannot find the Linux block'
  else
    check "the block diagnostic" err_has 'check failed: cannot find the Linux block'
    check "chezmoi cannot parse the template, so unmanaged fails" err_has 'check failed: chezmoi unmanaged failed'
  fi
  check "labelled" labelled
}

c_block_no_end() { broken_block unparsable "$OPENER" "${BLOCK20[@]}"; }
c_block_no_opener() { broken_block unparsable "${BLOCK20[@]}" '{{ end }}'; }
c_block_twice() {
  broken_block parses "$OPENER" "${BLOCK20[@]}" '{{ end }}' "$OPENER" .agents/skills/second '{{ end }}'
}
c_block_nested_if() {
  broken_block parses "$OPENER" "${BLOCK20[@]}" '{{ if true }}' '{{ end }}' .agents/skills/bash-scripting/SKILL.md \
    '{{ end }}'
}
c_block_inside_darwin() {
  broken_block parses '{{ if eq .chezmoi.os "darwin" }}' "$OPENER" "${BLOCK20[@]}" '{{ end }}' '{{ end }}'
}
c_block_outer_mid_line() {
  broken_block parses '.agents/skills/outer-{{ .chezmoi.os }}' "$OPENER" "${BLOCK20[@]}" '{{ end }}'
}
c_block_nested_indented() {
  broken_block parses "$OPENER" "${BLOCK20[@]}" '  {{ if true }}' '  {{ end }}' \
    .agents/skills/bash-scripting/SKILL.md '{{ end }}'
}
c_block_indented_else() { broken_block parses "$OPENER" "${BLOCK20[@]}" '  {{ else }}' '{{ end }}'; }
c_block_mid_line() {
  broken_block parses "$OPENER" "${BLOCK20[@]}" '.agents/skills/example{{ if true }}-old{{ end }}' '{{ end }}'
}

s9_tool_fixture() {
  s9_link
  src_add dot_agents/skills/s9/tool
  block_add .claude/skills/s9/tool/old
  commit_all "s9 link, a tool file and a line below it"
}

c_s9_tool_file() {
  new_case local
  s9_tool_fixture
  home_add .agents/skills/s9/tool
  ln -s ../../.agents/skills/s9 "$HOMEDIR/.claude/skills/s9"
  run_local
  check "exit 1" rc_is 1
  check "a conflict with the tracked link" line_has 'conflict: ' \
    'the remove line .claude/skills/s9/tool/old lies inside the tracked link .claude/skills/s9'
  check "a file at .agents/skills/s9/tool" line_has 'conflict: ' \
    'cannot reach .claude/skills/s9/tool/old' '.agents/skills/s9/tool' ': a file'
}

c_s9_tool_other_folder() {
  new_case local
  s9_tool_fixture
  home_add .agents/skills/s9/tool
  home_add .agents/skills/other9/tool/old
  ln -s ../../.agents/skills/other9 "$HOMEDIR/.claude/skills/s9"
  run_local
  check "exit 1" rc_is 1
  check "a conflict with the tracked link" line_has 'conflict: ' \
    'the remove line .claude/skills/s9/tool/old lies inside the tracked link .claude/skills/s9'
  check "the live link points to other9" line_has 'conflict: ' \
    'the home holds at .claude/skills/s9: a link to ../../.agents/skills/other9'
  check "the apply reaches tool/old there" line_has 'conflict: ' \
    'a Linux apply reaches .claude/skills/s9/tool/old' 'other9/tool/old'
}

c_empty_block() {
  new_case local
  global_lines >"$SRC/.chezmoiremove"
  printf '%s\n' "$OPENER" '{{ end }}' >>"$SRC/.chezmoiremove"
  commit_all "an empty block"
  run_local
  check "exit 0" rc_is 0
  check "no label" unlabelled
  check "an empty drop list" list_is drop
}

c_uncommitted_ignore() {
  new_case local
  home_add .agents/skills/extra-a/SKILL.md
  printf '.agents/skills/extra-a\n' >>"$SRC/.chezmoiignore"
  run_local
  check "the folder is unmanaged: step 3 reads the snapshot" list_has unmanaged .agents/skills/extra-a
}

c_ignore_removed_in_worktree() {
  new_case local
  src_add dot_agents/skills/ign-skill/SKILL.md
  printf '.agents/skills/ign-skill\n' >>"$SRC/.chezmoiignore"
  commit_all "an ignored tracked skill"
  home_add .agents/skills/ign-skill/SKILL.md
  L=.agents/skills/ign-skill awk '$0 != ENVIRON["L"]' "$SRC/.chezmoiignore" >"$CASE/ignore.new"
  mv "$CASE/ignore.new" "$SRC/.chezmoiignore"
  run_local
  check "the entry is in the ignored list: step 4 reads the snapshot" list_has ignored .agents/skills/ign-skill
}

c_dangling_autofix() {
  new_case local
  ln -s nowhere "$HOMEDIR/.claude/skills/autofix"
  run_local
  check "exit 1" rc_is 1
  check "it is unmanaged" list_has unmanaged .claude/skills/autofix
  check "the drop list holds 19 lines, without it" drop_is_block_without .claude/skills/autofix
}

c_k3s_scripts_restored() {
  new_case local
  src_add dot_agents/skills/k3s-upgrade/scripts/executable_run.sh
  commit_all "a file inside k3s-upgrade/scripts"
  run_local
  check "exit 1" rc_is 1
  check "k3s-upgrade/scripts in the conflict list" line_has 'conflict: ' \
    'the remove line .agents/skills/k3s-upgrade/scripts covers'
}

c_batch_a_k3s() {
  new_case local
  run_local
  check "exit 0" rc_is 0
  check "no conflict or obstruction for k3s-upgrade/scripts" out_lacks \
    'the remove line .agents/skills/k3s-upgrade/scripts'
}

c_pattern_line() {
  local q
  new_case local
  block_add '.agents/skills/x\[1\].md'
  commit_all "a pattern line"
  printf -v q '%q' '.agents/skills/x\[1\].md'
  run_local
  check "exit 0" rc_is 0
  check "the line in the inspect list" list_has inspect "$q"
  check "not in the drop list" list_lacks drop "$q"
}

c_global_line() {
  local ref
  ref="$(base_report)"
  new_case local
  {
    global_lines
    printf '%s\n' .agents/skills/global-gone
    sed -n '/^# Linux only/,$p' "$ROOT/base-src/.chezmoiremove"
  } \
    >"$SRC/.chezmoiremove"
  commit_all "a global line"
  run_local
  check "exit 0, as the unchanged fixture" rc_is 0
  check "the exit status and full report of the unchanged fixture" same_report_as "$ref"
}

c_unmanaged_fails() {
  new_case local
  run_local PATH="$ROOT/stub-chezmoi:$PATH" STUB_CHEZMOI_MODE=fail-unmanaged
  check "exit 2" rc_is 2
  check "check failed names unmanaged" line_in_err 'check failed: ' unmanaged
}
line_in_err() { P="$1" S="$2" awk 'index($0, ENVIRON["P"]) == 1 && index($0, ENVIRON["S"]) { f = 1 } END { exit !f }' "$CASE/err"; }

c_managed_fails() {
  new_case local
  run_local PATH="$ROOT/stub-chezmoi:$PATH" STUB_CHEZMOI_MODE=fail-managed
  check "exit 2" rc_is 2
  check "check failed names managed" line_in_err 'check failed: ' 'chezmoi managed'
  check "labelled" labelled
}

c_partial_snapshot() {
  new_case local
  run_local PATH="$ROOT/stub-git:$PATH" STUB_GIT_MODE=partial-checkout
  check "exit 2" rc_is 2
  check "check failed names the snapshot" line_in_err 'check failed: ' snapshot
  check "labelled" labelled
}

c_read_tree_fails() {
  new_case local
  run_local PATH="$ROOT/stub-git:$PATH" STUB_GIT_MODE=fail-read-tree STUB_LOG="$CASE/git.log"
  check "exit 2" rc_is 2
  check "check failed names read-tree" line_in_err 'check failed: ' read-tree
  check "no list holds an entry from a snapshot" no_lists
  check "no checkout-index call" test ! -s "$CASE/git.log"
}

c_unmanaged_newline() {
  local q
  new_case local
  home_add $'.agents/skills/nl\ndir/SKILL.md'
  printf -v q '%q' $'.agents/skills/nl\ndir'
  run_local
  check "exit 1" rc_is 1
  check "the path appears once, in printf %q form" test "$(count_lines "unmanaged: $q")" == 1
}

c_unmanaged_fails_with_conflict() {
  new_case local
  restore_find_skills
  commit_all "restore find-skills"
  run_local PATH="$ROOT/stub-chezmoi:$PATH" STUB_CHEZMOI_MODE=fail-unmanaged
  check "exit 2" rc_is 2
  check "labelled" labelled
}

c_source_real_symlink() {
  new_case local
  ln -s bash-scripting "$SRC/dot_agents/skills/lnk"
  commit_all "a real symlink in the source"
  run_local
  check "exit 2" rc_is 2
  check "RESULT 2" result_last
  check "the diagnostic names the real symlink" \
    err_has 'check failed: cannot audit a real symlink in the source tree: dot_agents/skills/lnk'
  check "labelled" labelled
}

# unreadable_case <temp list> <stub folder> <expected diagnostic> [home or source setup...]:
# the stub breaks the named list after the step writes it, as LIST_MODE says (default
# write-only; see the find stub).
unreadable_case() {
  local list="$1" stub="$2" diag="$3"
  shift 3
  new_case local
  if (($#)); then "$@"; fi
  run_local PATH="$ROOT/$stub:$PATH" STUB_CHEZMOI_MODE=unreadable STUB_UNREADABLE="$list" \
    STUB_LIST_MODE="${LIST_MODE:-write-only}"
  check "exit 2" rc_is 2
  check "RESULT 2" result_last
  check "the diagnostic names the list" err_has "check failed: $diag"
  check "labelled" labelled
}
find_skills_tracked() {
  restore_find_skills
  commit_all "restore find-skills"
}
c_sources_unreadable() {
  unreadable_case sources stub-find "cannot read the list of the snapshot's skill files" find_skills_tracked
  check "the tracked find-skills is no drop candidate" list_lacks drop .agents/skills/find-skills
}
c_targets_unreadable() {
  unreadable_case targets stub-chezmoi 'cannot read the output of chezmoi target-path'
}
c_unmanaged_unreadable() {
  unreadable_case unmanaged stub-chezmoi 'cannot read the output of chezmoi unmanaged' \
    home_add .agents/skills/extra-a/SKILL.md
}
c_managed_unreadable() {
  unreadable_case managed stub-chezmoi 'cannot read the output of chezmoi managed'
  check "no ignored entry from an empty managed list" list_is ignored
}
c_entries_unreadable() {
  unreadable_case entries stub-find 'cannot read the entries of .agents/skills' \
    home_add .codex/skills/.system/SKILL.md
}

c_sources_folder() {
  LIST_MODE=folder unreadable_case sources stub-find "cannot read the list of the snapshot's skill files" \
    find_skills_tracked
  check "the tracked find-skills is no drop candidate" list_lacks drop .agents/skills/find-skills
}
c_targets_folder() {
  LIST_MODE=folder unreadable_case targets stub-chezmoi 'cannot read the output of chezmoi target-path'
}
c_unmanaged_folder() {
  LIST_MODE=folder unreadable_case unmanaged stub-chezmoi 'cannot read the output of chezmoi unmanaged' \
    home_add .agents/skills/extra-a/SKILL.md
}
c_managed_folder() {
  LIST_MODE=folder unreadable_case managed stub-chezmoi 'cannot read the output of chezmoi managed'
  check "no ignored entry from an empty managed list" list_is ignored
}
c_entries_folder() {
  LIST_MODE=folder unreadable_case entries stub-find 'cannot read the entries of .agents/skills' \
    home_add .codex/skills/.system/SKILL.md
}
c_sources_unfinished() {
  LIST_MODE=unfinished unreadable_case sources stub-find "cannot read the list of the snapshot's skill files"
}
c_targets_unfinished() {
  LIST_MODE=unfinished unreadable_case targets stub-chezmoi 'cannot read the output of chezmoi target-path'
}

c_old_bash_stderr_closed() {
  new_case local
  set +e
  (cd "$ROOT/elsewhere" && /bin/bash "$SUT" --local "$HOMEDIR" "$SRC") >"$CASE/out" 2>&-
  RC=$?
  set -e
  : >"$CASE/err"
  check "exit 2" rc_is 2
  check "empty stdout" out_empty
}

c_local_uses_checked_bash() {
  new_case local
  run_local PATH="$ROOT/stub-bash:$PATH" STUB_BASH_LOG="$CASE/bash.log"
  check "exit 0" rc_is 0
  check "RESULT 0 is the last line" result_last
  check "the bash first on PATH never ran" test ! -e "$CASE/bash.log"
}

c_marker_unreadable() {
  new_case local
  k3s_as_link
  run_local PATH="$ROOT/stub-git:$PATH" STUB_GIT_MODE=unreadable-marker \
    STUB_MARKER_PATH='*/dot_agents/skills/symlink_k3s-upgrade'
  check "exit 2" rc_is 2
  check "the diagnostic names the marker" \
    err_has 'check failed: cannot read the link marker dot_agents/skills/symlink_k3s-upgrade'
  check "labelled" labelled
}

c_template_link_marker() {
  new_case local
  printf 'bash-scripting\n' >"$SRC/dot_agents/skills/symlink_tl.tmpl"
  commit_all "a template link marker"
  run_local
  check "exit 2" rc_is 2
  check "the diagnostic names the template" \
    err_has 'check failed: cannot read the template link dot_agents/skills/symlink_tl.tmpl'
  check "labelled" labelled
}

c_live_target_final_newline() {
  local q
  new_case local
  k3s_as_link
  rm -rf "$HOMEDIR/.agents/skills/k3s-upgrade"
  ln -s $'bash-scripting\n' "$HOMEDIR/.agents/skills/k3s-upgrade"
  printf -v q '%q' $'bash-scripting\n'
  run_local
  check "exit 1" rc_is 1
  check "the live target keeps its line break and differs from the committed one" line_has 'conflict: ' \
    "the home holds at .agents/skills/k3s-upgrade: a dangling link to $q; its target differs from the committed one, bash-scripting"
}

c_live_base_final_newline() {
  local q
  new_case local
  k3s_as_link
  rm -rf "$HOMEDIR/.agents/skills/k3s-upgrade"
  mkdir -p "$HOMEDIR/.agents/skills/kdir"$'\n'/scripts
  ln -s $'kdir\n' "$HOMEDIR/.agents/skills/k3s-upgrade"
  printf -v q '%q' $'.agents/skills/kdir\n/scripts'
  run_local
  check "exit 1" rc_is 1
  check "the path through the live link keeps the line break" line_has 'conflict: ' \
    "a Linux apply reaches .agents/skills/k3s-upgrade/scripts (resolves to $q); the home holds there: a real folder"
}

c_committed_folder_final_newline() {
  local q
  new_case local
  printf '../../.agents/skills/s9\n/.\n' >"$SRC/dot_claude/skills/symlink_s9"
  src_add dot_agents/skills/s9/SKILL.md
  mkdir "$SRC/dot_agents/skills/s9"$'\n'
  printf 'x\n' >"$SRC/dot_agents/skills/s9"$'\n'/SKILL.md
  block_add .claude/skills/s9/SKILL.md
  commit_all "s9 names a folder whose name ends in a line break"
  printf -v q '%q' $'.agents/skills/s9\n/SKILL.md'
  run_local
  check "exit 1" rc_is 1
  check "the snapshot item names the folder with the line break" line_has 'conflict: ' \
    'in the snapshot' "which names or holds the tracked target $q"
  check "the snapshot item does not name the sibling without it" no_line_has 'conflict: ' \
    'which names or holds the tracked target .agents/skills/s9/SKILL.md'
}

c_link_to_home() {
  new_case local
  printf '../..\n' >"$SRC/dot_claude/skills/symlink_s"
  src_add dot_agents/skills/x/SKILL.md
  block_add .claude/skills/s/.agents/skills/x
  commit_all "a link to the home itself and a line through it"
  ln -s ../.. "$HOMEDIR/.claude/skills/s"
  run_local
  check "exit 1" rc_is 1
  check "the snapshot item names the tracked target through the home" line_has 'conflict: ' \
    'in the snapshot, .claude/skills/s names the home, so .claude/skills/s/.agents/skills/x resolves to .agents/skills/x, which names or holds the tracked target .agents/skills/x/SKILL.md'
  check "the walk says where the first folder resolves" line_has 'conflict: ' \
    'the home holds at .claude/skills/s/.agents (resolves to .agents): a real folder'
  check "the line's path resolves below the home" line_has 'conflict: ' \
    'a Linux apply reaches .claude/skills/s/.agents/skills/x (resolves to .agents/skills/x)'
}

c_link_to_home_absolute() {
  local home
  new_case local
  home="$(cd -P "$HOMEDIR" && pwd)"
  printf '%s\n' "$home" >"$SRC/dot_claude/skills/symlink_s"
  src_add dot_agents/skills/x/SKILL.md
  block_add .claude/skills/s/.agents/skills/x
  commit_all "an absolute link to the home itself and a line through it"
  ln -s "$home" "$HOMEDIR/.claude/skills/s"
  run_local
  check "exit 1" rc_is 1
  check "the snapshot item names the tracked target through the home" line_has 'conflict: ' \
    'in the snapshot, .claude/skills/s names the home' 'which names or holds the tracked target .agents/skills/x/SKILL.md'
  check "the line's path resolves below the home" line_has 'conflict: ' \
    'a Linux apply reaches .claude/skills/s/.agents/skills/x (resolves to .agents/skills/x)'
}

c_linked_root_ignored() {
  new_case local
  mv "$HOMEDIR/.codex/skills" "$HOMEDIR/codex-skills"
  ln -s ../codex-skills "$HOMEDIR/.codex/skills"
  home_add codex-skills/.system/SKILL.md
  run_local
  check "exit 0" rc_is 0
  check "the ignored list is exactly the entry below the linked root" list_is ignored .codex/skills/.system
  check "no unmanaged entry" list_is unmanaged
}

c_home_name_final_newline() {
  new_case local
  HOMEDIR="$CASE/home"$'\n'
  cp -a "$ROOT/base-home" "$HOMEDIR"
  home_add .agents/skills/extra-a/SKILL.md
  run_local
  check "exit 1" rc_is 1
  check "the unmanaged folder of the home with the line break" list_is unmanaged .agents/skills/extra-a
  check "the drop list holds the 20 block lines" list_is drop "${BLOCK20[@]}"
}

c_source_name_final_newline() {
  new_case local
  SRC="$CASE/src"$'\n'
  cp -a "$ROOT/base-src" "$SRC"
  restore_find_skills
  commit_all "restore find-skills"
  run_local
  check "exit 1" rc_is 1
  check "the conflict from the source with the line break" line_has 'conflict: ' \
    'the remove line .agents/skills/find-skills covers'
}

c_old_bash() {
  new_case local
  local major minor
  read -r major minor < <(/bin/bash -c 'printf "%s %s\n" "${BASH_VERSINFO[0]}" "${BASH_VERSINFO[1]}"')
  if ((major > 4 || (major == 4 && minor >= 4))); then
    check "this host has no bash older than 4.4 at /bin/bash, so the case cannot run (a host limit, not a script failure)" false
    return
  fi
  set +e
  (cd "$ROOT/elsewhere" && /bin/bash "$SUT" --local "$HOMEDIR" "$SRC") >"$CASE/out" 2>"$CASE/err"
  RC=$?
  set -e
  check "exit 2" rc_is 2
  check "stderr is exactly the version diagnostic" err_is 'check failed: bash 4.4 or later is needed'
  check "empty stdout" out_empty
}

# --- cases: the pod, through the stub kubectl --------------------------------------------

c_pod_newline_interpreter() {
  local q
  new_case remote
  home_add $'.agents/skills/nl\ndir/SKILL.md'
  printf -v q '%q' $'.agents/skills/nl\ndir'
  run_remote
  check "exit 1" rc_is 1
  check "the path appears once, in printf %q form" test "$(count_lines "unmanaged: $q")" == 1
  check "exec received EXPECTED = the source's HEAD" grep -Fq -- \
    "-- env EXPECTED=$(git -C "$SRC" rev-parse HEAD) bash -s" "$CASE/kubectl.log"
}

c_pod_get_fails() {
  new_case remote
  run_remote KSTUB_GET_RC=1
  check "exit 2" rc_is 2
  check "check failed names the pod lookup" line_in_err 'check failed: ' pod
  check "no exec" no_exec
}
no_exec() { absent '^exec' "$CASE/kubectl.log"; }

c_pod_terminating_first() {
  new_case remote
  pod_json claude-telegram-old:True:yes claude-telegram-new:True:no >"$CASE/pods.json"
  run_remote KSTUB_PODS="$CASE/pods.json"
  check "exit 0" rc_is 0
  check "the check runs in the second pod" grep -q '^exec -i -n claude-telegram claude-telegram-new -c sync -- ' \
    "$CASE/kubectl.log"
}

c_pod_two_ready() {
  new_case remote
  pod_json claude-telegram-a:True:no claude-telegram-b:True:no >"$CASE/pods.json"
  run_remote KSTUB_PODS="$CASE/pods.json"
  check "exit 2" rc_is 2
  check "check failed names more than one pod" line_in_err 'check failed: ' 'more than one'
  check "no exec" no_exec
}

c_pod_not_ready_first() {
  new_case remote
  pod_json claude-telegram-a:False:no claude-telegram-b:True:no >"$CASE/pods.json"
  run_remote KSTUB_PODS="$CASE/pods.json"
  check "exec receives exactly the second pod's name" grep -q \
    '^exec -i -n claude-telegram claude-telegram-b -c sync -- ' "$CASE/kubectl.log"
  check "exec never receives the first" absent 'claude-telegram-a' "$CASE/kubectl.log"
}

c_pod_none_ready() {
  new_case remote
  pod_json claude-telegram-a:False:no >"$CASE/pods.json"
  run_remote KSTUB_PODS="$CASE/pods.json"
  check "exit 2" rc_is 2
  check "check failed names no Ready pod" line_in_err 'check failed: ' 'no Ready pod'
  check "exec is never called" no_exec
}

c_pod_canned_result_2() {
  new_case remote
  canned "$LABEL"$'\nRESULT 2\n' $'check failed: the pod says so\n' 0
  run_remote "${CANNED[@]}"
  check "exit 2" rc_is 2
  check "the Mac prints the pod's line" err_has 'check failed: the pod says so'
  check "stdout is the pod's stdout, byte for byte" cmp -s "$CASE/out" "$CASE/canned.out"
}

c_pod_exec_fails_silently() {
  new_case remote
  canned '' '' 1
  run_remote "${CANNED[@]}"
  check "exit 2" rc_is 2
  check "the whole output is the incomplete-response line" whole_output_incomplete
}
whole_output_incomplete() { out_empty && err_is "$INCOMPLETE"; }

c_pod_exec_fails_after_result() {
  new_case remote
  canned $'drop: .agents/skills/autofix\nRESULT 0\n' '' 1
  run_remote "${CANNED[@]}"
  check "exit 2" rc_is 2
  check "the whole output is the incomplete-response line" whole_output_incomplete
}

c_pod_bad_result_lines() {
  local fmt
  new_case remote
  for fmt in 'drop: .agents/skills/autofix\n' 'drop: .agents/skills/autofix\nRESULT 7\n' \
    'drop: .agents/skills/autofix\nRESULT 1\nanother line\n' 'drop: .agents/skills/autofix\nRES\0ULT 0\n' \
    'drop: .agents/skills/auto\0fix\nRESULT 0\n' 'drop: .agents/skills/autofix\nRESULT 0'; do
    canned_fmt "$fmt" $'check failed: pod stderr that must stay hidden\n' 0
    run_remote "${CANNED[@]}"
    check "exit 2 for $fmt" rc_is 2
    check "only the incomplete-response line for $fmt" whole_output_incomplete
  done
}

c_pod_read_prefix_fails() {
  local valid=$'drop: .agents/skills/autofix\nRESULT 0\n'
  new_case remote
  canned "${valid}extra line"$'\n' $'check failed: pod stderr that must stay hidden\n' 0
  run_remote "${CANNED[@]}" PATH="$ROOT/stub-cat:$ROOT/stub-kubectl:$PATH" STUB_CAT_MODE=prefix-fail \
    STUB_CAT_BYTES="${#valid}"
  check "exit 2" rc_is 2
  check "empty stdout" out_empty
  check "stderr is exactly the read diagnostic" err_is 'check failed: cannot read the response from the pod'
}

c_mac_script_write_fails() {
  new_case remote
  run_remote PATH="$ROOT/stub-mktemp:$ROOT/stub-kubectl:$PATH" KSTUB_MKTEMP_BLOCK=script
  check "exit 2" rc_is 2
  check "empty stdout" out_empty
  check "stderr is exactly the write diagnostic" err_is 'check failed: cannot write the pod script'
  check "no exec" no_exec
}

run_remote_closed() { # run_remote_closed out|err [VAR=value...]: run_remote with that stream closed
  local which="$1"
  shift
  # The runner's VERBOSE output reads both files, so the closed stream's file must exist.
  : >"$CASE/$which"
  set +e
  if [[ "$which" == out ]]; then
    (cd "$ROOT/elsewhere" && env HOME="$HOMEDIR" PATH="$ROOT/stub-kubectl:$PATH" KSTUB_LOG="$CASE/kubectl.log" \
      KSTUB_PODS="$ROOT/pods-one.json" KSTUB_HOME="$HOMEDIR" "$@" "$REAL_BASH" "$SUT") >&- 2>"$CASE/err"
  else
    (cd "$ROOT/elsewhere" && env HOME="$HOMEDIR" PATH="$ROOT/stub-kubectl:$PATH" KSTUB_LOG="$CASE/kubectl.log" \
      KSTUB_PODS="$ROOT/pods-one.json" KSTUB_HOME="$HOMEDIR" "$@" "$REAL_BASH" "$SUT") >"$CASE/out" 2>&-
  fi
  RC=$?
  set -e
}

c_pod_print_fails() {
  new_case remote
  canned $'drop: .agents/skills/autofix\nRESULT 0\n' '' 0
  run_remote_closed out "${CANNED[@]}"
  check "exit 2" rc_is 2
  check "the print diagnostic" err_has 'check failed: cannot print the response from the pod'
}

c_pod_err_print_fails() {
  new_case remote
  canned $'drop: .agents/skills/autofix\nRESULT 1\n' $'check failed: from the pod\n' 0
  run_remote_closed err "${CANNED[@]}"
  check "exit 2" rc_is 2
  check "no list reaches stdout" out_empty
}

# broken_pipe: sets BROKEN_FD to the write end of a fifo that has no reader, so every write to
# it raises SIGPIPE. The test opens the fifo read-write first, because a write-only open would
# wait for a reader; then it closes that read-write end.
broken_pipe() {
  local r
  mkfifo "$CASE/fifo"
  exec {r}<>"$CASE/fifo"
  exec {BROKEN_FD}>"$CASE/fifo"
  exec {r}<&-
}

c_pod_reader_gone() {
  new_case remote
  canned $'drop: .agents/skills/autofix\nRESULT 0\n' '' 0
  broken_pipe
  : >"$CASE/out"
  set +e
  (cd "$ROOT/elsewhere" && env HOME="$HOMEDIR" PATH="$ROOT/stub-kubectl:$PATH" KSTUB_LOG="$CASE/kubectl.log" \
    KSTUB_PODS="$ROOT/pods-one.json" KSTUB_HOME="$HOMEDIR" "${CANNED[@]}" "$REAL_BASH" "$SUT") \
    1>&"$BROKEN_FD" 2>"$CASE/err"
  RC=$?
  set -e
  check "exit 2, not death by SIGPIPE" rc_is 2
  check "the print diagnostic" err_has 'check failed: cannot print the response from the pod'
}

stderr_broken() {
  local bash="$1"
  shift
  broken_pipe
  : >"$CASE/err"
  set +e
  (cd "$ROOT/elsewhere" && "$bash" "$SUT" "$@") >"$CASE/out" 2>&"$BROKEN_FD"
  RC=$?
  set -e
}

c_old_bash_stderr_broken() {
  new_case local
  stderr_broken /bin/bash --local "$HOMEDIR" "$SRC"
  check "exit 2, not death by SIGPIPE" rc_is 2
  check "empty stdout" out_empty
}

c_usage_stderr_broken() {
  new_case local
  stderr_broken "$REAL_BASH" --local "$HOMEDIR"
  check "exit 2, not death by SIGPIPE" rc_is 2
  check "empty stdout" out_empty
}

c_die_stderr_broken() {
  new_case local
  stderr_broken "$REAL_BASH" --local "$HOMEDIR" "$CASE/no-such-source"
  check "exit 2, not death by SIGPIPE" rc_is 2
  check "empty stdout" out_empty
}

c_targets_stray_nul() {
  LIST_MODE=stray-nul unreadable_case targets stub-chezmoi 'cannot read the output of chezmoi target-path'
}

wc_case() {
  new_case local
  run_local PATH="$ROOT/stub-wc:$PATH" STUB_WC_MODE="$1"
  check "exit 2" rc_is 2
  check "RESULT 2" result_last
  check "the diagnostic names the list" err_has "check failed: cannot read the list of the snapshot's skill files"
  check "labelled" labelled
}
c_wc_count_then_fails() { wc_case count-then-fail; }
c_wc_hex_count() { wc_case hex; }

c_usage_stderr_closed() {
  new_case local
  set +e
  (cd "$ROOT/elsewhere" && "$REAL_BASH" "$SUT" --local "$HOMEDIR") >"$CASE/out" 2>&-
  RC=$?
  set -e
  : >"$CASE/err"
  check "exit 2" rc_is 2
}

c_pod_containers_ready_only() {
  new_case remote
  pod_json claude-telegram-a:False:no:True claude-telegram-b:True:no >"$CASE/pods.json"
  run_remote KSTUB_PODS="$CASE/pods.json"
  check "exit 0" rc_is 0
  check "exec receives the pod whose Ready condition is True" grep -q \
    '^exec -i -n claude-telegram claude-telegram-b -c sync -- ' "$CASE/kubectl.log"
  check "exec never receives the pod with only ContainersReady" absent 'claude-telegram-a' "$CASE/kubectl.log"
}

c_pod_conflict() {
  new_case remote
  restore_find_skills
  commit_all "restore find-skills"
  publish
  run_remote
  check "exit 1" rc_is 1
  check "the conflict list" line_has 'conflict: ' 'the remove line .agents/skills/find-skills covers'
}

c_pod_revision_mismatch() {
  new_case remote
  publish
  src_add dot_agents/skills/newer/SKILL.md
  commit_all "a newer commit"
  run_remote
  check "exit 2" rc_is 2
  check "check failed names the revision mismatch" line_in_err "check failed: the pod's source is at " \
    "$(git -C "$SRC" rev-parse HEAD^)"
}

c_pod_head_moves() {
  new_case remote
  run_remote KSTUB_POD_PATH="$ROOT/stub-chezmoi" STUB_CHEZMOI_MODE=commit-before-unmanaged STUB_SRC="$SRC"
  check "exit 2" rc_is 2
  check "the source moved" err_has "check failed: the pod's source moved during the check"
  check "labelled" labelled
}

c_pod_fetch_fails() {
  new_case remote
  git -C "$SRC" remote set-url origin "$CASE/missing.git"
  run_remote
  check "exit 2" rc_is 2
  check "check failed names the fetch" line_in_err 'check failed: ' fetch
  check "no kubectl call" test ! -s "$CASE/kubectl.log"
}

c_pod_no_master_branch() {
  new_case remote
  git -C "$SRC" fetch -q origin
  git -C "$SRC" config fetch.prune false
  git -C "$BARE" branch -m master main
  run_remote
  check "exit 2" rc_is 2
  check "check failed names the fetch of refs/heads/master" line_in_err 'check failed: ' refs/heads/master
  check "no kubectl call" test ! -s "$CASE/kubectl.log"
}

c_pod_checkout_behind() {
  local tip
  new_case remote
  src_add dot_agents/skills/newer/SKILL.md
  commit_all "a newer commit"
  publish
  tip="$(git -C "$SRC" rev-parse HEAD)"
  git -C "$SRC" reset -q --hard HEAD^
  canned $'RESULT 0\n' '' 0
  run_remote "${CANNED[@]}"
  check "the recorded EXPECTED is origin's tip" grep -Fq -- "EXPECTED=$tip " "$CASE/kubectl.log"
}

c_pod_rev_parse_fails() {
  new_case remote
  run_remote PATH="$ROOT/stub-git:$ROOT/stub-kubectl:$PATH" STUB_GIT_MODE=fail-origin-rev-parse
  check "exit 2" rc_is 2
  check "the revision diagnostic" err_has 'check failed: cannot read refs/remotes/origin/master'
  check "no kubectl call" test ! -s "$CASE/kubectl.log"
}

c_pod_dirty() {
  new_case remote
  printf 'edit\n' >>"$SRC/dot_agents/skills/k3s-upgrade/SKILL.md"
  run_remote
  check "exit 2" rc_is 2
  check "the source is dirty" err_has "check failed: the pod's source is dirty"
}

c_pod_untracked_only() {
  new_case remote
  git -C "$SRC" config status.showUntrackedFiles no
  src_add dot_agents/skills/k3s-upgrade/notes.md
  run_remote
  check "exit 2" rc_is 2
  check "RESULT 2" result_last
  check "the source is dirty" err_has "check failed: the pod's source is dirty"
}

c_pod_status_fails() {
  new_case remote
  run_remote KSTUB_POD_PATH="$ROOT/stub-git" STUB_GIT_MODE=status-128
  check "exit 2" rc_is 2
  check "RESULT 2" result_last
  check "check failed names git status" line_in_err 'check failed: ' 'git status'
  check "labelled" labelled
}

c_pod_rm_fails() {
  new_case remote
  mkdir "$CASE/podtmp"
  run_remote KSTUB_POD_PATH="$ROOT/stub-rm" KSTUB_POD_TMPDIR="$CASE/podtmp"
  check "the kept temp folder is in the pod's TMPDIR" test -n "$(find "$CASE/podtmp" -mindepth 1 -print -quit)"
  check "exit 2" rc_is 2
  check "check failed: cannot remove" err_has 'check failed: cannot remove '
  check "RESULT 2" result_last
  check "labelled" labelled
}

# A failed cleanup on the Mac must not change the exit status. The canned answer keeps the pod's
# own rm out of these runs.
c_mac_rm_fails() {
  local code
  new_case remote
  for code in 0 1 2; do
    canned "RESULT $code"$'\n' '' 0
    run_remote MAC_RM_FAILS=1 "${CANNED[@]}"
    check "RESULT $code: exit $code" rc_is "$code"
    check "RESULT $code: stdout" test "$(cat "$CASE/out")" == "RESULT $code"
  done
  canned 'RESULT 0' '' 0
  run_remote MAC_RM_FAILS=1 "${CANNED[@]}"
  check "a cut-off answer: exit 2" rc_is 2
  check "a cut-off answer: the diagnostic" err_is 'check failed: incomplete response from the pod'
}

# Self-tests: a fixture or file that the suite cannot read must fail, not look like an empty one.
c_suite_missing_pods_fixture() {
  new_case remote
  run_remote KSTUB_PODS="$CASE/missing.json"
  check "exit 2" rc_is 2
  check "the stub's failure reaches the script" err_has 'check failed: kubectl get pods -n claude-telegram failed'
}
c_suite_not_found() {
  new_case remote
  # shellcheck disable=SC2034 # the helpers read CASE
  local CASE="$CASE/empty" helper
  mkdir "$CASE"
  for helper in 'out_lacks x' unlabelled no_lists 'list_lacks drop x' 'no_line_has drop x' \
    'list_is drop' out_empty err_lacks_lookup no_exec no_full; do
    # shellcheck disable=SC2086 # each entry is a helper and its arguments
    check "$helper: missing file" test -z "$($helper 2>/dev/null && echo passed)"
    : >"$CASE/out" && : >"$CASE/err" && : >"$CASE/kubectl.log"
    # shellcheck disable=SC2086
    check "$helper: empty file" test -n "$($helper && echo passed)"
    rm "$CASE/out" "$CASE/err" "$CASE/kubectl.log"
  done
  printf 'exec x\nfull\n' >"$CASE/kubectl.log"
  check "no_exec: an exec fails" test -z "$(no_exec && echo passed)"
  check "no_full: a full check fails" test -z "$(no_full && echo passed)"
  mkdir "$CASE/out"
  check "a folder at the stdout path is not readable output" test -z "$(out_readable && echo passed)"
}
c_suite_log_unwritable() {
  new_case remote
  run_remote KSTUB_LOG="$CASE/missing/kubectl.log"
  check "exit 2" rc_is 2
  check "the stub's failure reaches the script" err_has 'check failed: kubectl get pods -n claude-telegram failed'
}

c_pod_tmpdir_empty() {
  new_case remote
  mkdir "$CASE/podtmp"
  run_remote KSTUB_POD_TMPDIR="$CASE/podtmp"
  check "exit 0" rc_is 0
  check "the pod's TMPDIR is empty again" test -z "$(find "$CASE/podtmp" -mindepth 1 -print -quit)"
}

# --- --wait ------------------------------------------------------------------------------

WAIT_USAGE='[--wait | --local <home> <source>]'
CLOCK_ERR='check failed: cannot read the clock'
PROBE_ERR="check failed: cannot read the pod's HEAD"

wait_run() { run_remote WAIT_STUBS=1 LEFTOVER_WAIT_POLL=0 "$@" -- --wait; }
events() { grep -E '^(fetch|probe|full|sleep [0-9]+)$' "$CASE/kubectl.log" | paste -sd ' ' - || true; }
# The log must exist: an unreadable log would also give an empty trace.
events_is() { [[ -f "$CASE/kubectl.log" ]] && [[ "$(events)" == "$1" ]]; }
log_is() { [[ -f "$CASE/kubectl.log" ]] && cmp -s "$CASE/kubectl.log" <(printf '%s' "$1"); }
reads_are() { [[ "$(cat "$CASE/clock.reads")" == "$1" ]]; }
mismatch_line() { # mismatch_line <pod's commit> <origin's commit>
  grep -Fxq -- "check failed: the pod's source is at $1, not at $2" "$CASE/err"
}
no_exec_line() { absent '^exec ' "$CASE/kubectl.log"; }
no_mismatch() { absent -F "the pod's source is at" "$CASE/err"; }
full_expected() { sed -n 's/^exec .* -- env EXPECTED=\([0-9a-f]*\) bash -s $/\1/p' "$CASE/kubectl.log" | tail -n 1; }
origin_tip() { git -C "$BARE" rev-parse refs/heads/master; }
probe_count() { grep -cx probe "$CASE/kubectl.log" 2>/dev/null || true; }
no_full() { absent -x full "$CASE/kubectl.log"; }

# pod_behind: publishes a commit that the pod's checkout lacks; sets TIP to it.
pod_behind() {
  src_add notes/newer.txt
  commit_all "a newer commit"
  publish
  TIP="$(git -C "$SRC" rev-parse HEAD)"
  git -C "$SRC" reset -q --hard HEAD^
}

# keep_run <name>: also empties the log, so the next run's events start empty.
keep_run() {
  printf '%s\n' "$RC" >"$CASE/$1.rc"
  cp "$CASE/out" "$CASE/$1.out"
  cp "$CASE/err" "$CASE/$1.err"
  : >"$CASE/kubectl.log"
}
same_run_as() {
  [[ "$RC" == "$(cat "$CASE/$1.rc")" ]] && cmp -s "$CASE/out" "$CASE/$1.out" && cmp -s "$CASE/err" "$CASE/$1.err"
}

c_wait_current() {
  new_case remote
  run_remote WAIT_STUBS=1
  keep_run plain
  wait_run
  check "the same rc, stdout and stderr as a plain run" same_run_as plain
  check "one poll, then the full check" events_is 'fetch probe full'
  check "EXPECTED is origin's tip" test "$(full_expected)" == "$(origin_tip)"
}

c_wait_catches_up() {
  new_case remote
  pod_behind
  wait_run KSTUB_CATCHUP_AT=3 KSTUB_CATCHUP_TO="$TIP"
  check "three polls, then the full check" events_is 'fetch probe sleep 0 fetch probe sleep 0 fetch probe full'
  check "exit 0" rc_is 0
  check "no mismatch line" no_mismatch
  keep_run wait
  run_remote WAIT_STUBS=1
  check "the same rc, stdout and stderr as a plain run at the tip" same_run_as wait
}

c_wait_follows_origin() {
  new_case remote
  pod_behind
  wait_run KSTUB_PUSH_AT=2 KSTUB_CATCHUP_AT=4 KSTUB_CATCHUP_TO=pushed
  check "four polls, then the full check" \
    events_is 'fetch probe sleep 0 fetch probe sleep 0 fetch probe sleep 0 fetch probe full'
  check "EXPECTED is the pushed tip" test "$(full_expected)" == "$(cat "$CASE/pushed")"
  check "exit 0" rc_is 0
  check "no mismatch line" no_mismatch
  keep_run wait
  run_remote WAIT_STUBS=1
  check "the same rc, stdout and stderr as a plain run at the pushed tip" same_run_as wait
}

c_wait_no_refetch() {
  new_case remote
  pod_behind
  wait_run KSTUB_CATCHUP_AT=1 KSTUB_CATCHUP_TO="$TIP" KSTUB_PUSH_AT=1
  check "no fetch after the matching probe" events_is 'fetch probe full'
  check "EXPECTED is the tip the poll fetched" test "$(full_expected)" == "$TIP"
  check "exit 0" rc_is 0
}

c_wait_moves_after_match() {
  new_case remote
  wait_run KSTUB_MOVE_AFTER=1
  check "exit 2" rc_is 2
  check "the mismatch line" mismatch_line "$(git -C "$SRC" rev-parse HEAD)" "$(origin_tip)"
  check "one poll, then the full check" events_is 'fetch probe full'
}

c_wait_limit() {
  new_case remote
  pod_behind
  wait_run LEFTOVER_WAIT_LIMIT=5 LEFTOVER_WAIT_POLL=1 KSTUB_PROBE_COST=1
  check "exit 2" rc_is 2
  check "the mismatch line" mismatch_line "$(git -C "$SRC" rev-parse HEAD)" "$TIP"
  check "three polls, then the plain run" \
    events_is 'fetch probe sleep 1 fetch probe sleep 1 fetch probe fetch full'
  check "no probe failure" absent -F "$PROBE_ERR" "$CASE/err"
}

c_wait_match_at_zero() {
  new_case remote
  run_remote WAIT_STUBS=1
  keep_run plain
  wait_run LEFTOVER_WAIT_LIMIT=0 KSTUB_PROBE_COST=1
  check "the match after the deadline runs the full check" events_is 'fetch probe full'
  check "EXPECTED is origin's tip" test "$(full_expected)" == "$(origin_tip)"
  check "the same rc, stdout and stderr as a plain run" same_run_as plain
}

c_wait_limit_zero() {
  new_case remote
  pod_behind
  wait_run LEFTOVER_WAIT_LIMIT=0 KSTUB_PUSH_AT=1
  check "exit 2" rc_is 2
  check "one poll, then the plain run" events_is 'fetch probe fetch full'
  check "the plain run fetches the pushed tip" test "$(full_expected)" == "$(cat "$CASE/pushed")"
}

c_wait_sleep_capped() {
  new_case remote
  pod_behind
  wait_run LEFTOVER_WAIT_LIMIT=3 LEFTOVER_WAIT_POLL=60 KSTUB_PROBE_COST=1
  check "the sleep ends at the deadline" events_is 'fetch probe sleep 2 fetch full'
  check "exit 2" rc_is 2
  check "the mismatch line" mismatch_line "$(git -C "$SRC" rev-parse HEAD)" "$TIP"
}

c_wait_clock_reads_once() {
  new_case remote
  pod_behind
  wait_run KSTUB_CLOCK_TICK=1 LEFTOVER_WAIT_LIMIT=3 LEFTOVER_WAIT_POLL=60
  check "one clock read sets the sleep" events_is 'fetch probe sleep 2 fetch full'
  check "three clock reads" reads_are 3
}

clock_case() { # clock_case <expected events> <VAR=value...>
  local want="$1"
  shift
  new_case remote
  pod_behind
  wait_run "$@"
  check "exit 2" rc_is 2
  check "the clock diagnostic" err_is "$CLOCK_ERR"
  check "the events so far" events_is "$want"
  if [[ -z "$want" ]]; then check "an empty log" log_is ''; fi
}
c_wait_clock_fails_start() { clock_case '' KSTUB_CLOCK_FAIL_AT=1:rc; }
c_wait_clock_fails_after_probe() { clock_case 'fetch probe' KSTUB_CLOCK_FAIL_AT=2:junk; }
c_wait_clock_fails_after_sleep() { clock_case 'fetch probe sleep 0' KSTUB_CLOCK_FAIL_AT=3:rc LEFTOVER_WAIT_LIMIT=5; }
c_wait_clock_no_newline() { clock_case '' KSTUB_CLOCK_FAIL_AT=1:nonl; }
c_wait_clock_two_newlines() { clock_case '' KSTUB_CLOCK_FAIL_AT=1:twonl; }
c_wait_clock_before_vars() { clock_case '' KSTUB_CLOCK_FAIL_AT=1:rc LEFTOVER_WAIT_POLL=1x; }

probe_case() { # probe_case <printf format> [VAR=value...]: the probe answers with the format
  local fmt="$1"
  shift
  new_case remote
  wait_run KSTUB_PROBE_FMT="$fmt" "$@"
  check "exit 2" rc_is 2
  check "the probe diagnostic" err_is "$PROBE_ERR"
  check "one poll, no full check" events_is 'fetch probe'
}
wait_tip() { git -C "$ROOT/base-src" rev-parse HEAD; }
c_wait_probe_fails() { probe_case "$(wait_tip)\n" KSTUB_PROBE_RC=1; }
c_wait_probe_junk_cr() { probe_case "$(wait_tip)\r"; }
c_wait_probe_junk_short() { probe_case "$(wait_tip | cut -c1-39)\n"; }
c_wait_probe_junk_two_lines() { probe_case "$(wait_tip)\n$(wait_tip)\n"; }
c_wait_probe_junk_nonhex() { probe_case "g$(wait_tip | cut -c2-)\n"; }
c_wait_probe_junk_newline_inside() { probe_case "$(wait_tip | cut -c1-20)\n$(wait_tip | cut -c21-40)"; }
c_wait_probe_junk_newline_count() { probe_case "$(wait_tip | cut -c1-19)\n$(wait_tip | cut -c21-40)\n"; }
c_wait_probe_junk_nul() { probe_case "$(wait_tip | cut -c1-20)\0000$(wait_tip | cut -c21-40)\n"; }

c_wait_pod_gone() {
  new_case remote
  pod_behind
  pod_json claude-telegram-56c8bf4687-n8zdz:False:no >"$CASE/pods-none.json"
  wait_run KSTUB_PODS_AFTER="1:$CASE/pods-none.json"
  check "exit 2" rc_is 2
  check "the selector's diagnostic" err_has 'check failed: no Ready pod in claude-telegram that is not being deleted'
  check "one probe" test "$(probe_count)" == 1
  check "no full check" no_full
}

c_wait_fetch_fails() {
  new_case remote
  git -C "$SRC" remote set-url origin "$CASE/missing.git"
  wait_run
  check "exit 2" rc_is 2
  check "check failed names the fetch" line_in_err 'check failed: ' fetch
  check "only the fetch" log_is $'fetch\n'
}

c_wait_match_then_cut() {
  new_case remote
  canned 'RESULT 0' '' 0
  wait_run "${CANNED[@]}"
  check "exit 2" rc_is 2
  check "the incomplete-response diagnostic" err_is 'check failed: incomplete response from the pod'
  check "empty stdout" out_empty
}

bad_var_case() { # bad_var_case <name>
  local v
  new_case remote
  for v in 1x 08 123456; do
    : >"$CASE/kubectl.log"
    wait_run "$1=$v"
    check "$1=$v: exit 2" rc_is 2
    check "$1=$v: the diagnostic" err_is "check failed: $1 must be a whole number of seconds from 0 to 99999"
    check "$1=$v: no fetch and no kubectl call" test ! -s "$CASE/kubectl.log"
  done
}
c_wait_bad_var_poll() { bad_var_case LEFTOVER_WAIT_POLL; }
c_wait_bad_var_limit() { bad_var_case LEFTOVER_WAIT_LIMIT; }

c_wait_vars_ignored() {
  new_case remote
  run_remote
  keep_run plain
  run_remote LEFTOVER_WAIT_POLL=1x LEFTOVER_WAIT_LIMIT=1x
  check "a plain run ignores the wait variables" same_run_as plain
  run_local
  keep_run local
  run_local LEFTOVER_WAIT_POLL=1x LEFTOVER_WAIT_LIMIT=1x
  check "a local run ignores the wait variables" same_run_as local
}

c_wait_defaults() {
  local want='' i
  new_case remote
  pod_behind
  for ((i = 0; i < 40; i++)); do want+='fetch probe sleep 60 '; done
  run_remote WAIT_STUBS=1 KSTUB_MAX_PROBES=50 -- --wait
  check "exit 2" rc_is 2
  check "40 polls, then the plain run" events_is "${want}fetch full"
}

c_wait_clock_wc_fails() { clock_case '' STUB_WC_FAIL_CALL=1; }
c_wait_probe_wc_size_fails() { probe_case_wc 2; }
c_wait_probe_wc_newline_fails() { probe_case_wc 3; }
probe_case_wc() { # probe_case_wc <n>: wc call n fails; call 1 is the clock's, 2 and 3 the probe's
  new_case remote
  wait_run STUB_WC_FAIL_CALL="$1"
  check "exit 2" rc_is 2
  check "the probe diagnostic" err_is "$PROBE_ERR"
  check "one poll, no full check" events_is 'fetch probe'
}

c_wait_cleanup_fails_match() {
  new_case remote
  wait_run MAC_RM_FAILS=1
  check "exit 2" rc_is 2
  check "the cleanup diagnostic" line_in_err 'check failed: cannot remove ' pod-skill-leftovers
  check "one poll, no full check" events_is 'fetch probe'
}

c_wait_probe_write_fails() {
  new_case remote
  wait_run KSTUB_MKTEMP_BLOCK=probe.sh
  check "exit 2" rc_is 2
  check "the probe diagnostic" err_is "$PROBE_ERR"
  check "only the fetch" events_is fetch
  check "no exec" no_exec_line
}

# The trap's failed rm must not turn the clock's exit 2 into exit 1.
c_wait_trap_rm_fails() {
  new_case remote
  wait_run MAC_RM_FAILS=1 KSTUB_CLOCK_FAIL_AT=1:rc
  check "exit 2" rc_is 2
  check "the clock diagnostic" err_is "$CLOCK_ERR"
}

c_wait_cleanup_fails_deadline() {
  new_case remote
  pod_behind
  wait_run MAC_RM_FAILS=1 LEFTOVER_WAIT_LIMIT=0
  check "exit 2" rc_is 2
  check "the cleanup diagnostic" line_in_err 'check failed: cannot remove ' pod-skill-leftovers
  check "one poll, no plain run" events_is 'fetch probe'
}

c_wait_usage() {
  local want
  want="usage: ${SUT##*/} $WAIT_USAGE"
  new_case remote
  run_remote WAIT_STUBS=1 KSTUB_CLOCK_FAIL_AT=1:rc -- --wait --wait
  check "--wait --wait: exit 2" rc_is 2
  check "--wait --wait: usage" err_is "$want"
  run_remote -- --wait --local a b
  check "--wait --local a b: exit 2" rc_is 2
  check "--wait --local a b: usage" err_is "$want"
  run_remote -- --local a b --wait
  check "--local a b --wait: exit 2" rc_is 2
  check "--local a b --wait: usage" err_is "$want"
  run_remote -- --local a
  check "--local a: exit 2" rc_is 2
  check "--local a: usage" err_is "$want"
}

# --- runner ------------------------------------------------------------------------------

CASES=(
  no_extra extra_each_root codex_system autofix_present home_changed find_skills_restored
  find_skills_link find_skills_and_extra not_a_directory_line s5_dangling tracked_name_ends_in_newline
  sentinel_failure find_skills_empty_folder k3s_link_to_empty_folder s9_two_runs s9_no_home_link
  s9_other_link k3s_link_real_scripts k3s_link_home_file k3s_link_home_dangling
  k3s_link_home_link_to_file k3s_link_home_real_folder k3s_link_deeper_line locked_drop_candidate
  locked_conflict_line export_ignore dot_component_line locked_link_target locked_obstructing_file
  worktree_deletion ignored_tracked_target pod_newline_interpreter tracked_newline_name
  k3s_file_obstruction k3s_file_drop_list k3s_file_ignored k3s_file_dangling tracked_file_at_line
  uncommitted_block_line block_no_end block_no_opener block_twice block_nested_if
  block_inside_darwin block_outer_mid_line block_nested_indented block_indented_else block_mid_line
  s9_tool_file s9_tool_other_folder empty_block uncommitted_ignore ignore_removed_in_worktree
  pod_get_fails pod_terminating_first pod_two_ready pod_not_ready_first pod_none_ready
  pod_canned_result_2 dangling_autofix k3s_scripts_restored batch_a_k3s pattern_line global_line
  unmanaged_fails managed_fails pod_exec_fails_silently pod_exec_fails_after_result
  partial_snapshot read_tree_fails pod_bad_result_lines pod_conflict unmanaged_newline
  unmanaged_fails_with_conflict pod_revision_mismatch pod_head_moves pod_fetch_fails
  pod_no_master_branch pod_checkout_behind pod_rev_parse_fails pod_dirty pod_untracked_only
  pod_status_fails pod_rm_fails pod_tmpdir_empty mac_rm_fails suite_missing_pods_fixture
  suite_not_found suite_log_unwritable
  k3s_file_home_file k3s_file_home_link k3s_file_home_nothing source_real_symlink marker_unreadable
  template_link_marker live_target_final_newline live_base_final_newline committed_folder_final_newline
  link_to_home link_to_home_absolute linked_root_ignored home_name_final_newline source_name_final_newline
  old_bash sources_unreadable targets_unreadable unmanaged_unreadable managed_unreadable entries_unreadable
  local_uses_checked_bash pod_read_prefix_fails mac_script_write_fails pod_print_fails pod_err_print_fails pod_containers_ready_only
  usage_stderr_closed sources_folder targets_folder unmanaged_folder managed_folder entries_folder
  sources_unfinished targets_unfinished old_bash_stderr_closed pod_reader_gone old_bash_stderr_broken
  usage_stderr_broken die_stderr_broken targets_stray_nul wc_count_then_fails wc_hex_count
  wait_current wait_catches_up wait_follows_origin wait_no_refetch wait_moves_after_match wait_limit
  wait_match_at_zero wait_limit_zero wait_sleep_capped wait_clock_reads_once wait_clock_fails_start
  wait_clock_fails_after_probe wait_clock_fails_after_sleep wait_clock_no_newline wait_clock_two_newlines
  wait_clock_before_vars wait_probe_fails wait_probe_junk_cr wait_probe_junk_short wait_probe_junk_two_lines
  wait_probe_junk_nonhex wait_probe_junk_newline_inside wait_probe_junk_newline_count wait_probe_junk_nul
  wait_pod_gone wait_fetch_fails wait_match_then_cut wait_bad_var_poll wait_bad_var_limit wait_vars_ignored
  wait_usage wait_defaults wait_clock_wc_fails wait_probe_wc_size_fails wait_probe_wc_newline_fails
  wait_cleanup_fails_match wait_cleanup_fails_deadline wait_trap_rm_fails wait_probe_write_fails
)

selected=("${CASES[@]}")
if (($# > 0)); then selected=("$@"); fi

passed=0 failed=0
for name in "${selected[@]}"; do
  if ! declare -F "c_$name" >/dev/null; then
    printf 'FAIL %s: no such case\n' "$name"
    failed=$((failed + 1))
    continue
  fi
  set +e
  (
    set -e
    CASE_NAME="$name"
    CASE_FAILED=0
    "c_$name"
    if ((CASE_FAILED)); then exit 10; fi
  )
  status=$?
  set -e
  if ((status == 0)); then
    printf 'ok   %s\n' "$name"
    passed=$((passed + 1))
  else
    if ((status != 10)); then printf 'FAIL %s: the case stopped with status %s\n' "$name" "$status"; fi
    failed=$((failed + 1))
  fi
  show=
  if [[ "${VERBOSE:-}" == all ]] || { [[ "${VERBOSE:-}" == 1 ]] && ((status != 0)); }; then show=1; fi
  if [[ -n "$show" && -f "$ROOT/cases/$name/out" ]]; then
    sed 's/^/    out| /' "$ROOT/cases/$name/out"
    sed 's/^/    err| /' "$ROOT/cases/$name/err"
  fi
done

printf '%s cases: %s passed, %s failed\n' "${#selected[@]}" "$passed" "$failed"
((failed == 0))
