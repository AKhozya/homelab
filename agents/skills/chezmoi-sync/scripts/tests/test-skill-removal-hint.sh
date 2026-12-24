#!/usr/bin/env bash
# Test for skill-removal-hint.sh. Each case clones dotfiles at the Batch A commit,
# commits its change, and runs the hint with a disposable HOME and TMPDIR.
#
# Usage: test-skill-removal-hint.sh [<case glob>...]
#   With globs, only the cases whose names match one of them run.
# Environment:
#   SKILL_REMOVAL_HINT_REPO  the dotfiles repository to clone. Default: the repository
#                            that holds this file, else ~/.local/share/chezmoi
#   KEEP_TEST_TMP=1          keep the temp folder and print its path
# Exit: 0 every selected case passed, 1 a case failed, 2 the test could not start.
set -euo pipefail

BATCH_A=4ad11a1a7d3082dd4839499271d9cba046160006

die() {
  printf 'test-skill-removal-hint: %s\n' "$*" >&2
  exit 2
}

self_dir=$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
if [[ -f $self_dir/../skill-removal-hint.sh ]]; then
  HINT=$self_dir/../skill-removal-hint.sh
else
  HINT=$self_dir/../executable_skill-removal-hint.sh
fi
printf 'testing %s\n' "$HINT"

# The test saves these paths before it changes PATH, so a stub can call the real
# executable without calling itself.
# An agent's shell puts its own git and rm first on PATH, from folders under ~/.claude. That git
# writes a cache in the case's home. That rm runs the next rm on PATH, which in a case is the
# wrapper below, so the two would call each other until rm gives up.
real() {
  local d path=''
  while IFS= read -r -d : d; do
    [[ $d == "$HOME/.claude/"* ]] || path+=$d:
  done <<<"$PATH:"
  PATH=${path%:} command -v "$1"
}
REAL_BASH=$BASH
REAL_GIT=$(real git) || die "git not found"
REAL_CHEZMOI=$(command -v chezmoi) || die "chezmoi not found"
REAL_MKTEMP=$(command -v mktemp) || die "mktemp not found"
REAL_RM=$(real rm) || die "rm not found"
REAL_CHMOD=$(command -v chmod) || die "chmod not found"
REAL_MKDIR=$(command -v mkdir) || die "mkdir not found"
REAL_CAT=$(command -v cat) || die "cat not found"
OLD_BASH=/bin/bash

repo=${SKILL_REMOVAL_HINT_REPO:-}
if [[ -z $repo ]]; then
  if top=$("$REAL_GIT" -C "$self_dir" rev-parse --show-toplevel 2>/dev/null) &&
    "$REAL_GIT" -C "$top" cat-file -e "$BATCH_A^{commit}" 2>/dev/null; then
    repo=$top
  else
    repo=$HOME/.local/share/chezmoi
  fi
fi
"$REAL_GIT" -C "$repo" cat-file -e "$BATCH_A^{commit}" 2>/dev/null ||
  die "$repo does not hold the Batch A commit $BATCH_A"

tmp_root=${TMPDIR:-/tmp}
T=$("$REAL_MKTEMP" -d "${tmp_root%/}/test-skill-removal-hint.XXXXXX")
cleanup() {
  if [[ ${KEEP_TEST_TMP:-} == 1 ]]; then
    printf 'kept %s\n' "$T"
    return
  fi
  chmod -R u+w "$T" 2>/dev/null || true
  "$REAL_RM" -rf "$T"
}
trap cleanup EXIT

# Git and chezmoi read these; the fixtures must not see the caller's config.
for v in $(compgen -e); do
  if [[ $v == GIT_* || $v == XDG_* ]]; then unset "$v"; fi
done
export HOME=$T/fixture-home
export GIT_CONFIG_NOSYSTEM=1
# `x[1].md` must stay a literal path in the fixtures' git add and git rm.
export GIT_LITERAL_PATHSPECS=1
mkdir -p "$HOME"

"$REAL_GIT" clone -q --local --no-checkout "$repo" "$T/template"
# One pack makes each case's `clone --local` take milliseconds instead of seconds.
"$REAL_GIT" -C "$T/template" repack -adq

mkdir -p "$T/bin-base" "$T/bin-chezmoi"
wrapper() {
  printf '#!%s\nexec %q "$@"\n' "$REAL_BASH" "$2" >"$1"
  chmod +x "$1"
}
wrapper "$T/bin-base/git" "$REAL_GIT"
wrapper "$T/bin-base/mktemp" "$REAL_MKTEMP"
wrapper "$T/bin-base/rm" "$REAL_RM"
wrapper "$T/bin-chezmoi/chezmoi" "$REAL_CHEZMOI"

NOTE=(
  'skill-removal hint: the compared commits delete skill files that Linux machines keep if no line in .chezmoiremove lists them.'
  'Show these lines to the operator.'
  'Add only the lines the operator selects, inside the Linux block.'
  'If a line starts with check by hand:, ask the operator for the exact pattern.'
  'If a line names a path that another tool installs (see .chezmoiignore), or a path below a link, leave it out.'
  'The monthly review lists the leftovers it can see.'
  'It misses an ignored file inside a managed skill.'
)
BEGIN_LINE='skill-removal hint report begins'
OPENER='{{ if eq .chezmoi.os "linux" }}'
CLOSER='{{ end }}'
RT=dot_agents/skills/bash-scripting/reference-tools.md

# ---------------------------------------------------------------- case state

FAILS=()
failc() { FAILS+=("$*"); }

new_case() {
  CASE=$T/cases/$CASE_NAME
  mkdir -p "$CASE/home" "$CASE/tmp" "$CASE/bin"
  HOME_CASE=$CASE/home
  CLONE=${1:-$CASE/clone}
  "$REAL_GIT" clone -q --local --no-checkout "$T/template" "$CLONE"
  g checkout -q -B work "$BATCH_A"
  g config user.name Test
  g config user.email test@example.invalid
  g config commit.gpgsign false
  g config tag.gpgsign false
  mkdir -p "$HOME_CASE/.config/chezmoi"
  printf '[data]\n  seeded = true\n' >"$HOME_CASE/.config/chezmoi/chezmoi.toml"
  printf 'seeded state\n' >"$HOME_CASE/.config/chezmoi/chezmoistate.boltdb"
  TMPD=$CASE/tmp
  USE_CHEZMOI=1
  DIRTY=1
  CHECK_TMP=1
  RUN_CWD=$CLONE
  SOURCE_ARGS=(--source "$CLONE")
  HINT_CMD=("$REAL_BASH" "$HINT")
  RUN_PATH=''
  STDOUT_MODE='file'
}

g() { "$REAL_GIT" -C "$CLONE" "$@"; }
head_id() { g rev-parse HEAD; }
commit() { g commit -q -m "$1"; }

put() {
  local p=$1
  if [[ $p == */* ]]; then mkdir -p "$CLONE/${p%/*}"; fi
  printf '%s\n' "${2-content of $p}" >"$CLONE/$p"
  g add -- "$p"
}
link() {
  local p=$1
  if [[ $p == */* ]]; then mkdir -p "$CLONE/${p%/*}"; fi
  printf '%s' "$2" >"$CLONE/$p"
  g add -- "$p"
}
append() {
  printf '%s\n' "$2" >>"$CLONE/$1"
  g add -- "$1"
}
del() { g rm -q -r -- "$@"; }

rl_read() { mapfile -t RL <"$CLONE/.chezmoiremove"; }
rl_write() {
  printf '%s\n' "${RL[@]}" >"$CLONE/.chezmoiremove"
  g add -- .chezmoiremove
}
rl_index() {
  local i
  for i in "${!RL[@]}"; do
    if [[ ${RL[i]} == "$1" ]]; then
      printf '%s' "$i"
      return 0
    fi
  done
  return 1
}
block_add() {
  local e
  rl_read
  e=$(rl_index "$CLOSER")
  RL=("${RL[@]:0:e}" "$@" "${RL[@]:e}")
  rl_write
}
# shellcheck disable=SC2120 # t_empty_block calls it with no line on purpose
block_set() {
  local o e
  rl_read
  o=$(rl_index "$OPENER")
  e=$(rl_index "$CLOSER")
  RL=("${RL[@]:0:o+1}" "$@" "${RL[@]:e}")
  rl_write
}
block_drop() {
  local i
  rl_read
  i=$(rl_index "$1")
  RL=("${RL[@]:0:i}" "${RL[@]:i+1}")
  rl_write
}
block_drop_end() { block_drop "$CLOSER"; }

whole_skill_delete() {
  del dot_agents/skills/bash-scripting dot_claude/skills/symlink_bash-scripting \
    dot_codex/skills/symlink_bash-scripting
}
covered_deletion() {
  block_add .agents/skills/bash-scripting/reference-tools.md
  commit "block names reference-tools.md"
  del "$RT"
  commit "delete reference-tools.md"
}
s9_link() { link dot_claude/skills/symlink_s9 "${1:-../../.agents/skills/s9}"; }

# The uncommitted state that the hint must leave alone: an edit to one tracked file,
# and one path whose contents differ in HEAD, in the index and in the working tree.
make_dirty() {
  printf 'uncommitted edit\n' >>"$CLONE/README.md"
  printf 'staged edit\n' >>"$CLONE/dot_Brewfile"
  g add -- dot_Brewfile
  printf 'working-tree edit\n' >>"$CLONE/dot_Brewfile"
}

# ---------------------------------------------------------------- stubs

STUB_LIB=$(
  cat <<'EOF'
record_call() {
  { printf '%d' "$#"; printf ' %q' "$@"; printf '\n'; } >>"$CASE/record"
}
tp_split() {
  TP_OPTS=()
  TP=()
  local seen=0 a
  for a in "$@"; do
    if ((seen)); then TP+=("$a"); elif [[ $a == target-path ]]; then seen=1; else TP_OPTS+=("$a"); fi
  done
  ((seen))
}
git_sub() {
  local -a a=("$@")
  local i=0
  SUB=''
  REST=()
  while ((i < ${#a[@]})); do
    case ${a[i]} in
      -C | -c) i=$((i + 2)) ;;
      *)
        SUB=${a[i]}
        REST=("${a[@]:i+1}")
        return 0
        ;;
    esac
  done
}
move_head() {
  "$REAL_GIT" -C "$CLONE" commit -q --allow-empty --only -m "move HEAD" >/dev/null 2>&1
}
EOF
)

# stub <name> [VAR=value...] <<'EOF' body EOF
stub() {
  local name=$1 kv
  shift
  {
    printf '#!%s\n' "$REAL_BASH"
    printf 'REAL_GIT=%q\nREAL_CHEZMOI=%q\nREAL_RM=%q\nREAL_MKTEMP=%q\nREAL_CHMOD=%q\nREAL_MKDIR=%q\n' \
      "$REAL_GIT" "$REAL_CHEZMOI" "$REAL_RM" "$REAL_MKTEMP" "$REAL_CHMOD" "$REAL_MKDIR"
    printf 'REAL_CAT=%q\n' "$REAL_CAT"
    printf 'CLONE=%q\nCASE=%q\n' "$CLONE" "$CASE"
    for kv in "$@"; do printf '%s=%q\n' "${kv%%=*}" "${kv#*=}"; done
    printf '%s\n' "$STUB_LIB"
    cat
  } >"$CASE/bin/$name"
  chmod +x "$CASE/bin/$name"
}

stub_rm_fails() {
  stub rm <<'EOF'
printf 'rmdiag\n' >&2
exit 1
EOF
  CHECK_TMP=0
}
stub_rm_size() {
  stub rm <<'EOF'
size=0
if IFS= read -r -d '' out <"$CASE/stdout"; then :; fi
size=${#out}
printf '%s\n' "$size" >>"$CASE/size"
exec "$REAL_RM" "$@"
EOF
}
expect_size_zero() {
  local s=''
  if [[ -f $CASE/size ]]; then s=$(<"$CASE/size"); fi
  [[ $s == 0 ]] || failc "stdout size when rm ran: $(printf %q "$s"), expected 0"
}
stub_chezmoi_rt_note() {
  stub chezmoi "NOTE_TEXT=$1" <<'EOF'
if tp_split "$@"; then
  hit=0
  for p in "${TP[@]}"; do [[ $p == */reference-tools.md ]] && hit=1; done
  "$REAL_CHEZMOI" "$@"
  rc=$?
  if ((hit)); then printf '%s' "$NOTE_TEXT" >&2; fi
  exit "$rc"
fi
exec "$REAL_CHEZMOI" "$@"
EOF
}
stub_chezmoi_bad_three() {
  stub chezmoi <<'EOF'
if tp_split "$@"; then
  record_call "${TP[@]}"
  for p in "${TP[@]}"; do
    if [[ $p == *BAD* ]]; then
      if ((${#TP[@]} == 1)) && [[ ${TP[0]##*/} == BAD3 ]]; then printf 'bad3diag\n' >&2; fi
      exit 1
    fi
  done
fi
exec "$REAL_CHEZMOI" "$@"
EOF
}
bad_three_commit() {
  put dot_agents/skills/bash-scripting/BAD1
  put dot_agents/skills/bash-scripting/BAD3
  put $'dot_agents/skills/bash-scripting/BAD\n2'
  commit "add three BAD files"
}
linebreak_delete_find_skills() {
  put $'dot_agents/skills/bash-scripting/a\nb'
  commit "add a line-break name"
  del $'dot_agents/skills/bash-scripting/a\nb'
  put dot_agents/skills/find-skills/SKILL.md
  commit "delete the line-break name, add find-skills"
}

# ---------------------------------------------------------------- run and check

snap_status() { g status --porcelain -z --untracked-files=all | tr '\0' '\n'; }
snap_stage() { g ls-files --stage -z | tr '\0' '\n'; }
listing() {
  local d=$1
  printf '== %s\n' "$d"
  (
    cd -- "$d"
    find . -name .git -prune -o -type d -print | LC_ALL=C sort
    find . -name .git -prune -o -type f -print0 | LC_ALL=C sort -z | xargs -0 shasum -a 256 --
    find . -name .git -prune -o -type l -print0 | LC_ALL=C sort -z |
      while IFS= read -r -d '' l; do printf '%s -> %s\n' "$l" "$(readlink "$l")"; done
  )
}
snap_list() {
  listing "$CLONE"
  listing "$HOME_CASE"
}

split_lines() {
  local text=$1
  SPLIT=()
  while [[ -n $text ]]; do
    if [[ $text == *$'\n'* ]]; then
      SPLIT+=("${text%%$'\n'*}")
      text=${text#*$'\n'}
    else
      SPLIT+=("$text")
      text=''
    fi
  done
}

hint_proc() {
  local path=$1
  shift
  (
    cd -- "$RUN_CWD" &&
      env -i HOME="$HOME_CASE" PATH="$path" TMPDIR="$TMPD" GIT_CONFIG_NOSYSTEM=1 \
        "${HINT_CMD[@]}" "${SOURCE_ARGS[@]}" "$@"
  )
}

run_hint() {
  if ((DIRTY)) && [[ ! -e $CASE/.dirty ]]; then
    make_dirty
    : >"$CASE/.dirty"
  fi
  local before_status before_stage before_list after
  before_status=$(snap_status)
  before_stage=$(snap_stage)
  before_list=$(snap_list)
  local path=$CASE/bin:$T/bin-base
  if ((USE_CHEZMOI)); then path+=:$T/bin-chezmoi; fi
  if [[ -n $RUN_PATH ]]; then path=$RUN_PATH; fi
  local start=$EPOCHREALTIME pfd
  : >"$CASE/stdout"
  set +e
  case $STDOUT_MODE in
  file) hint_proc "$path" "$@" >"$CASE/stdout" ;;
  closed) hint_proc "$path" "$@" >&- ;;
  readonly) hint_proc "$path" "$@" 1<"$CASE/stdout" ;;
  pipe)
    # The reader exits before the hint starts, so every write meets a closed pipe.
    exec {pfd}> >(exit 0)
    wait "$!"
    hint_proc "$path" "$@" >&"$pfd"
    ;;
  esac 2>"$CASE/stderr" </dev/null
  RC=$?
  if [[ $STDOUT_MODE == pipe ]]; then exec {pfd}>&-; fi
  set -e
  ELAPSED=$(awk -v a="$start" -v b="$EPOCHREALTIME" 'BEGIN { printf "%.2f", b - a }')

  after=$(snap_status)
  [[ $after == "$before_status" ]] || failc "assertion 2: git status changed"
  after=$(snap_stage)
  [[ $after == "$before_stage" ]] || failc "assertion 6: git ls-files --stage changed"
  after=$(snap_list)
  [[ $after == "$before_list" ]] || failc "assertion 3: the clone or the home changed"
  if ((CHECK_TMP)) && [[ -d $TMPD ]]; then
    local left
    left=$(find "$TMPD" -mindepth 1 -print)
    [[ -z $left ]] || failc "assertion 4: TMPDIR is not empty: $(printf %q "$left")"
  fi

  if [[ -s $CASE/stderr ]]; then
    failc "assertion 5: process stderr:"$'\n'"$(od -c "$CASE/stderr" | awk 'NR <= 20')"
  fi
  BODY=()
  DIAG=()
  if [[ $STDOUT_MODE != file ]]; then return 0; fi
  local out=''
  # read -d '' returns 0 only if it stops at a NUL; text after a NUL would go unchecked.
  if IFS= read -r -d '' out <"$CASE/stdout"; then
    failc "assertion 5: stdout holds a NUL:"$'\n'"$(od -c "$CASE/stdout" | awk 'NR <= 20')"
    return 0
  fi
  if [[ $out != *$'\n' ]]; then
    failc "assertion 5: stdout does not end with a line break: $(printf %q "$out")"
    return 0
  fi
  split_lines "$out"
  local n=${#SPLIT[@]}
  if ((n < 2)) || [[ ${SPLIT[0]} != "$BEGIN_LINE" ]] ||
    [[ ${SPLIT[n - 1]} != "skill-removal hint report ends; exit status $RC" ]]; then
    failc "assertion 5: the report frame is wrong: $(printf %q "$out")"
    return 0
  fi
  local l
  for l in "${SPLIT[@]:1:n-2}"; do
    if [[ $l == 'skill-removal hint report'* ]]; then
      failc "assertion 5: a body line looks like a frame line: $(printf %q "$l")"
    elif [[ $l == 'skill-removal hint failed'* || $l == 'skill-removal hint stderr: '* ]]; then
      DIAG+=("$l")
    else
      BODY+=("$l")
    fi
  done
}

show() {
  local l
  if (($# == 0)); then printf '    (none)\n'; fi
  for l in "$@"; do printf '    %q\n' "$l"; done
}
same_list() {
  local -n _a=$1
  shift
  ((${#_a[@]} == $#)) || return 1
  local i=0 l
  for l in "$@"; do
    [[ ${_a[i]} == "$l" ]] || return 1
    i=$((i + 1))
  done
}
expect_exit() { ((RC == $1)) || failc "exit $RC, expected $1"; }
expect_body() {
  same_list BODY "$@" || failc "report body:"$'\n'"$(show "${BODY[@]}")"$'\n'"  expected:"$'\n'"$(show "$@")"
}
expect_diag() {
  same_list DIAG "$@" || failc "report diagnostics:"$'\n'"$(show "${DIAG[@]}")"$'\n'"  expected:"$'\n'"$(show "$@")"
}
sorted() { printf '%s\0' "$@" | LC_ALL=C sort -z | tr '\0' '\n'; }
expect_set() {
  local what=$1
  local -n _s=$1
  shift
  local a b
  a=$(sorted "${_s[@]}")
  b=$(sorted "$@")
  if ((${#_s[@]} != $#)) || [[ $a != "$b" ]]; then
    failc "$what as a set:"$'\n'"$(show "${_s[@]}")"$'\n'"  expected:"$'\n'"$(show "$@")"
  fi
}
q() { printf '%q' "$1"; }
fail_line() { printf 'skill-removal hint failed for %s: %s' "$1" "$2"; }
no_block() { fail_line "$1" 'cannot find the Linux block'; }
tmp_folder() {
  local f
  f=$(find "$TMPD" -mindepth 1 -maxdepth 1 -print0 | tr '\0' '\n')
  printf '%s' "$f"
}
check_moved_head() {
  local id=$1 now
  now=$(head_id)
  [[ $now != "$id" ]] || failc "the stub did not move HEAD"
  [[ $(g rev-parse "HEAD^{tree}") == $(g rev-parse "HEAD^^{tree}") ]] ||
    failc "the moved HEAD's tree differs from its parent's"
}
record_lines() {
  RECORD=()
  if [[ -f $CASE/record ]]; then mapfile -t RECORD <"$CASE/record"; fi
}

# ---------------------------------------------------------------- cases

t_edit_no_chezmoi() {
  append dot_agents/skills/bash-scripting/SKILL.md 'an edit'
  commit "edit a skill file"
  USE_CHEZMOI=0
  run_hint "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag
}

t_whole_skill() {
  whole_skill_delete
  commit "delete bash-scripting"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "${NOTE[@]}" .agents/skills/bash-scripting .claude/skills/bash-scripting .codex/skills/bash-scripting
  expect_diag
}

t_one_file() {
  del "$RT"
  commit "delete reference-tools.md"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "${NOTE[@]}" .agents/skills/bash-scripting/reference-tools.md
  expect_diag
}

t_backup_scripts() {
  del dot_agents/skills/backup-nightly-verify/scripts/executable_verify-nightly.sh
  commit "delete verify-nightly.sh"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "${NOTE[@]}" .agents/skills/backup-nightly-verify/scripts
  expect_diag
}

t_nested_s6() {
  put dot_agents/skills/s6/SKILL.md
  put dot_agents/skills/s6/scripts/lib/old.sh
  commit "add s6"
  del dot_agents/skills/s6/scripts/lib/old.sh
  commit "delete old.sh"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "${NOTE[@]}" .agents/skills/s6/scripts
  expect_diag
}

t_tool_toolkit() {
  put dot_agents/skills/tool/SKILL.md
  put dot_agents/skills/toolkit/SKILL.md
  commit "add tool and toolkit"
  del dot_agents/skills/tool
  commit "delete tool"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "${NOTE[@]}" .agents/skills/tool
  expect_diag
}

t_agents_files_in_block() {
  whole_skill_delete
  block_add .agents/skills/bash-scripting/SKILL.md .agents/skills/bash-scripting/reference-bashtool-quirks.md \
    .agents/skills/bash-scripting/reference-tools.md
  commit "delete bash-scripting, block names its files"
  g show "HEAD^:.chezmoiremove" >"$CLONE/.chezmoiremove"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "${NOTE[@]}" .claude/skills/bash-scripting .codex/skills/bash-scripting
  expect_diag
}

t_covered_deletion() {
  covered_deletion
  run_hint "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag
}

t_whole_skill_agents_line() {
  whole_skill_delete
  block_add .agents/skills/bash-scripting
  commit "delete bash-scripting, block names the agents folder"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "${NOTE[@]}" .claude/skills/bash-scripting .codex/skills/bash-scripting
  expect_diag
}

t_git_mv_exec() {
  g mv "$RT" dot_agents/skills/bash-scripting/executable_reference-tools.md
  commit "make reference-tools.md executable"
  run_hint "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag
}

t_cross_skill_rename() {
  g config diff.renames true
  mkdir -p "$CLONE/dot_agents/skills/k3s-upgrade/scripts"
  g mv "$RT" dot_agents/skills/k3s-upgrade/scripts/new.sh
  commit "move reference-tools.md to k3s-upgrade/scripts/new.sh"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "${NOTE[@]}" .agents/skills/bash-scripting/reference-tools.md \
    'reuse: the remove line .agents/skills/k3s-upgrade/scripts covers .agents/skills/k3s-upgrade/scripts/new.sh'
  expect_diag
}

t_link_to_folder() {
  del dot_claude/skills/symlink_bash-scripting
  put dot_claude/skills/bash-scripting/SKILL.md
  commit "replace the claude link with a folder"
  run_hint "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag
}

t_k3s_to_link() {
  del dot_agents/skills/k3s-upgrade
  link dot_agents/skills/symlink_k3s-upgrade bash-scripting
  commit "replace k3s-upgrade with a link"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body 'reuse: the remove line .agents/skills/k3s-upgrade/scripts lies inside the tracked link .agents/skills/k3s-upgrade; if a Linux machine holds a link to a folder at .agents/skills/k3s-upgrade, an apply there can reach .agents/skills/k3s-upgrade/scripts through it'
  expect_diag
}

t_add_find_skills_file() {
  put dot_agents/skills/find-skills
  commit "add a file at find-skills"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body 'reuse: the remove line .agents/skills/find-skills names .agents/skills/find-skills'
  expect_diag
}

t_add_k3s_new() {
  put dot_agents/skills/k3s-upgrade/scripts/new.sh
  commit "add k3s-upgrade/scripts/new.sh"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body 'reuse: the remove line .agents/skills/k3s-upgrade/scripts covers .agents/skills/k3s-upgrade/scripts/new.sh'
  expect_diag
}

t_k3s_to_file() {
  del dot_agents/skills/k3s-upgrade
  put dot_agents/skills/k3s-upgrade
  commit "replace k3s-upgrade with a file"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body 'reuse: the tracked file .agents/skills/k3s-upgrade is an ancestor of the remove line .agents/skills/k3s-upgrade/scripts, which expects a folder there'
  expect_diag
}

t_add_find_skills_linebreak() {
  put $'dot_agents/skills/find-skills/a\nb'
  commit "add a line-break name under find-skills"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "reuse: the remove line .agents/skills/find-skills covers $(q $'.agents/skills/find-skills/a\nb')"
  expect_diag
}

ALIAS_EQUALS='reuse: in the final tree, the remove line .claude/skills/s9/SKILL.md resolves through the link .claude/skills/s9 to .agents/skills/s9/SKILL.md. If a Linux machine'"'"'s .claude/skills/s9 and the folders it names resolve as in the final tree, and that file exists there, a Linux apply there deletes it'
S9_LINK_LINE='reuse: the remove line .claude/skills/s9/SKILL.md lies inside the tracked link .claude/skills/s9; if a Linux machine holds a link to a folder at .claude/skills/s9, an apply there can reach .claude/skills/s9/SKILL.md through it'

t_alias_equals() {
  s9_link
  block_add .claude/skills/s9/SKILL.md
  commit "add the s9 link and its block line"
  put dot_agents/skills/s9/SKILL.md
  commit "add s9/SKILL.md"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "$ALIAS_EQUALS"
  expect_diag
}

t_alias_line_is_link() {
  s9_link
  block_add .claude/skills/s9
  commit "add the s9 link and a block line for it"
  put dot_agents/skills/s9/SKILL.md
  commit "add s9/SKILL.md"
  run_hint "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag
}

t_block_line_under_link() {
  s9_link
  put dot_agents/skills/s9/SKILL.md
  commit "add the s9 link and s9/SKILL.md"
  block_add .claude/skills/s9/SKILL.md
  commit "add a block line below the link"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "$S9_LINK_LINE" "$ALIAS_EQUALS"
  expect_diag
}

t_adds_link() {
  put dot_agents/skills/s9/SKILL.md
  block_add .claude/skills/s9/SKILL.md
  commit "add s9/SKILL.md and a block line"
  s9_link
  commit "add the s9 link"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "$S9_LINK_LINE" "$ALIAS_EQUALS"
  expect_diag
}

t_drop_end_then_delete() {
  block_drop_end
  commit "drop the end line"
  del "$RT"
  commit "delete reference-tools.md"
  local id
  id=$(head_id)
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(no_block "$id")"
}

t_stub_chezmoi_moves_head() {
  del "$RT"
  commit "delete reference-tools.md"
  local id parent
  id=$(head_id)
  parent=$(g rev-parse HEAD^)
  stub chezmoi <<'EOF'
if [[ ! -e $CASE/moved ]]; then
  move_head
  : >"$CASE/moved"
fi
exit 1
EOF
  run_hint
  check_moved_head "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" "cannot map $RT in $parent")"
}

t_git_wrapper_moves_head() {
  del "$RT"
  commit "delete reference-tools.md"
  local id
  id=$(head_id)
  stub git <<'EOF'
git_sub "$@"
if [[ $SUB == rev-parse && ! -e $CASE/moved ]]; then
  "$REAL_GIT" "$@"
  rc=$?
  move_head
  : >"$CASE/moved"
  exit "$rc"
fi
exec "$REAL_GIT" "$@"
EOF
  run_hint
  check_moved_head "$id"
  expect_exit 1
  expect_body "${NOTE[@]}" .agents/skills/bash-scripting/reference-tools.md
  expect_diag
}

t_base_no_such_ref() {
  del "$RT"
  commit "delete reference-tools.md"
  local id
  id=$(head_id)
  run_hint --base no-such-ref "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" 'cannot resolve the base no-such-ref')"
}

t_unborn() {
  g switch -q --orphan unborn
  DIRTY=0
  run_hint
  expect_exit 2
  expect_body
  expect_diag 'skill-removal hint failed: cannot resolve HEAD'
}

stub_chezmoi_bad_name() {
  stub chezmoi <<'EOF'
if tp_split "$@"; then
  for p in "${TP[@]}"; do [[ ${p##*/} == BAD ]] && exit 1; done
fi
exec "$REAL_CHEZMOI" "$@"
EOF
}

t_bad_added() {
  del "$RT"
  put dot_agents/skills/bash-scripting/BAD
  commit "delete reference-tools.md, add BAD"
  local id
  id=$(head_id)
  stub_chezmoi_bad_name
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" "cannot map dot_agents/skills/bash-scripting/BAD in $id")"
}

t_bad_parent_deleted() {
  put dot_agents/skills/bash-scripting/BAD
  commit "add BAD"
  del dot_agents/skills/bash-scripting/BAD "$RT"
  commit "delete BAD and reference-tools.md"
  local id parent
  id=$(head_id)
  parent=$(g rev-parse HEAD^)
  stub_chezmoi_bad_name
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" "cannot map dot_agents/skills/bash-scripting/BAD in $parent")"
}

t_bad_unchanged() {
  put dot_agents/skills/bash-scripting/BAD
  commit "add BAD"
  del "$RT"
  commit "delete reference-tools.md"
  local id
  id=$(head_id)
  stub_chezmoi_bad_name
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" "cannot map dot_agents/skills/bash-scripting/BAD in $id")"
}

t_partial_extract_s7() {
  put dot_agents/skills/s7/a.md
  put dot_agents/skills/s7/b.md
  commit "add s7"
  del dot_agents/skills/s7/a.md
  commit "delete s7/a.md"
  local id
  id=$(head_id)
  # The second checkout-index call is the commit's extract; the first is the parent's.
  stub git <<'EOF'
git_sub "$@"
if [[ $SUB == checkout-index ]]; then
  n=0
  [[ -f $CASE/checkout-count ]] && n=$(<"$CASE/checkout-count")
  n=$((n + 1))
  printf '%s' "$n" >"$CASE/checkout-count"
  if ((n == 2)); then
    prefix=''
    for a in "${REST[@]}"; do [[ $a == --prefix=* ]] && prefix=${a#--prefix=}; done
    "$REAL_GIT" -C "$CLONE" checkout-index "--prefix=$prefix" -- dot_agents/skills/k3s-upgrade/SKILL.md
    while IFS= read -r -d '' _; do :; done
    exit 1
  fi
fi
exec "$REAL_GIT" "$@"
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" "cannot extract $id")"
}

t_read_tree_fails() {
  del "$RT"
  commit "delete reference-tools.md"
  local id parent
  id=$(head_id)
  parent=$(g rev-parse HEAD^)
  stub git <<'EOF'
git_sub "$@"
if [[ $SUB == read-tree && -n ${GIT_INDEX_FILE:-} ]]; then
  printf 'read-tree %q\n' "$GIT_INDEX_FILE" >>"$CASE/record"
  "$REAL_GIT" "$@"
  exit 1
fi
if [[ $SUB == checkout-index ]]; then printf 'checkout-index %q\n' "${GIT_INDEX_FILE:-}" >>"$CASE/record"; fi
exec "$REAL_GIT" "$@"
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" "cannot extract $parent")"
  record_lines
  if ((${#RECORD[@]} != 1)) || [[ ${RECORD[0]} != read-tree* ]]; then
    failc "record: expected one read-tree and no checkout-index call:"$'\n'"$(show "${RECORD[@]}")"
  fi
}

t_batch_stub() {
  whole_skill_delete
  commit "delete bash-scripting"
  stub chezmoi <<'EOF'
if tp_split "$@"; then
  record_call "${TP[@]}"
  if ((${#TP[@]} > 1)); then
    "$REAL_CHEZMOI" "${TP_OPTS[@]}" target-path "${TP[0]}"
    false_line=$HOME/.agents/skills/bash-scripting/ghost
    for p in "${TP[@]}"; do
      [[ $p == */dot_agents/skills/bash-scripting/* ]] && false_line=$HOME/.agents/skills/unused-batch/SKILL.md
    done
    printf '%s\n' "$false_line"
    printf 'batchdiag\n' >&2
    exit 1
  fi
fi
exec "$REAL_CHEZMOI" "$@"
EOF
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "${NOTE[@]}" .agents/skills/bash-scripting .claude/skills/bash-scripting .codex/skills/bash-scripting
  expect_diag
  # Expected record: per tree, one failed call with several paths, then each path alone.
  record_lines
  local i=0 batches=0 words k
  while ((i < ${#RECORD[@]})); do
    read -ra words <<<"${RECORD[i]}"
    if ((words[0] < 2)); then
      failc "record line $((i + 1)) is not a batch: ${RECORD[i]}"
      return 0
    fi
    batches=$((batches + 1))
    for ((k = 1; k <= words[0]; k++)); do
      [[ ${RECORD[i + k]:-} == "1 ${words[k]}" ]] ||
        failc "record line $((i + k + 1)): ${RECORD[i + k]:-(none)}, expected 1 ${words[k]}"
    done
    i=$((i + words[0] + 1))
  done
  ((batches == 2)) || failc "record: $batches failed batches, expected 2 (one per tree)"
}

t_bad_three() {
  bad_three_commit
  local id
  id=$(head_id)
  stub_chezmoi_bad_three
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_set DIAG 'skill-removal hint stderr: bad3diag' \
    "$(fail_line "$id" "cannot map dot_agents/skills/bash-scripting/BAD1 in $id")" \
    "$(fail_line "$id" "cannot map dot_agents/skills/bash-scripting/BAD3 in $id")" \
    "$(fail_line "$id" "cannot map $(q $'dot_agents/skills/bash-scripting/BAD\n2') in $id")"
  record_lines
  # The extract folder is the hint's own, so compare each call's path suffixes.
  local -a got=() want words
  local line w s
  for line in "${RECORD[@]}"; do
    read -ra words <<<"$line"
    s=${words[0]}
    for w in "${words[@]:1}"; do
      w=$(printf '%s' "$w" | sed -E 's#^(\$'"'"')?.*/dot_agents/#\1X/dot_agents/#')
      s+=" $w"
    done
    got+=("$s")
  done
  want=(
    '2 X/dot_agents/skills/bash-scripting/BAD1 X/dot_agents/skills/bash-scripting/BAD3'
    '1 X/dot_agents/skills/bash-scripting/BAD1'
    '1 X/dot_agents/skills/bash-scripting/BAD3'
    "1 \$'X/dot_agents/skills/bash-scripting/BAD\\n2'"
  )
  same_list got "${want[@]}" || failc "record:"$'\n'"$(show "${got[@]}")"$'\n'"  expected:"$'\n'"$(show "${want[@]}")"
}

t_cat_file_commit_fails() {
  del "$RT"
  commit "delete reference-tools.md"
  local id
  id=$(head_id)
  stub git <<'EOF'
git_sub "$@"
if [[ $SUB == cat-file && ${REST[0]:-} == commit ]]; then exit 128; fi
exec "$REAL_GIT" "$@"
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" 'cannot read the commit object')"
}

t_drop_end_then_edit() {
  block_drop_end
  commit "drop the end line"
  append dot_agents/skills/bash-scripting/SKILL.md 'an edit'
  commit "edit SKILL.md"
  run_hint "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag
}

t_retarget() {
  s9_link ../../.agents/skills/s8
  block_add .claude/skills/s9/SKILL.md
  put dot_agents/skills/s9/SKILL.md
  commit "add the s9 link to s8, a block line and s9/SKILL.md"
  s9_link
  commit "point the s9 link at s9"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "$S9_LINK_LINE" "$ALIAS_EQUALS"
  expect_diag
}

t_alias_inside_line() {
  s9_link
  block_add .claude/skills/s9/scripts
  commit "add the s9 link and a block line"
  put dot_agents/skills/s9/scripts/new.sh
  commit "add s9/scripts/new.sh"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body 'reuse: in the final tree, the remove line .claude/skills/s9/scripts resolves through the link .claude/skills/s9 to .agents/skills/s9/scripts, which contains .agents/skills/s9/scripts/new.sh. If a Linux machine'"'"'s .claude/skills/s9 and the folders it names resolve as in the final tree, and that folder exists there, a Linux apply there removes it and its contents'
  expect_diag
}

t_alias_file_above() {
  s9_link
  block_add .claude/skills/s9/tool/old
  commit "add the s9 link and a block line"
  put dot_agents/skills/s9/tool
  commit "add the file s9/tool"
  run_hint "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag
}

t_alias_sibling() {
  s9_link
  block_add .claude/skills/s9/old
  commit "add the s9 link and a block line"
  put dot_agents/skills/s9/tool
  commit "add the file s9/tool"
  run_hint "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag
}

t_line_above_link() {
  link dot_claude/skills/s9/symlink_link ../../../.agents/skills/t9
  block_add .claude/skills/s9
  commit "add s9/link and a block line above it"
  put dot_agents/skills/t9/new.md
  commit "add t9/new.md"
  run_hint "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag
}

t_link_inside_line() {
  link dot_claude/skills/s9/symlink_link data
  put dot_claude/skills/s9/data/SKILL.md
  block_add .claude/skills/s9
  commit "add s9 with a link to data and a block line"
  put dot_claude/skills/s9/data/new.md
  commit "add s9/data/new.md"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body 'reuse: the remove line .claude/skills/s9 covers .claude/skills/s9/data/new.md'
  expect_diag
}

t_quiet_note() {
  rl_read
  RL[0]="${RL[0]} (edited)"
  rl_write
  commit "edit a comment line of .chezmoiremove"
  stub git <<'EOF'
git_sub "$@"
if [[ $SUB == diff && " ${REST[*]} " == *" --quiet "* && ${*: -1} == .chezmoiremove ]]; then
  "$REAL_GIT" "$@"
  rc=$?
  printf 'quiet note\n' >&2
  exit "$rc"
fi
exec "$REAL_GIT" "$@"
EOF
  run_hint "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag 'skill-removal hint stderr: quiet note'
}

t_export_ignore_deleted() {
  put .gitattributes "$RT export-ignore"
  commit "mark reference-tools.md export-ignore"
  del "$RT"
  commit "delete reference-tools.md"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "${NOTE[@]}" .agents/skills/bash-scripting/reference-tools.md
  expect_diag
}

t_export_ignore_s7() {
  put dot_agents/skills/s7/a.md
  put dot_agents/skills/s7/b.md
  put .gitattributes 'dot_agents/skills/s7/b.md export-ignore'
  commit "add s7, b.md export-ignore"
  del dot_agents/skills/s7/a.md
  commit "delete s7/a.md"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "${NOTE[@]}" .agents/skills/s7/a.md
  expect_diag
}

t_name_ends_linebreak() {
  put $'dot_agents/skills/find-skills\n'
  commit "add a name that ends in a line break"
  run_hint "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag
}

t_name_ends_linebreak_stub() {
  put $'dot_agents/skills/find-skills\n'
  commit "add a name that ends in a line break"
  local id
  id=$(head_id)
  stub chezmoi <<'EOF'
if tp_split "$@" && ((${#TP[@]} == 1)) && [[ ${TP[0]} == */dot_agents/skills/find-skills$'\n' ]]; then
  printf '%s\nx' "$HOME/.agents/skills/find-skills"
  exit 1
fi
exec "$REAL_CHEZMOI" "$@"
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" "cannot map $(q $'dot_agents/skills/find-skills\n') in $id")"
}

t_kept_linebreak() {
  put $'dot_agents/skills/s10/a\nb'
  put dot_agents/skills/s10/c.md
  commit "add s10"
  del dot_agents/skills/s10/c.md
  block_add .agents/skills/s10/a
  commit "delete s10/c.md, add the block line s10/a"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "${NOTE[@]}" .agents/skills/s10/c.md
  expect_diag
}

t_git_diff_128() {
  del "$RT"
  commit "delete reference-tools.md"
  local id
  id=$(head_id)
  stub git <<'EOF'
git_sub "$@"
[[ $SUB == diff && " $* " == *' --name-status '* ]] && exit 128
exec "$REAL_GIT" "$@"
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" 'git diff failed')"
}

block_only_add_skill_md() {
  block_add .agents/skills/bash-scripting/SKILL.md
  commit "block line for bash-scripting/SKILL.md"
}

t_quiet_diff_128() {
  block_only_add_skill_md
  local id
  id=$(head_id)
  stub git <<'EOF'
git_sub "$@"
if [[ $SUB == diff && ${*: -2:1} == -- && ${*: -1} == .chezmoiremove ]]; then exit 128; fi
exec "$REAL_GIT" "$@"
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" 'git diff failed')"
}

t_cat_blob_parent_fails() {
  block_only_add_skill_md
  local id parent
  id=$(head_id)
  parent=$(g rev-parse HEAD^)
  stub git "PARENT=$parent" <<'EOF'
git_sub "$@"
if [[ $SUB == cat-file && ${REST[0]:-} == blob && ${*: -1} == "$PARENT:.chezmoiremove" ]]; then
  printf 'catdiag\n' >&2
  exit 128
fi
exec "$REAL_GIT" "$@"
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" "cannot read .chezmoiremove in $parent")"
}

t_ls_tree_parent_fails() {
  block_only_add_skill_md
  local id parent
  id=$(head_id)
  parent=$(g rev-parse HEAD^)
  stub git "PARENT=$parent" <<'EOF'
git_sub "$@"
if [[ $SUB == ls-tree ]]; then
  for a in "${REST[@]}"; do
    if [[ $a == "$PARENT" ]]; then
      printf 'lsdiag\n' >&2
      exit 128
    fi
  done
fi
exec "$REAL_GIT" "$@"
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" "cannot read .chezmoiremove in $parent")"
}

t_parent_without_remove() {
  del .chezmoiremove
  commit "delete .chezmoiremove"
  put .chezmoiremove "$OPENER"$'\n'.agents/skills/bash-scripting/SKILL.md$'\n'"$CLOSER"
  commit "add .chezmoiremove with one block line"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body 'reuse: the remove line .agents/skills/bash-scripting/SKILL.md names .agents/skills/bash-scripting/SKILL.md'
  expect_diag
}

t_delete_remove() {
  del .chezmoiremove
  commit "delete .chezmoiremove"
  local id
  id=$(head_id)
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(no_block "$id")"
}

t_sp_ace() {
  block_add '.agents/skills/sp ace'
  commit "a block line with a space"
  put 'dot_agents/skills/sp ace/SKILL.md'
  commit "add sp ace/SKILL.md"
  run_hint "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag
}

t_bracket() {
  put 'dot_agents/skills/bash-scripting/x[1].md'
  put dot_agents/skills/bash-scripting/x1.md
  commit "add x[1].md and x1.md"
  del 'dot_agents/skills/bash-scripting/x[1].md'
  commit "delete x[1].md"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "${NOTE[@]}" 'check by hand: .agents/skills/bash-scripting/x\[1\].md'
  expect_diag
}

t_linebreak_delete_find_skills() {
  linebreak_delete_find_skills
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "${NOTE[@]}" "check by hand: $(q $'.agents/skills/bash-scripting/a\nb')" \
    'reuse: the remove line .agents/skills/find-skills covers .agents/skills/find-skills/SKILL.md'
  expect_diag
}

t_add_shared() {
  put dot_agents/skills/_shared/codex-review.sh
  commit "add _shared/codex-review.sh"
  run_hint "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag
}

t_add_brand_new() {
  put dot_agents/skills/brand-new/SKILL.md
  commit "add brand-new"
  run_hint "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag
}

t_whole_skill_chezmoi_fails() {
  whole_skill_delete
  commit "delete bash-scripting"
  local id parent p
  id=$(head_id)
  parent=$(g rev-parse HEAD^)
  stub chezmoi <<'EOF'
exit 1
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  local -a want=()
  for p in dot_agents/skills/bash-scripting/SKILL.md dot_agents/skills/bash-scripting/reference-bashtool-quirks.md \
    "$RT" dot_claude/skills/symlink_bash-scripting dot_codex/skills/symlink_bash-scripting; do
    want+=("$(fail_line "$id" "cannot map $p in $parent")")
  done
  expect_diag "${want[@]}"
}

t_whole_skill_no_chezmoi() {
  whole_skill_delete
  commit "delete bash-scripting"
  local id
  id=$(head_id)
  USE_CHEZMOI=0
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" 'chezmoi not found')"
}

t_whole_skill_timed() {
  whole_skill_delete
  commit "delete bash-scripting"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "${NOTE[@]}" .agents/skills/bash-scripting .claude/skills/bash-scripting .codex/skills/bash-scripting
  expect_diag
  awk -v e="$ELAPSED" 'BEGIN { exit !(e < 5) }' || failc "took $ELAPSED s, expected under 5 s"
}

t_root_commit() {
  local root
  root=$(g rev-list --max-parents=0 HEAD | awk 'NR == 1')
  run_hint "$root"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$root" 'no parent')"
}

t_shallow() {
  del "$RT"
  commit "delete reference-tools.md"
  local parent id
  parent=$(g rev-parse HEAD^)
  "$REAL_GIT" clone -q --depth 1 "file://$CLONE" "$CASE/shallow"
  CLONE=$CASE/shallow
  RUN_CWD=$CLONE
  SOURCE_ARGS=(--source "$CLONE")
  [[ $(g rev-parse --is-shallow-repository) == true ]] || failc "the clone is not shallow"
  id=$(head_id)
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" "cannot read the parent $parent")"
}

t_tmpdir_missing() {
  del "$RT"
  commit "delete reference-tools.md"
  local id
  id=$(head_id)
  TMPD=$CASE/missing
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" 'cannot make a temp folder')"
}

t_mktemp_note() {
  covered_deletion
  stub mktemp <<'EOF'
out=$("$REAL_MKTEMP" "$@") || exit
printf '%s\n' "$out"
printf 'mktemp note\n' >&2
exit 0
EOF
  run_hint "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag 'skill-removal hint stderr: mktemp note'
}

t_diag_no_newline() {
  del "$RT"
  commit "delete reference-tools.md"
  local id parent
  id=$(head_id)
  parent=$(g rev-parse HEAD^)
  stub chezmoi <<'EOF'
if tp_split "$@" && ((${#TP[@]} == 1)); then
  printf 'diag' >&2
  exit 1
fi
exec "$REAL_CHEZMOI" "$@"
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag 'skill-removal hint stderr: diag' "$(fail_line "$id" "cannot map $RT in $parent")"
}

t_warn_one() {
  del "$RT"
  commit "delete reference-tools.md"
  stub_chezmoi_rt_note $'warn one\n.agents/skills/fake'
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "${NOTE[@]}" .agents/skills/bash-scripting/reference-tools.md
  expect_diag 'skill-removal hint stderr: warn one' 'skill-removal hint stderr: .agents/skills/fake'
}

t_note_only() {
  covered_deletion
  stub_chezmoi_rt_note $'note only\n'
  run_hint "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag 'skill-removal hint stderr: note only'
}

FAKE_END=$'bad\nskill-removal hint report ends; exit status 1'

t_base_arg_multiline() {
  del "$RT"
  commit "delete reference-tools.md"
  local id
  id=$(head_id)
  run_hint --base "$FAKE_END" "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" "cannot resolve the base $(q "$FAKE_END")")"
}

t_commit_arg_multiline() {
  run_hint "$FAKE_END"
  expect_exit 2
  expect_body
  expect_diag "skill-removal hint failed: cannot resolve $(q "$FAKE_END")"
}

t_tmpdir_multiline_rm() {
  covered_deletion
  local id
  id=$(head_id)
  TMPD=$CASE/a$'\n''skill-removal hint report ends; exit status 0'
  mkdir -p "$TMPD"
  stub_rm_fails
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" "cannot remove $(q "$(tmp_folder)")")"
}

t_batch_two_note_only() {
  block_add .agents/skills/bash-scripting/reference-tools.md .agents/skills/bash-scripting/SKILL.md
  commit "block names reference-tools.md and SKILL.md"
  del "$RT" dot_agents/skills/bash-scripting/SKILL.md
  commit "delete both"
  stub chezmoi <<'EOF'
if tp_split "$@"; then
  record_call "${TP[@]}"
  if ((${#TP[@]} > 1)); then
    printf 'batchdiag\n' >&2
    exit 1
  fi
  if [[ ${TP[0]} == */reference-tools.md ]]; then
    "$REAL_CHEZMOI" "$@"
    rc=$?
    printf 'note only\n' >&2
    exit "$rc"
  fi
fi
exec "$REAL_CHEZMOI" "$@"
EOF
  run_hint "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag 'skill-removal hint stderr: note only'
  record_lines
  local -a w0
  read -ra w0 <<<"${RECORD[0]:-}"
  [[ ${w0[0]:-} == 2 && ${w0[1]:-} == */SKILL.md && ${w0[2]:-} == */reference-tools.md &&
    ${RECORD[1]:-} == "1 ${w0[1]}" && ${RECORD[2]:-} == "1 ${w0[2]}" ]] ||
    failc "record: expected the failed batch, then each path alone:"$'\n'"$(show "${RECORD[@]:0:3}")"
}

t_git_note() {
  append dot_agents/skills/bash-scripting/SKILL.md 'an edit'
  commit "edit SKILL.md"
  stub git <<'EOF'
git_sub "$@"
if [[ $SUB == diff && " ${REST[*]} " == *" --name-status "* ]]; then
  "$REAL_GIT" "$@"
  rc=$?
  printf 'git note\n' >&2
  exit "$rc"
fi
exec "$REAL_GIT" "$@"
EOF
  run_hint "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag 'skill-removal hint stderr: git note'
}

t_rmdiag() {
  covered_deletion
  local id
  id=$(head_id)
  stub_rm_fails
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" "cannot remove $(q "$(tmp_folder)")")"
}

t_edit_only_rm_fails() {
  append dot_agents/skills/bash-scripting/SKILL.md 'an edit'
  commit "edit SKILL.md"
  local id
  id=$(head_id)
  stub_rm_fails
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" "cannot remove $(q "$(tmp_folder)")")"
}

t_size_covered() {
  covered_deletion
  stub_rm_size
  run_hint "$(head_id)"
  expect_exit 0
  expect_size_zero
}

t_size_bad() {
  bad_three_commit
  stub_chezmoi_bad_three
  stub_rm_size
  run_hint "$(head_id)"
  expect_exit 2
  expect_size_zero
}

t_size_linebreak() {
  linebreak_delete_find_skills
  stub_rm_size
  run_hint "$(head_id)"
  expect_exit 1
  expect_size_zero
}

t_warn_empty_line() {
  covered_deletion
  stub_chezmoi_rt_note $'warn\n\n'
  run_hint "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag 'skill-removal hint stderr: warn' 'skill-removal hint stderr: '
}

t_rmnote() {
  covered_deletion
  stub rm <<'EOF'
printf 'rmnote\n' >&2
exec "$REAL_RM" "$@"
EOF
  run_hint "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag 'skill-removal hint stderr: rmnote'
}

t_uncovered_rm_fails() {
  del "$RT"
  commit "delete reference-tools.md"
  local id
  id=$(head_id)
  stub_rm_fails
  run_hint "$id"
  expect_exit 2
  expect_body "${NOTE[@]}" .agents/skills/bash-scripting/reference-tools.md
  expect_diag "$(fail_line "$id" "cannot remove $(q "$(tmp_folder)")")"
}

t_deletion_then_unrelated() {
  whole_skill_delete
  commit "delete bash-scripting"
  local id
  id=$(head_id)
  append .yamllint '# unrelated'
  commit "an unrelated commit"
  run_hint "$id"
  expect_exit 1
  expect_body "${NOTE[@]}" .agents/skills/bash-scripting .claude/skills/bash-scripting .codex/skills/bash-scripting
  expect_diag
}

t_merge() {
  g switch -q -c side
  del "$RT"
  commit "delete reference-tools.md on side"
  g switch -q work
  append .yamllint '# unrelated'
  commit "an unrelated commit on work"
  g merge -q --no-ff --no-edit side
  [[ -z $(g ls-tree HEAD -- "$RT") ]] || failc "the merge still holds reference-tools.md"
  [[ -n $(g ls-tree HEAD^1 -- "$RT") ]] || failc "the first parent lacks reference-tools.md"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "${NOTE[@]}" .agents/skills/bash-scripting/reference-tools.md
  expect_diag
}

block_error_case() {
  local id
  id=$(head_id)
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(no_block "$id")"
}

t_delete_and_drop_end() {
  del "$RT"
  block_drop_end
  commit "delete reference-tools.md, drop the end line"
  block_error_case
}

t_block_only_drop_end() {
  block_drop_end
  commit "drop the end line"
  block_error_case
}

t_nested_if() {
  block_add '{{ if true }}' "$CLOSER" .agents/skills/bash-scripting/SKILL.md
  commit "a nested condition in the block"
  block_error_case
}

t_darwin_wrap() {
  local o e
  rl_read
  o=$(rl_index "$OPENER")
  e=$(rl_index "$CLOSER")
  RL=("${RL[@]:0:o}" '{{ if eq .chezmoi.os "darwin" }}' "${RL[@]:o:e-o+1}" "$CLOSER" "${RL[@]:e+1}")
  rl_write
  del "$RT"
  commit "wrap the block in a darwin condition, delete reference-tools.md"
  block_error_case
}

t_outer_template_line() {
  local o
  rl_read
  o=$(rl_index "$OPENER")
  RL=("${RL[@]:0:o}" '.agents/skills/outer-{{ .chezmoi.os }}' "${RL[@]:o}")
  rl_write
  del "$RT"
  commit "a template line above the block, delete reference-tools.md"
  block_error_case
}

t_indented_nested_if() {
  block_add '  {{ if true }}' "  $CLOSER" .agents/skills/bash-scripting/SKILL.md
  commit "an indented nested condition in the block"
  block_error_case
}

t_indented_else() {
  block_add '  {{ else }}'
  del "$RT"
  commit "an indented else in the block, delete reference-tools.md"
  block_error_case
}

t_midline_template() {
  block_add '.agents/skills/example{{ if true }}-old{{ end }}'
  del "$RT"
  commit "a mid-line template action in the block, delete reference-tools.md"
  block_error_case
}

t_edit_and_drop_end() {
  append dot_agents/skills/bash-scripting/SKILL.md 'an edit'
  block_drop_end
  commit "edit SKILL.md, drop the end line"
  block_error_case
}

t_range_repair() {
  local saved
  saved=$(head_id)
  whole_skill_delete
  commit "delete bash-scripting"
  block_drop_end
  commit "drop the end line"
  g show "$saved:.chezmoiremove" >"$CLONE/.chezmoiremove"
  g add -- .chezmoiremove
  commit "restore the end line"
  run_hint --base "$saved" "$(head_id)"
  expect_exit 1
  expect_body "${NOTE[@]}" .agents/skills/bash-scripting .claude/skills/bash-scripting .codex/skills/bash-scripting
  expect_diag
}

t_add_gone_line() {
  block_add .agents/skills/gone-skill
  commit "block line for a gone skill"
  run_hint "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag
}

t_add_tracked_line() {
  block_only_add_skill_md
  run_hint "$(head_id)"
  expect_exit 1
  expect_body 'reuse: the remove line .agents/skills/bash-scripting/SKILL.md names .agents/skills/bash-scripting/SKILL.md'
  expect_diag
}

t_range_add_then_delete() {
  local saved
  saved=$(head_id)
  put dot_agents/skills/k3s-upgrade/scripts/new.sh
  commit "add k3s-upgrade/scripts/new.sh"
  del dot_agents/skills/k3s-upgrade/scripts/new.sh
  commit "delete it again"
  run_hint --base "$saved" "$(head_id)"
  expect_exit 0
  expect_body
  expect_diag
}

t_drop_opener() {
  del "$RT"
  block_drop "$OPENER"
  commit "delete reference-tools.md, drop the opener"
  block_error_case
}

t_two_blocks() {
  del "$RT"
  printf '%s\n' "$OPENER" .agents/skills/other "$CLOSER" >>"$CLONE/.chezmoiremove"
  g add -- .chezmoiremove
  commit "delete reference-tools.md, add a second Linux block"
  block_error_case
}

t_empty_block() {
  del "$RT"
  # shellcheck disable=SC2119
  block_set
  commit "delete reference-tools.md, empty the block"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "${NOTE[@]}" .agents/skills/bash-scripting/reference-tools.md
  expect_diag
}

t_range_base_readable() {
  block_only_add_skill_md
  local saved
  saved=$(head_id)
  del "$RT"
  block_drop_end
  commit "delete reference-tools.md, drop the end line"
  g show "$saved:.chezmoiremove" >"$CLONE/.chezmoiremove"
  g add -- .chezmoiremove
  block_add .agents/skills/k3s-upgrade/SKILL.md
  commit "restore the end line, add a k3s-upgrade line"
  run_hint --base "$saved" "$(head_id)"
  expect_exit 1
  expect_body "${NOTE[@]}" .agents/skills/bash-scripting/reference-tools.md \
    'reuse: the remove line .agents/skills/k3s-upgrade/SKILL.md names .agents/skills/k3s-upgrade/SKILL.md'
  expect_diag
}

t_single_commit_repair() {
  block_only_add_skill_md
  local saved
  saved=$(head_id)
  block_drop_end
  commit "drop the end line"
  g show "$saved:.chezmoiremove" >"$CLONE/.chezmoiremove"
  g add -- .chezmoiremove
  block_add .agents/skills/k3s-upgrade/SKILL.md
  commit "restore the end line, add a k3s-upgrade line"
  run_hint "$(head_id)"
  expect_exit 1
  expect_set BODY 'reuse: the remove line .agents/skills/bash-scripting/SKILL.md names .agents/skills/bash-scripting/SKILL.md' \
    'reuse: the remove line .agents/skills/k3s-upgrade/SKILL.md names .agents/skills/k3s-upgrade/SKILL.md'
  expect_diag
}

t_default_source() {
  whole_skill_delete
  commit "delete bash-scripting"
  mkdir -p "$CASE/other"
  "$REAL_GIT" -C "$CASE/other" init -q
  printf 'x\n' >"$CASE/other/file"
  "$REAL_GIT" -C "$CASE/other" add file
  "$REAL_GIT" -C "$CASE/other" -c user.name=Test -c user.email=test@example.invalid \
    -c commit.gpgsign=false commit -q -m "another checkout"
  RUN_CWD=$CASE/other
  SOURCE_ARGS=()
  run_hint
  expect_exit 1
  expect_body "${NOTE[@]}" .agents/skills/bash-scripting .claude/skills/bash-scripting .codex/skills/bash-scripting
  expect_diag
}

HOME_LINK=dot_claude/skills/symlink_home
HOME_EQUALS='reuse: in the final tree, the remove line .claude/skills/home/.agents/skills/demo/file resolves through the link .claude/skills/home to .agents/skills/demo/file. If a Linux machine'"'"'s .claude/skills/home and the folders it names resolve as in the final tree, and that file exists there, a Linux apply there deletes it'
HOME_LINK_LINE='reuse: the remove line .claude/skills/home/.agents/skills/demo/file lies inside the tracked link .claude/skills/home; if a Linux machine holds a link to a folder at .claude/skills/home, an apply there can reach .claude/skills/home/.agents/skills/demo/file through it'

t_home_link_equals() {
  link "$HOME_LINK" ../..
  block_add .claude/skills/home/.agents/skills/demo/file
  commit "add a link to the home and a block line through it"
  put dot_agents/skills/demo/file
  commit "add demo/file"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "$HOME_EQUALS"
  expect_diag
}

t_home_link_inside() {
  link "$HOME_LINK" ../..
  block_add .claude/skills/home/.agents/skills/demo
  commit "add a link to the home and a block line through it"
  put dot_agents/skills/demo/file
  commit "add demo/file"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body 'reuse: in the final tree, the remove line .claude/skills/home/.agents/skills/demo resolves through the link .claude/skills/home to .agents/skills/demo, which contains .agents/skills/demo/file. If a Linux machine'"'"'s .claude/skills/home and the folders it names resolve as in the final tree, and that folder exists there, a Linux apply there removes it and its contents'
  expect_diag
}

t_home_link_added() {
  put dot_agents/skills/demo/file
  block_add .claude/skills/home/.agents/skills/demo/file
  commit "add demo/file and a block line"
  link "$HOME_LINK" ../..
  commit "add a link to the home"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "$HOME_LINK_LINE" "$HOME_EQUALS"
  expect_diag
}

t_home_link_line_added() {
  link "$HOME_LINK" ../..
  put dot_agents/skills/demo/file
  commit "add a link to the home and demo/file"
  block_add .claude/skills/home/.agents/skills/demo/file
  commit "add a block line through the link"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "$HOME_LINK_LINE" "$HOME_EQUALS"
  expect_diag
}

stdout_case() {
  covered_deletion
  STDOUT_MODE=$1
  run_hint "$(head_id)"
  expect_exit 2
}
t_stdout_closed() { stdout_case closed; }
t_stdout_readonly() { stdout_case readonly; }
t_stdout_pipe() { stdout_case pipe; }

t_marker_unreadable() {
  del "$RT"
  commit "delete reference-tools.md"
  local id
  id=$(head_id)
  stub git <<'EOF'
git_sub "$@"
if [[ $SUB == checkout-index ]]; then
  "$REAL_GIT" "$@"
  rc=$?
  for a in "${REST[@]}"; do
    if [[ $a == --prefix=*/final/ ]]; then
      "$REAL_CHMOD" a-r "${a#--prefix=}dot_claude/skills/symlink_bash-scripting"
    fi
  done
  exit "$rc"
fi
exec "$REAL_GIT" "$@"
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" 'cannot read dot_claude/skills/symlink_bash-scripting in '"$id")"
}

# A directory opens but fails to read, so this reaches the read error, not the open.
t_marker_is_dir() {
  del "$RT"
  commit "delete reference-tools.md"
  local id
  id=$(head_id)
  stub git <<'EOF'
git_sub "$@"
if [[ $SUB == checkout-index ]]; then
  "$REAL_GIT" "$@"
  rc=$?
  for a in "${REST[@]}"; do
    if [[ $a == --prefix=*/final/ ]]; then
      m=${a#--prefix=}dot_claude/skills/symlink_bash-scripting
      "$REAL_RM" -f -- "$m"
      "$REAL_MKDIR" -- "$m"
    fi
  done
  exit "$rc"
fi
exec "$REAL_GIT" "$@"
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" 'cannot read dot_claude/skills/symlink_bash-scripting in '"$id")"
}

t_run_err_unreadable() {
  del "$RT"
  commit "delete reference-tools.md"
  local id
  id=$(head_id)
  stub git <<'EOF'
git_sub "$@"
if [[ $SUB == diff && " ${REST[*]} " == *" --name-status "* ]]; then
  "$REAL_GIT" "$@"
  rc=$?
  for d in "$TMPDIR"/skill-removal-hint.*; do
    "$REAL_CHMOD" a-r "$d/err"
    printf '%s' "$d" >"$CASE/tmppath"
  done
  exit "$rc"
fi
exec "$REAL_GIT" "$@"
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  local d=''
  if [[ -f $CASE/tmppath ]]; then d=$(<"$CASE/tmppath"); fi
  expect_diag "$(fail_line "$id" "cannot read $(q "$d/err")")"
}

t_final_nul() {
  printf '\0\n' >>"$CLONE/.chezmoiremove"
  g add -- .chezmoiremove
  commit "a NUL after the Linux block"
  block_error_case
}

t_base_nul() {
  block_add .agents/skills/bash-scripting/SKILL.md
  cp -- "$CLONE/.chezmoiremove" "$CASE/remove.clean"
  printf '\0\n' >>"$CLONE/.chezmoiremove"
  g add -- .chezmoiremove
  commit "block line for SKILL.md, a NUL after the block"
  cp -- "$CASE/remove.clean" "$CLONE/.chezmoiremove"
  g add -- .chezmoiremove
  commit "drop the NUL"
  run_hint "$(head_id)"
  expect_exit 1
  expect_body 'reuse: the remove line .agents/skills/bash-scripting/SKILL.md names .agents/skills/bash-scripting/SKILL.md'
  expect_diag
}

# old_bash_case <command that runs a bash script given with -c>: the bash that the
# case's HINT_CMD and RUN_PATH start must be older than 4.4.
old_bash_case() {
  local v
  if ! "$@" -c '((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4)))'; then
    failc "$* is not a bash older than 4.4"
    return 0
  fi
  # shellcheck disable=SC2016 # the old bash expands it, not this one
  v=$("$@" -c 'printf %s "$BASH_VERSION"')
  covered_deletion
  run_hint "$(head_id)"
  expect_exit 2
  expect_body
  expect_diag "skill-removal hint failed: bash 4.4 or later is required; this is bash $v"
}

t_old_bash() {
  HINT_CMD=("$OLD_BASH" "$HINT")
  old_bash_case "$OLD_BASH"
}

t_old_bash_entry() {
  cp -- "$HINT" "$CASE/skill-removal-hint.sh"
  chmod +x "$CASE/skill-removal-hint.sh"
  HINT_CMD=("$CASE/skill-removal-hint.sh")
  RUN_PATH=/usr/bin:/bin
  old_bash_case env -i PATH="$RUN_PATH" bash
}

t_ls_tree_final_fails() {
  block_only_add_skill_md
  local id
  id=$(head_id)
  stub git "ID=$id" <<'EOF'
git_sub "$@"
if [[ $SUB == ls-tree && ${*: -1} == .chezmoiremove ]]; then
  for a in "${REST[@]}"; do
    if [[ $a == "$ID" ]]; then
      printf 'lsdiag\n' >&2
      exit 128
    fi
  done
fi
exec "$REAL_GIT" "$@"
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" "cannot read .chezmoiremove in $id")"
}

t_cat_blob_final_fails() {
  del "$RT"
  commit "delete reference-tools.md"
  local id
  id=$(head_id)
  stub git "ID=$id" <<'EOF'
git_sub "$@"
if [[ $SUB == cat-file && ${REST[0]:-} == blob && ${*: -1} == "$ID:.chezmoiremove" ]]; then
  printf 'catdiag\n' >&2
  exit 128
fi
exec "$REAL_GIT" "$@"
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" "cannot read .chezmoiremove in $id")"
}

t_old_bash_pipe() {
  if ! "$OLD_BASH" -c '((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4)))'; then
    failc "$OLD_BASH is not a bash older than 4.4"
    return 0
  fi
  covered_deletion
  HINT_CMD=("$OLD_BASH" "$HINT")
  STDOUT_MODE=pipe
  run_hint "$(head_id)"
  expect_exit 2
}

diff_stub() {
  # shellcheck disable=SC2016 # the stub expands these, not the test
  {
    printf '%s\n' 'git_sub "$@"' 'if [[ $SUB == diff && " ${REST[*]} " == *" --name-status "* ]]; then'
    cat
    printf '%s\n' 'fi' 'exec "$REAL_GIT" "$@"'
  } | stub git
}

# Cut Git's own output, so the fixture keeps its field delimiters.
cut_diff() {
  del "$RT" dot_agents/skills/bash-scripting/SKILL.md
  commit "delete reference-tools.md and SKILL.md"
  CUT_ID=$(head_id)
  g diff -z --no-renames --name-status --diff-filter=DAM HEAD^ HEAD -- \
    dot_agents/skills dot_claude/skills dot_codex/skills >"$CASE/diff.real"
  local -a f
  local i n=0 LC_ALL=C
  mapfile -d '' -t f <"$CASE/diff.real"
  ((${#f[@]} == 4)) || failc "the real diff has ${#f[@]} fields, expected 4"
  for ((i = 0; i < $1; i++)); do n=$((n + ${#f[i]} + 1)); done
  n=$((n + $2))
  head -c "$n" "$CASE/diff.real" >"$CASE/diff.cut"
  diff_stub <<'EOF'
exec "$REAL_CAT" "$CASE/diff.cut"
EOF
}

t_diff_partial_record() {
  # Each change has two fields, a status and a path. The cut keeps one whole change and
  # the next status without its NUL, so the whole fields still come in pairs and only
  # the bytes after the last NUL show the cut.
  cut_diff 2 1
  run_hint "$CUT_ID"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$CUT_ID" 'git diff failed')"
}

t_diff_status_without_path() {
  cut_diff 3 0
  run_hint "$CUT_ID"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$CUT_ID" 'git diff failed')"
}

# The stub swaps the hint's output file for a folder: the open succeeds and the read fails.
t_diff_out_is_dir() {
  del "$RT"
  commit "delete reference-tools.md"
  local id
  id=$(head_id)
  diff_stub <<'EOF'
"$REAL_GIT" "$@"
rc=$?
for d in "$TMPDIR"/skill-removal-hint.*; do
  "$REAL_RM" -f -- "$d/out"
  "$REAL_MKDIR" -- "$d/out"
  printf '%s' "$d" >"$CASE/tmppath"
done
exit "$rc"
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  local d=''
  if [[ -f $CASE/tmppath ]]; then d=$(<"$CASE/tmppath"); fi
  expect_diag "$(fail_line "$id" "cannot read $(q "$d/out")")"
}

t_ls_tree_partial_record() {
  del "$RT"
  commit "delete reference-tools.md"
  local id
  id=$(head_id)
  stub git "ID=$id" <<'EOF'
git_sub "$@"
if [[ $SUB == ls-tree && ${REST[0]:-} == -r && ${REST[2]:-} == "$ID" ]]; then
  mapfile -d '' -t recs < <("$REAL_GIT" "$@")
  printf '%s' "${recs[0]}"
  printf '\0%s' "${recs[@]:1}"
  exit 0
fi
exec "$REAL_GIT" "$@"
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" "cannot extract $id")"
}

t_marker_nul() {
  del "$RT"
  printf '../..\0x' >"$CLONE/dot_claude/skills/symlink_nul"
  g add -- dot_claude/skills/symlink_nul
  commit "delete reference-tools.md, add a link whose target holds a NUL"
  local id
  id=$(head_id)
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" "the link dot_claude/skills/symlink_nul in $id holds a NUL")"
}

t_git_stderr_nul() {
  append dot_agents/skills/bash-scripting/SKILL.md 'an edit'
  commit "edit SKILL.md"
  local id
  id=$(head_id)
  diff_stub <<'EOF'
"$REAL_GIT" "$@"
rc=$?
printf '\0git note\n' >&2
exit "$rc"
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" 'the stderr of git diff holds a NUL')"
}

t_chezmoi_one_stderr_nul() {
  put $'dot_agents/skills/find-skills\n'
  commit "add a name that ends in a line break"
  local id
  id=$(head_id)
  stub chezmoi <<'EOF'
if tp_split "$@" && ((${#TP[@]} == 1)) && [[ ${TP[0]} == *$'\n' ]]; then
  "$REAL_CHEZMOI" "$@"
  rc=$?
  printf 'a\0b\n' >&2
  exit "$rc"
fi
exec "$REAL_CHEZMOI" "$@"
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" 'the stderr of chezmoi holds a NUL')"
}

t_rm_stderr_nul() {
  covered_deletion
  local id
  id=$(head_id)
  stub rm <<'EOF'
printf 'rmnote\0more\n' >&2
exec "$REAL_RM" "$@"
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" 'the stderr of rm holds a NUL')"
}

t_rev_parse_stderr_nul() {
  covered_deletion
  local id
  id=$(head_id)
  stub git <<'EOF'
git_sub "$@"
if [[ $SUB == rev-parse ]]; then
  "$REAL_GIT" "$@"
  rc=$?
  printf 'x\0y\n' >&2
  exit "$rc"
fi
exec "$REAL_GIT" "$@"
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" 'the stderr of git rev-parse holds a NUL')"
}

t_commit_object_stdout_nul() {
  del "$RT"
  commit "delete reference-tools.md"
  stub git <<'EOF'
git_sub "$@"
if [[ $SUB == cat-file && ${REST[0]:-} == commit ]]; then
  "$REAL_GIT" "$@"
  rc=$?
  printf '\0'
  exit "$rc"
fi
exec "$REAL_GIT" "$@"
EOF
  run_hint "$(head_id)"
  expect_exit 1
  expect_body "${NOTE[@]}" .agents/skills/bash-scripting/reference-tools.md
  expect_diag
}

t_map_one_nul_then_fail() {
  put dot_agents/skills/bash-scripting/BAD1
  put dot_agents/skills/bash-scripting/BAD3
  commit "add BAD1 and BAD3"
  local id
  id=$(head_id)
  stub chezmoi <<'EOF'
if tp_split "$@"; then
  for p in "${TP[@]}"; do
    if [[ $p == *BAD* ]]; then
      if ((${#TP[@]} == 1)) && [[ ${TP[0]##*/} == BAD1 ]]; then printf 'a\0b\n' >&2; fi
      exit 1
    fi
  done
fi
exec "$REAL_CHEZMOI" "$@"
EOF
  run_hint "$id"
  expect_exit 2
  expect_body
  expect_diag "$(fail_line "$id" 'the stderr of chezmoi holds a NUL')" \
    "$(fail_line "$id" "cannot map dot_agents/skills/bash-scripting/BAD1 in $id")" \
    "$(fail_line "$id" "cannot map dot_agents/skills/bash-scripting/BAD3 in $id")"
}

# ---------------------------------------------------------------- runner

t_real_skips_agent_tools() {
  HOME=$HOME_CASE
  mkdir -p "$HOME/.claude/bin"
  printf '#!/bin/sh\n' >"$HOME/.claude/bin/rm"
  chmod +x "$HOME/.claude/bin/rm"
  local got
  got=$(PATH=$HOME/.claude/bin:/usr/bin:/bin real rm)
  [[ $got == "$(PATH=/usr/bin:/bin command -v rm)" ]] || failc "real rm gave $got"
}

CASES=(
  real_skips_agent_tools
  edit_no_chezmoi whole_skill one_file backup_scripts nested_s6 tool_toolkit agents_files_in_block
  covered_deletion whole_skill_agents_line git_mv_exec cross_skill_rename link_to_folder k3s_to_link
  add_find_skills_file add_k3s_new k3s_to_file add_find_skills_linebreak alias_equals alias_line_is_link
  block_line_under_link adds_link drop_end_then_delete stub_chezmoi_moves_head git_wrapper_moves_head
  base_no_such_ref unborn bad_added bad_parent_deleted bad_unchanged partial_extract_s7 read_tree_fails
  batch_stub bad_three cat_file_commit_fails drop_end_then_edit retarget alias_inside_line
  alias_file_above alias_sibling line_above_link link_inside_line quiet_note export_ignore_deleted
  export_ignore_s7 name_ends_linebreak name_ends_linebreak_stub kept_linebreak git_diff_128
  quiet_diff_128 cat_blob_parent_fails ls_tree_parent_fails parent_without_remove delete_remove sp_ace
  bracket linebreak_delete_find_skills add_shared add_brand_new whole_skill_chezmoi_fails
  whole_skill_no_chezmoi whole_skill_timed root_commit shallow tmpdir_missing mktemp_note
  diag_no_newline warn_one note_only base_arg_multiline commit_arg_multiline tmpdir_multiline_rm
  batch_two_note_only git_note rmdiag edit_only_rm_fails size_covered size_bad size_linebreak
  warn_empty_line rmnote uncovered_rm_fails deletion_then_unrelated merge delete_and_drop_end
  block_only_drop_end nested_if darwin_wrap outer_template_line indented_nested_if indented_else
  midline_template edit_and_drop_end range_repair add_gone_line add_tracked_line range_add_then_delete
  drop_opener two_blocks empty_block range_base_readable single_commit_repair default_source
  home_link_equals home_link_inside home_link_added home_link_line_added stdout_closed
  stdout_readonly stdout_pipe marker_unreadable run_err_unreadable final_nul base_nul old_bash
  old_bash_entry ls_tree_final_fails cat_blob_final_fails marker_is_dir old_bash_pipe
  diff_partial_record diff_status_without_path diff_out_is_dir ls_tree_partial_record marker_nul
  git_stderr_nul chezmoi_one_stderr_nul rm_stderr_nul rev_parse_stderr_nul
  commit_object_stdout_nul map_one_nul_then_fail
)

selected() {
  local pat
  for pat in "${@:2}"; do
    # shellcheck disable=SC2053 # the argument is a glob on purpose
    [[ $1 == $pat ]] && return 0
  done
  return 1
}

for name in "${CASES[@]}"; do
  declare -F "t_$name" >/dev/null || die "no function for case $name"
done
if (($#)); then
  matched=0
  for name in "${CASES[@]}"; do
    if selected "$name" "$@"; then
      matched=1
      break
    fi
  done
  ((matched)) || die "usage: no case matches $(printf '%q ' "$@")"
fi

pass=0
failed=0
for name in "${CASES[@]}"; do
  if (($# > 0)) && ! selected "$name" "$@"; then continue; fi
  set +e
  (
    set -e
    CASE_NAME=$name
    if [[ $name == default_source ]]; then
      mkdir -p "$T/cases/$name/home/.local/share"
      new_case "$T/cases/$name/home/.local/share/chezmoi"
    else
      new_case
    fi
    "t_$name"
    if ((${#FAILS[@]})); then
      printf '%s\n' "${FAILS[@]}" >"$CASE/failures"
      exit 1
    fi
  ) >"$T/case-output" 2>&1
  rc=$?
  set -e
  if ((rc == 0)); then
    pass=$((pass + 1))
    printf 'ok    %s\n' "$name"
  else
    failed=$((failed + 1))
    printf 'FAIL  %s\n' "$name"
    if [[ -s $T/cases/$name/failures ]]; then sed 's/^/      /' "$T/cases/$name/failures"; fi
    if [[ -s $T/case-output ]]; then sed 's/^/      | /' "$T/case-output"; fi
  fi
done

printf '%d passed, %d failed\n' "$pass" "$failed"
((failed == 0))
