#!/usr/bin/env bash
# Suggest Linux-block lines for .chezmoiremove after a dotfiles commit deletes skill
# files, and warn if a commit adds a path that a block line removes.
#
# Usage: skill-removal-hint.sh [--source <dotfiles source>] [--base <commit>] [<commit>]
#   --source  default ~/.local/share/chezmoi, never the current folder
#   --base    default: the first parent that <commit>'s object records
#   <commit>  default: HEAD of the source
#
# Output: one report on stdout. The hint tries to remove its temp folder before it
# prints the report. Nothing goes to stderr: the report collects the stderr of the
# commands the hint runs.
# Exit: 0 no suggestion and no warning; 1 at least one; 2 the check could not finish,
# or the hint could not write the report.
# Spec: dotfiles docs/2026-11-29-reviewer-peer-roots-design.md, Part 2, "The hint".

# This check must stay in bash 3.2 syntax and come first: macOS /bin/bash is 3.2, and
# it fails on the first newer feature with a message on stderr. An empty "${a[@]}"
# under set -u needs 4.4.
if [ "${BASH_VERSINFO[0]:-0}" -lt 4 ] ||
  { [ "${BASH_VERSINFO[0]}" -eq 4 ] && [ "${BASH_VERSINFO[1]}" -lt 4 ]; }; then
  trap '' PIPE
  { printf '%s\n' 'skill-removal hint report begins' \
    "skill-removal hint failed: bash 4.4 or later is required; this is bash ${BASH_VERSION-unknown}" \
    'skill-removal hint report ends; exit status 2'; } 2>/dev/null
  exit 2
fi

set -euo pipefail
shopt -s globasciiranges

ROOTS=(dot_agents/skills dot_claude/skills dot_codex/skills)
OPENER='{{ if eq .chezmoi.os "linux" }}'
CLOSER='{{ end }}'
NOTE=(
  'skill-removal hint: the compared commits delete skill files that Linux machines keep if no line in .chezmoiremove lists them.'
  'Show these lines to the operator.'
  'Add only the lines the operator selects, inside the Linux block.'
  'If a line starts with check by hand:, ask the operator for the exact pattern.'
  'If a line names a path that another tool installs (see .chezmoiignore), or a path below a link, leave it out.'
  'The monthly review lists the leftovers it can see.'
  'It misses an ignored file inside a managed skill.'
)

report=()
id=''
tmp=''
finished=0

add() { report+=("$1"); }

# Each line of a command's stderr becomes a report line. A final line without a
# line break still counts; an empty line in the middle stays as the prefix alone.
add_stderr() {
  local text=$1
  while [[ -n $text ]]; do
    if [[ $text == *$'\n'* ]]; then
      add "skill-removal hint stderr: ${text%%$'\n'*}"
      text=${text#*$'\n'}
    else
      add "skill-removal hint stderr: $text"
      text=''
    fi
  done
}

finish() {
  finished=1
  exit "$1"
}

fail() {
  if [[ -n $id ]]; then
    add "skill-removal hint failed for $id: $1"
  else
    add "skill-removal hint failed: $1"
  fi
  finish 2
}

q() { printf '%q' "$1"; }

# Every git call here has the form `git -C <source> <subcommand> ...`.
cmd_label() { if [[ $1 == git ]]; then label="git ${4-}"; else label=$1; fi; }

# capture <command...>: for the calls made before the temp folder exists. Sets cap_out
# and cap_err with final line breaks kept, and returns the command's status. The pipe
# that the loop below reads carries NUL-terminated fields: stderr, stdout, status. The
# command's stderr reaches the pipe before the trailing printf runs, so the fields
# before the last two are all stderr: more than one of them means a NUL in stderr,
# which sets cap_nul. `$( )` drops a NUL in stdout; the 2>/dev/null keeps bash's
# warning about it off the hint's stderr.
capture() {
  local -a _f=()
  local _x
  cap_out=''
  cap_err=''
  cap_nul=0
  cmd_label "$@"
  cap_label=$label
  while IFS= read -r -d '' _x; do _f+=("$_x"); done < <(
    set +e
    {
      _o=$(
        "$@" 2>&4 </dev/null
        _r=$?
        printf x
        exit "$_r"
      )
      _r=$?
      printf '\0%s\0%s\0' "${_o%x}" "$_r"
    } 4>&1 2>/dev/null
  )
  ((${#_f[@]} >= 3)) || return 2
  cap_err=${_f[0]}
  cap_out=${_f[-2]}
  ((${#_f[@]} == 3)) || cap_nul=1
  return "${_f[-1]}"
}

add_cap_stderr() {
  if ((cap_nul)); then fail "the stderr of $cap_label holds a NUL"; fi
  add_stderr "$cap_err"
}

# read_file <file>: sets file_text to the text before the first NUL, and file_nul to 1
# if the file holds a NUL. Returns 1 if the file cannot be opened or read. `read`
# returns 1 both at the end of the file and on a read error, so only the error
# message it writes tells the two apart.
read_file() {
  local opened=0
  file_text=''
  file_nul=0
  {
    {
      {
        opened=1
        if IFS= read -r -d '' file_text; then file_nul=1; fi
      } <"$1" || true
    } 2>"$tmp/read-err" || true
  } 2>/dev/null
  ((opened)) && [[ ! -s $tmp/read-err ]]
}

# read_records <file>: sets recs to the file's NUL-terminated records. Returns 1 if the
# file cannot be opened or read, and 2 if bytes follow the last NUL. `read` returns 1
# at the end of the file, after an unfinished record and on a read error alike; the
# leftover text and the error message tell them apart.
read_records() {
  local opened=0 rec=''
  recs=()
  {
    {
      {
        opened=1
        while IFS= read -r -d '' rec; do recs+=("$rec"); done
      } <"$1" || true
    } 2>"$tmp/read-err" || true
  } 2>/dev/null
  if ((opened == 0)) || [[ -s $tmp/read-err ]]; then return 1; fi
  if [[ -n $rec ]]; then return 2; fi
}

fail_read() { fail "cannot read $(q "$1")"; }

# run <command...>: for the calls after the temp folder exists. Stdout goes to
# "$tmp/out", which may hold NULs; the stderr text goes to run_err.
run_in=/dev/null
run() {
  local rc=0
  cmd_label "$@"
  run_label=$label
  { "$@" >"$tmp/out" 2>"$tmp/err" <"$run_in"; } 2>/dev/null || rc=$?
  read_file "$tmp/err" || fail_read "$tmp/err"
  run_err=$file_text
  run_err_nul=$file_nul
  return "$rc"
}

add_run_stderr() {
  if ((run_err_nul)); then fail "the stderr of $run_label holds a NUL"; fi
  add_stderr "$run_err"
}

# shellcheck disable=SC2329 # the EXIT trap calls it
on_exit() {
  local status=$?
  set +e
  if ((! finished)); then
    add "skill-removal hint failed${id:+ for $id}: internal error (status $status)"
    status=2
  fi
  if [[ -n $tmp ]]; then
    if capture rm -rf -- "$tmp"; then
      if ((cap_nul)); then
        add "skill-removal hint failed for $id: the stderr of rm holds a NUL"
        status=2
      else
        add_stderr "$cap_err"
      fi
    else
      add "skill-removal hint failed for $id: cannot remove $(q "$tmp")"
      status=2
    fi
  fi
  # The hint ignores SIGPIPE only here, so no command inherits the setting. A write to a
  # pipe without a reader then fails like any other write, and the hint goes on to exit 2.
  trap '' PIPE
  if ! { printf '%s\n' 'skill-removal hint report begins' "${report[@]}" \
    "skill-removal hint report ends; exit status $status"; } 2>/dev/null; then
    status=2
  fi
  exit "$status"
}
trap on_exit EXIT

is_marker() { [[ ${1##*/} == symlink_* ]]; }

# A plain line names one path: chezmoi reads it as a pattern that matches only its text.
is_plain() {
  local p=$1
  [[ $p == .agents/skills/?* || $p == .claude/skills/?* || $p == .codex/skills/?* ]] || return 1
  [[ $p != *[!a-zA-Z0-9._/@+-]* ]] || return 1
  [[ /$p/ != *//* && /$p/ != */./* && /$p/ != */../* ]]
}

# parse_block <text>: sets blk to the plain lines of the Linux block. Returns 1 if the
# block is unreadable: a `{{` anywhere other than the opener and its end could make the
# block render differently on Linux than the lines read as text.
parse_block() {
  local text=$1 line state=0
  blk=()
  while [[ -n $text ]]; do
    if [[ $text == *$'\n'* ]]; then
      line=${text%%$'\n'*}
      text=${text#*$'\n'}
    else
      line=$text
      text=''
    fi
    if ((state == 1)); then
      if [[ $line == "$CLOSER" ]]; then
        state=2
        continue
      fi
      if [[ $line == *'{{'* ]]; then return 1; fi
      if [[ -z ${line//[[:space:]]/} || $line == '#'* ]]; then continue; fi
      if is_plain "$line"; then blk+=("$line"); fi
    else
      if [[ $line == "$OPENER" ]]; then
        ((state == 0)) || return 1
        state=1
        continue
      fi
      if [[ $line == *'{{'* ]]; then return 1; fi
    fi
  done
  ((state == 2))
}

# read_remove <commit>: sets rm_text, and rm_ok to 0 if the tree has no .chezmoiremove
# or the file holds a NUL. A bash variable cannot hold the text after a NUL, so that
# block is unreadable. Returns 1 if a read fails.
read_remove() {
  rm_ok=0
  rm_text=''
  run git -C "$src" ls-tree "$1" -- .chezmoiremove || return 1
  add_run_stderr
  read_file "$tmp/out" || return 1
  if [[ -z $file_text ]]; then return 0; fi
  run git -C "$src" cat-file blob "$1:.chezmoiremove" || return 1
  add_run_stderr
  read_file "$tmp/out" || return 1
  if ((file_nul)); then return 0; fi
  rm_text=$file_text
  rm_ok=1
}

read_final_block() {
  read_remove "$id" || fail "cannot read .chezmoiremove in $id"
  if ((rm_ok == 0)) || ! parse_block "$rm_text"; then fail 'cannot find the Linux block'; fi
  final_plain=("${blk[@]}")
}

# extract <commit> <folder> <index>: writes the commit's three skill folders below
# <folder> through a temp index, so the caller's index stays as it is and files that
# .gitattributes marks export-ignore are kept. Sets tree_files.
extract() {
  local tree=$1 dir=$2 index=$3 rec rr=0
  run git -C "$src" ls-tree -r -z "$tree" -- "${ROOTS[@]}" || fail "cannot extract $tree"
  add_run_stderr
  read_records "$tmp/out" || rr=$?
  case $rr in
  1) fail_read "$tmp/out" ;;
  2) fail "cannot extract $tree" ;;
  esac
  tree_files=()
  for rec in "${recs[@]}"; do
    if [[ ${rec%%$'\t'*} == *' blob '* ]]; then tree_files+=("${rec#*$'\t'}"); fi
  done
  if ((${#tree_files[@]})); then
    { printf '%s\0' "${tree_files[@]}" >"$index.list"; } 2>/dev/null || fail "cannot extract $tree"
  else
    { : >"$index.list"; } 2>/dev/null || fail "cannot extract $tree"
  fi
  GIT_INDEX_FILE=$index run git -C "$src" read-tree "$tree" || fail "cannot extract $tree"
  add_run_stderr
  run_in=$index.list
  GIT_INDEX_FILE=$index run git -C "$src" checkout-index -z --stdin "--prefix=$dir/" || fail "cannot extract $tree"
  run_in=/dev/null
  add_run_stderr
}

set_target() {
  local -n _map=map_$1
  local prefix=$home_prefix
  if [[ $3 == "$prefix"?* ]]; then
    _map[$2]=${3#"$prefix"}
  else
    add "skill-removal hint failed for $id: cannot map $(q "$2") in $4"
    map_failed=1
  fi
}

# map_one <group> <folder> <tree> <source path>. A target can end in a line break, so
# the output carries a sentinel and loses exactly one final line break.
map_one() {
  local out ok=1
  { out=$("${cz[@]}" --source "$2" target-path "$2/$4" 2>"$tmp/err" </dev/null && printf x) || ok=0; } 2>/dev/null
  read_file "$tmp/err" || fail_read "$tmp/err"
  # No exit here: the group still maps its other paths and collects every failure line.
  if ((file_nul)); then
    add "skill-removal hint failed for $id: the stderr of ${cz[0]} holds a NUL"
    map_failed=1
  else
    add_stderr "$file_text"
  fi
  if ((ok)); then
    out=${out%x}
    set_target "$1" "$4" "${out%$'\n'}" "$3"
  else
    add "skill-removal hint failed for $id: cannot map $(q "$4") in $3"
    map_failed=1
  fi
}

# map_group <group> <folder> <tree> <source paths...>: one batched target-path call,
# then each path alone if the batch fails, then each name with a line break alone,
# because target-path prints one path per line. Exits 2 after the group if any path
# failed alone.
map_group() {
  local group=$1 dir=$2 tree=$3 p out i
  shift 3
  local -a batch=() odd=() args=() outs=()
  map_failed=0
  for p in "$@"; do
    if [[ $p == *$'\n'* ]]; then odd+=("$p"); else batch+=("$p"); fi
  done
  if ((${#batch[@]})); then
    for p in "${batch[@]}"; do args+=("$dir/$p"); done
    if run "${cz[@]}" --source "$dir" target-path "${args[@]}"; then
      add_run_stderr
      read_file "$tmp/out" || fail_read "$tmp/out"
      out=$file_text
      while [[ -n $out ]]; do
        outs+=("${out%%$'\n'*}")
        if [[ $out == *$'\n'* ]]; then out=${out#*$'\n'}; else out=''; fi
      done
      if ((${#outs[@]} != ${#batch[@]})); then
        fail "chezmoi target-path printed ${#outs[@]} lines for ${#batch[@]} paths in $tree"
      fi
      for i in "${!batch[@]}"; do set_target "$group" "${batch[i]}" "${outs[i]}" "$tree"; done
      batch=()
    fi
  fi
  for p in "${batch[@]}" "${odd[@]}"; do map_one "$group" "$dir" "$tree" "$p"; done
  if ((map_failed)); then finish 2; fi
}

# The key for the home folder: an associative array rejects an empty key, and no
# resolved folder starts with a slash.
HOME_KEY=/

join_path() {
  if [[ $1 == "$HOME_KEY" ]]; then joined=$2; else joined=$1/$2; fi
}

# resolve_link <link target path> <stored target>: sets resolved to the folder the link
# names, relative to the home, or to HOME_KEY for the home itself, without following
# links. Returns 1 if the stored target is absolute, a template, empty, or climbs out
# of the home.
resolve_link() {
  local stored=$2 path part
  local -a parts=()
  stored=${stored#"${stored%%[![:space:]]*}"}
  stored=${stored%"${stored##*[![:space:]]}"}
  [[ -n $stored && $stored != /* && $stored != *'{{'* ]] || return 1
  path=${1%/*}/$stored
  while [[ -n $path ]]; do
    part=${path%%/*}
    if [[ $path == */* ]]; then path=${path#*/}; else path=''; fi
    case $part in
    '' | .) ;;
    ..)
      ((${#parts[@]})) || return 1
      unset 'parts[-1]'
      ;;
    *) parts+=("$part") ;;
    esac
  done
  if ((${#parts[@]} == 0)); then
    resolved=$HOME_KEY
    return 0
  fi
  local IFS=/
  resolved="${parts[*]}"
}

holds_tracked() { [[ -n ${tracked[$1]+x} || -n ${tracked_dirs[$1]+x} ]]; }

kept_by_commit() {
  local d=$1
  if holds_tracked "$d"; then return 0; fi
  while [[ $d == */* ]]; do
    d=${d%/*}
    if [[ -n ${tracked[$d]+x} ]]; then return 0; fi
  done
  return 1
}

covered_by_block() {
  local p=$1
  while :; do
    if [[ -n ${final_set[$p]+x} ]]; then return 0; fi
    if [[ $p != */* ]]; then return 1; fi
    p=${p%/*}
  done
}

# choose_line <deleted target>: step 5, the shortest prefix of three components or
# more that holds no tracked target.
choose_line() {
  local t=$1 p rest
  p=${t%%/*}
  rest=${t#*/}
  p+=/${rest%%/*}
  rest=${rest#*/}
  while [[ $rest == */* ]]; do
    p+=/${rest%%/*}
    rest=${rest#*/}
    if ! holds_tracked "$p"; then
      line=$p
      return 0
    fi
  done
  line=$t
}

warn() {
  if [[ -n ${warn_seen[$1]+x} ]]; then return 0; fi
  warn_seen[$1]=1
  warnings+=("$1")
}

ordinary() {
  local a=$1 kind=$2 l=$3
  if [[ $a == "$l" ]]; then
    warn "reuse: the remove line $(q "$l") names $(q "$a")"
  elif [[ $a == "$l"/* ]]; then
    warn "reuse: the remove line $(q "$l") covers $(q "$a")"
  elif [[ $l == "$a"/* ]]; then
    if [[ $kind == link ]]; then
      warn "reuse: the remove line $(q "$l") lies inside the tracked link $(q "$a"); if a Linux machine holds a link to a folder at $(q "$a"), an apply there can reach $(q "$l") through it"
    else
      warn "reuse: the tracked file $(q "$a") is an ancestor of the remove line $(q "$l"), which expects a folder there"
    fi
  fi
}

# alias_message <alias> <link S> <folder F> <line> <target>: an apply that removes the
# line follows S only if the line lies strictly below S.
alias_message() {
  local x=$1 s=$2 f=$3 l=$4 a=$5
  [[ $l == "$s"/* ]] || return 0
  if [[ $x == "$l" ]]; then
    warn "reuse: in the final tree, the remove line $(q "$l") resolves through the link $(q "$s") to $(q "$a"). If a Linux machine's $(q "$s") and the folders it names resolve as in the final tree, and that file exists there, a Linux apply there deletes it"
  elif [[ $x == "$l"/* ]]; then
    join_path "$f" "${l#"$s"/}"
    warn "reuse: in the final tree, the remove line $(q "$l") resolves through the link $(q "$s") to $(q "$joined"), which contains $(q "$a"). If a Linux machine's $(q "$s") and the folders it names resolve as in the final tree, and that folder exists there, a Linux apply there removes it and its contents"
  fi
}

add_aliases() {
  local i
  [[ -n ${folder_links[$1]+x} ]] || return 0
  for i in ${folder_links[$1]}; do
    al_x+=("${link_s[i]}/$2")
    al_s+=("${link_s[i]}")
    al_f+=("$1")
  done
}

# aliases_of <target>: sets al_x, al_s, al_f to the target's aliases, one link level.
# Every target lies inside the home, so a link that names the home gives an alias too.
aliases_of() {
  local a=$1 d
  al_x=()
  al_s=()
  al_f=()
  d=$a
  while [[ $d == */* ]]; do
    d=${d%/*}
    add_aliases "$d" "${a#"$d"/}"
  done
  add_aliases "$HOME_KEY" "$a"
}

# ---------------------------------------------------------------- arguments

src=${HOME-}/.local/share/chezmoi
commit_arg=HEAD
base_arg=''
have_base=0
have_commit=0
usage='usage: skill-removal-hint.sh [--source <dotfiles source>] [--base <commit>] [<commit>]'
while (($#)); do
  case $1 in
  --source | --base)
    (($# >= 2)) || fail "$usage"
    if [[ $1 == --source ]]; then
      src=$2
    else
      base_arg=$2
      have_base=1
    fi
    shift 2
    ;;
  -*) fail "$usage" ;;
  *)
    ((! have_commit)) || fail "$usage"
    commit_arg=$1
    have_commit=1
    shift
    ;;
  esac
done
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

# ---------------------------------------------------------------- the two commits

capture git -C "$src" rev-parse --verify --end-of-options "$commit_arg^{commit}" ||
  fail "cannot resolve $(q "$commit_arg")"
id=${cap_out%$'\n'}
add_cap_stderr

if ((have_base)); then
  capture git -C "$src" rev-parse --verify --end-of-options "$base_arg^{commit}" ||
    fail "cannot resolve the base $(q "$base_arg")"
  base=${cap_out%$'\n'}
  add_cap_stderr
else
  # The parent comes from the saved commit object, never from HEAD^: another process
  # can move HEAD between the two lookups.
  capture git -C "$src" cat-file commit "$id" || fail 'cannot read the commit object'
  add_cap_stderr
  parent=''
  text=$cap_out
  while [[ $text == *$'\n'* ]]; do
    header=${text%%$'\n'*}
    text=${text#*$'\n'}
    if [[ -z $header ]]; then break; fi
    if [[ $header == 'parent '* ]]; then
      parent=${header#parent }
      break
    fi
  done
  [[ -n $parent ]] || fail 'no parent'
  capture git -C "$src" rev-parse --verify --end-of-options "$parent^{commit}" ||
    fail "cannot read the parent $parent"
  base=${cap_out%$'\n'}
  add_cap_stderr
fi

tmp_root=${TMPDIR:-/tmp}
capture mktemp -d "${tmp_root%/}/skill-removal-hint.XXXXXX" || fail 'cannot make a temp folder'
tmp=${cap_out%$'\n'}
add_cap_stderr
[[ -n $tmp ]] || fail 'cannot make a temp folder'

# ---------------------------------------------------------------- step 1

run git -C "$src" diff -z --no-renames --name-status --diff-filter=DAM "$base" "$id" -- "${ROOTS[@]}" ||
  fail 'git diff failed'
add_run_stderr
deleted=()
new_paths=()
markers=()
rr=0
read_records "$tmp/out" || rr=$?
case $rr in
1) fail_read "$tmp/out" ;;
2) fail 'git diff failed' ;;
esac
# A status without its path means the output stops early, like bytes after the last NUL.
((${#recs[@]} % 2 == 0)) || fail 'git diff failed'
for ((i = 0; i < ${#recs[@]}; i += 2)); do
  st=${recs[i]}
  p=${recs[i + 1]}
  case $st in
  D) deleted+=("$p") ;;
  A)
    new_paths+=("$p")
    if is_marker "$p"; then markers+=("$p"); fi
    ;;
  M)
    # An ordinary edit keeps every target; only a link's stored target can move.
    if is_marker "$p"; then
      new_paths+=("$p")
      markers+=("$p")
    fi
    ;;
  esac
done

remove_rc=0
run git -C "$src" diff --quiet --no-ext-diff "$base" "$id" -- .chezmoiremove || remove_rc=$?
case $remove_rc in
0 | 1) ;;
*) fail 'git diff failed' ;;
esac
add_run_stderr

if ((${#deleted[@]} == 0 && ${#new_paths[@]} == 0 && remove_rc == 0)); then finish 0; fi

final_plain=()
added_lines=()
if ((remove_rc == 1)); then
  read_final_block
  read_remove "$base" || fail "cannot read .chezmoiremove in $base"
  declare -A base_set=()
  base_ok=0
  if ((rm_ok)) && parse_block "$rm_text"; then
    base_ok=1
    for l in "${blk[@]}"; do base_set[$l]=1; done
  fi
  declare -A seen_added=()
  for l in "${final_plain[@]}"; do
    if ((base_ok)) && [[ -n ${base_set[$l]+x} ]]; then continue; fi
    if [[ -n ${seen_added[$l]+x} ]]; then continue; fi
    seen_added[$l]=1
    added_lines+=("$l")
  done
else
  read_final_block
fi
if ((${#deleted[@]} == 0 && ${#new_paths[@]} == 0 && ${#added_lines[@]} == 0)); then finish 0; fi

# ---------------------------------------------------------------- step 2

command -v chezmoi >/dev/null || fail 'chezmoi not found'
{ : >"$tmp/chezmoi.toml"; } 2>/dev/null || fail 'cannot write the chezmoi config'
cz=(chezmoi --config "$tmp/chezmoi.toml" --persistent-state "$tmp/chezmoistate.boltdb")
# target-path prints the home cleaned: no doubled slash and no final slash.
home_prefix=${HOME-}
while [[ $home_prefix == *//* ]]; do home_prefix=${home_prefix//\/\//\/}; done
home_prefix=${home_prefix%/}/

declare -A map_deleted=() map_new=() map_tree=()
if ((${#deleted[@]})); then
  extract "$base" "$tmp/base" "$tmp/base.index"
  map_group deleted "$tmp/base" "$base" "${deleted[@]}"
fi
extract "$id" "$tmp/final" "$tmp/final.index"
final_files=("${tree_files[@]}")
if ((${#new_paths[@]})); then map_group new "$tmp/final" "$id" "${new_paths[@]}"; fi
if ((${#final_files[@]})); then map_group tree "$tmp/final" "$id" "${final_files[@]}"; fi

# ---------------------------------------------------------------- the final tree

declare -A tracked=() tracked_dirs=() folder_links=() link_folder=()
tracked_order=()
link_s=()
for p in "${final_files[@]}"; do
  t=${map_tree[$p]}
  kind='file'
  if is_marker "$p"; then kind='link'; fi
  tracked[$t]=$kind
  tracked_order+=("$t")
  d=$t
  while [[ $d == */* ]]; do
    d=${d%/*}
    tracked_dirs[$d]=1
  done
  if [[ $kind == link ]]; then
    read_file "$tmp/final/$p" || fail "cannot read $(q "$p") in $id"
    if ((file_nul)); then fail "the link $(q "$p") in $id holds a NUL"; fi
    stored=$file_text
    if resolve_link "$t" "$stored"; then
      link_folder[$t]=$resolved
      folder_links[$resolved]+="${#link_s[@]} "
      link_s+=("$t")
    fi
  fi
done
declare -A final_set=()
for l in "${final_plain[@]}"; do final_set[$l]=1; done

# ---------------------------------------------------------------- steps 3 to 5

chosen=()
declare -A chosen_seen=()
for p in "${deleted[@]}"; do
  t=${map_deleted[$p]}
  if kept_by_commit "$t"; then continue; fi
  if covered_by_block "$t"; then continue; fi
  choose_line "$t"
  if covered_by_block "$line"; then continue; fi
  if [[ -n ${chosen_seen[$line]+x} ]]; then continue; fi
  chosen_seen[$line]=1
  chosen+=("$line")
done

# ---------------------------------------------------------------- step 6

warnings=()
declare -A warn_seen=()
added=()
added_kind=()
for p in "${new_paths[@]}"; do
  added+=("${map_new[$p]}")
  if is_marker "$p"; then added_kind+=(link); else added_kind+=(file); fi
done

for i in "${!added[@]}"; do
  for l in "${final_plain[@]}"; do ordinary "${added[i]}" "${added_kind[i]}" "$l"; done
done
for l in "${added_lines[@]}"; do
  for t in "${tracked_order[@]}"; do ordinary "$t" "${tracked[$t]}" "$l"; done
done

for a in "${added[@]}"; do
  aliases_of "$a"
  for j in "${!al_x[@]}"; do
    for l in "${final_plain[@]}"; do alias_message "${al_x[j]}" "${al_s[j]}" "${al_f[j]}" "$l" "$a"; done
  done
done
for p in "${markers[@]}"; do
  s=${map_new[$p]}
  [[ -n ${link_folder[$s]+x} ]] || continue
  f=${link_folder[$s]}
  for t in "${tracked_order[@]}"; do
    if [[ $f == "$HOME_KEY" ]]; then
      rest=$t
    elif [[ $t == "$f"/* ]]; then
      rest=${t#"$f"/}
    else
      continue
    fi
    for l in "${final_plain[@]}"; do alias_message "$s/$rest" "$s" "$f" "$l" "$t"; done
  done
done
if ((${#added_lines[@]})); then
  for t in "${tracked_order[@]}"; do
    aliases_of "$t"
    for j in "${!al_x[@]}"; do
      for l in "${added_lines[@]}"; do alias_message "${al_x[j]}" "${al_s[j]}" "${al_f[j]}" "$l" "$t"; done
    done
  done
fi

# ---------------------------------------------------------------- step 7

if ((${#chosen[@]})); then
  for n in "${NOTE[@]}"; do add "$n"; done
  for line in "${chosen[@]}"; do
    if is_plain "$line"; then add "$line"; else add "check by hand: $(q "$line")"; fi
  done
fi
for w in "${warnings[@]}"; do add "$w"; done
if ((${#chosen[@]} || ${#warnings[@]})); then finish 1; fi
finish 0
