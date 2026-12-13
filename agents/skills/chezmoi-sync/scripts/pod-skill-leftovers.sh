#!/usr/bin/env bash
# Reports skill files that stay on the claude-telegram pod after dotfiles deleted them, and
# audits the Linux block of .chezmoiremove against the tracked targets and the pod's home.
# Usage: pod-skill-leftovers.sh                           check the pod, from the Mac
#        pod-skill-leftovers.sh --wait                    the same, once the pod's checkout reaches
#                                                         origin/master; it starts no poll after 40
#                                                         minutes, and then checks anyway
#        pod-skill-leftovers.sh --local <home> <source>   run the same check on this machine
# Exit: 0 clean | 1 an unmanaged path, a conflict or an obstructed line | 2 the check failed
# The Mac sends the p_ functions to the pod through declare -f, so shellcheck sees no caller.
# shellcheck disable=SC2329
set -euo pipefail

# The script needs bash 4.3 (unset 'out[-1]'); the check asks for bash 4.4, as
# skill-removal-hint.sh does. macOS /bin/bash is 3.2, so this check comes before any code that
# bash 3.2 cannot run.
if ((BASH_VERSINFO[0] < 4 || (BASH_VERSINFO[0] == 4 && BASH_VERSINFO[1] < 4))); then
  # If stderr is a pipe with no reader, SIGPIPE kills only the external printf. `|| true` lets the shell
  # reach exit 2. A builtin printf would need a trap, because SIGPIPE would kill the script with
  # 141. Under that trap, bash 3.2 keeps the text of the failed printf and writes it to stdout
  # when it exits.
  env printf 'check failed: %s\n' 'bash 4.4 or later is needed' >&2 || true
  exit 2
fi

NS=claude-telegram

# die and usage exit 2 even if their printf fails, as in the version check above. Each ignores
# SIGPIPE only just before it exits, because the NUL check in mac_run needs the default: with
# SIGPIPE ignored, tr would print "Broken pipe" errors when cmp stops reading early.
die() {
  trap '' PIPE
  printf 'check failed: %s\n' "$1" >&2 || true
  exit 2
}

usage() {
  trap '' PIPE
  printf 'usage: %s [--wait | --local <home> <source>]\n' "${0##*/}" >&2 || true
  exit 2
}

# --- the pod part ------------------------------------------------------------------------
# The Mac sends every p_ function to `bash -s` on the pod, so these functions must not use
# anything else from this file. They run without errexit and check each status themselves.

p_fail() {
  P_FAILED=1
  P_ERR+=("check failed: $1")
}

# mapfile treats a read error after a good open as the end of input and returns 0. A read loop
# does the same, but read reports the error on stderr, so the reader keeps that stderr in a file
# and checks its size. Every list ends with its delimiter, so a last record without one also
# fails the read. If the open fails, the outer redirect hides the shell's error, and opened
# stays 0. read drops a NUL byte from a newline-delimited list without an error, so the reader
# also compares the bytes it read (LC_ALL=C: one byte per character) with the file's size.
p_read_list() { # p_read_list <file> <delimiter: '' or $'\n'>: sets P_LIST; returns 1 if unreadable
  local LC_ALL=C rec='' opened=0 bytes=0 size
  P_LIST=()
  {
    {
      opened=1
      while IFS= read -r -d "$2" rec; do
        P_LIST+=("$rec")
        bytes=$((bytes + ${#rec} + 1))
      done
    } <"$1" 2>"$P_TMP/read-err"
  } 2>/dev/null
  if ((opened == 0)) || [[ -s "$P_TMP/read-err" || -n "$rec" ]]; then return 1; fi
  { size="$(wc -c <"$1")"; } 2>/dev/null || return 1
  [[ "$size" =~ ^[[:space:]]*([0-9]+)[[:space:]]*$ ]] && ((bytes == BASH_REMATCH[1]))
}

p_absent() { [[ "$1" == *'No such file or directory' || "$1" == *'Not a directory' ]]; }

# Command substitution strips every final line break of the target, so a sentinel keeps them.
# -n: macOS readlink adds a line break only if the target lacks one, so without -n the output
# of `s` and of `s` plus a line break is the same.
p_readlink() { # p_readlink <path>: sets P_LINK; returns 1 if readlink fails
  local out
  out="$(readlink -n -- "$1" && printf x)" || return 1
  P_LINK="${out%x}"
}

p_classify() {
  local p="$1" err
  P_TARGET=
  if [[ -L "$p" ]]; then
    p_readlink "$p" || return 1
    P_TARGET="$P_LINK"
    if [[ -d "$p" ]]; then
      P_KIND='link-folder'
    elif [[ -e "$p" ]]; then
      P_KIND='link-file'
    else
      # BSD stat -L reports the link itself, and succeeds, if the target is missing.
      err="$(stat -L -- "$p" 2>&1 >/dev/null)" || p_absent "$err" || return 1
      P_KIND='link-dangling'
    fi
  elif [[ -d "$p" ]]; then
    P_KIND='folder'
  elif [[ -e "$p" ]]; then
    P_KIND='file'
  elif err="$(stat -- "$p" 2>&1 >/dev/null)"; then
    return 1
  elif p_absent "$err"; then
    P_KIND='missing'
  else
    return 1
  fi
}

p_desc() {
  local t
  printf -v t '%q' "$P_TARGET"
  case "$P_KIND" in
  missing) P_DESC=nothing ;;
  file) P_DESC='a file' ;;
  folder) P_DESC='a real folder' ;;
  link-folder) P_DESC="a link to $t, which names a folder" ;;
  link-file) P_DESC="a link to $t, which names a file" ;;
  link-dangling) P_DESC="a dangling link to $t" ;;
  esac
}

p_effect() {
  case "$P_KIND" in
  missing) P_EFFECT='a Linux apply has no effect there' ;;
  file | folder) P_EFFECT='a Linux apply deletes it with all its contents' ;;
  *) P_EFFECT='a Linux apply removes the link only; its target stays' ;;
  esac
}

p_passable() { [[ "$P_KIND" == folder || "$P_KIND" == link-folder ]]; }

# Resolves the stored target as text, without following links, so `..` after a linked folder
# can name another path than the OS finds. Sets P_RES to a path relative to the home (empty
# for the home itself) or to an absolute target outside the home; command substitution would
# strip a final line break of the path. Returns 1 if a `..` component would leave the home.
p_resolve() { # p_resolve <link, relative to the home> <stored target> <home>
  local target="$2" home="$3" rest part out=()
  P_RES=
  if [[ "$target" == /* ]]; then
    if [[ "$target" == "$home" ]]; then
      rest=
    elif [[ "$target" == "$home"/* ]]; then
      rest="${target#"$home"/}"
    else
      P_RES="$target"
      return 0
    fi
  elif [[ "$1" == */* ]]; then
    rest="${1%/*}/$target"
  else
    rest="$target"
  fi
  while [[ -n "$rest" ]]; do
    part="${rest%%/*}"
    if [[ "$rest" == */* ]]; then rest="${rest#*/}"; else rest=; fi
    case "$part" in
    '' | .) ;;
    ..)
      ((${#out[@]})) || return 1
      unset 'out[-1]'
      ;;
    *) out+=("$part") ;;
    esac
  done
  local IFS=/
  P_RES="${out[*]}"
}

# An empty folder means the home itself, so a separate flag says whether the link resolved.
p_via() { # p_via <1 if the live link resolved> <its folder> <rest>: where a path below it resolves
  if (($1)); then printf ' (resolves to %q)' "${2:+$2/}$3"; fi
}

p_parse_block() { # p_parse_block <file>: fills P_BLOCK; returns 1 if the block is unreadable
  local line state=before
  P_BLOCK=()
  [[ -f "$1" ]] || return 1
  while IFS= read -r line || [[ -n "$line" ]]; do
    if [[ "$line" == '{{ if eq .chezmoi.os "linux" }}' ]]; then
      [[ "$state" == before ]] || return 1
      state=inside
    elif [[ "$state" == inside && "$line" == '{{ end }}' ]]; then
      state=after
    elif [[ "$line" == *'{{'* ]]; then
      return 1
    elif [[ "$state" == inside && -n "${line//[[:space:]]/}" && "$line" != '#'* ]]; then
      P_BLOCK+=("$line")
    fi
  done <"$1"
  [[ "$state" == after ]]
}

p_plain() {
  local rest part re='^(\.agents|\.claude|\.codex)/skills/[A-Za-z0-9._/@+-]+$'
  [[ "$1" =~ $re ]] || return 1
  rest="${1#*/skills/}"
  [[ "$rest" != */ ]] || return 1
  while :; do
    part="${rest%%/*}"
    case "$part" in '' | . | ..) return 1 ;; esac
    [[ "$rest" == */* ]] || return 0
    rest="${rest#*/}"
  done
}

# Every return 1 records a failure, because p_audit stops on it without a message of its own.
p_add_target() { # p_add_target <snapshot> <snapshot file> <target> <home>
  local snap="$1" f="$2" t="$3" home="$4" rel link qf
  printf -v qf '%q' "${f#"$snap"/}"
  if [[ "$t" != "$home"/* ]]; then
    p_fail "cannot map $qf"
    return 1
  fi
  rel="${t#"$home"/}"
  P_TRACKED+=("$rel")
  if [[ -L "$f" ]]; then
    # chezmoi follows a real symlink in its source, so the target is no link; the audit does not
    # model what chezmoi makes of it.
    p_fail "cannot audit a real symlink in the source tree: $qf"
    return 1
  elif [[ "${f##*/}" == symlink_*.tmpl ]]; then
    # The committed target is the rendered template, and the audit does not render templates.
    p_fail "cannot read the template link $qf"
    return 1
  elif [[ "${f##*/}" == symlink_* ]]; then
    if ! { link="$(<"$f")"; } 2>/dev/null; then
      p_fail "cannot read the link marker $qf"
      return 1
    fi
    link="${link#"${link%%[![:space:]]*}"}"
    P_LINKS["$rel"]="${link%"${link##*[![:space:]]}"}"
  else
    P_FILES+=("$rel")
  fi
}

# Step 5a. If a name or the home holds a line break, the name gets a `target-path` call of its
# own, because `target-path` prints one path per line. The sentinel keeps the final line breaks
# of a name.
p_map_targets() { # p_map_targets <snapshot> <home>
  local snap="$1" home="$2" d f out i
  local -a dirs=() files=() batch=() lines=()
  for d in dot_agents/skills dot_claude/skills dot_codex/skills; do
    if [[ -d "$snap/$d" ]]; then dirs+=("$snap/$d"); fi
  done
  ((${#dirs[@]})) || return 0
  if ! find "${dirs[@]}" \( -type f -o -type l \) -print0 >"$P_TMP/sources" 2>/dev/null; then
    p_fail "cannot list the snapshot's skill files"
    return 1
  fi
  if ! p_read_list "$P_TMP/sources" ''; then
    p_fail "cannot read the list of the snapshot's skill files"
    return 1
  fi
  files=("${P_LIST[@]}")
  for f in "${files[@]}"; do
    if [[ "$f" != *$'\n'* && "$home" != *$'\n'* ]]; then
      batch+=("$f")
    elif out="$("${P_CZ[@]}" target-path "$f" 2>/dev/null && printf x)"; then
      out="${out%x}"
      p_add_target "$snap" "$f" "${out%$'\n'}" "$home" || return 1
    else
      p_fail "cannot map $(printf '%q' "${f#"$snap"/}")"
      return 1
    fi
  done
  ((${#batch[@]})) || return 0
  if ! "${P_CZ[@]}" target-path "${batch[@]}" >"$P_TMP/targets" 2>/dev/null; then
    p_fail "chezmoi target-path failed"
    return 1
  fi
  if ! p_read_list "$P_TMP/targets" $'\n'; then
    p_fail "cannot read the output of chezmoi target-path"
    return 1
  fi
  lines=("${P_LIST[@]}")
  if ((${#lines[@]} != ${#batch[@]})); then
    p_fail "chezmoi target-path printed ${#lines[@]} paths for ${#batch[@]} files"
    return 1
  fi
  for i in "${!batch[@]}"; do
    p_add_target "$snap" "${batch[i]}" "${lines[i]}" "$home" || return 1
  done
}

p_covered_conflict() { # p_covered_conflict <line> <home> <tracked target...>
  local l="$1" home="$2" ql t q list=
  shift 2
  printf -v ql '%q' "$l"
  for t in "$@"; do
    printf -v q '%q' "$t"
    list="${list:+$list, }$q"
  done
  if ! p_classify "$home/$l"; then
    p_fail "cannot look up $ql"
    P_CONFLICT+=("the remove line $ql covers the tracked target $list")
    return
  fi
  p_desc
  p_effect
  P_CONFLICT+=("the remove line $ql covers the tracked target $list; the home holds at $ql: $P_DESC; $P_EFFECT")
}

p_link_conflict() { # p_link_conflict <line> <tracked link> <home>
  local l="$1" s="$2" home="$3" ql qs committed folder named resolved t q base='' linked=0 rest p sub=''
  local clause=''
  printf -v ql '%q' "$l"
  printf -v qs '%q' "$s"
  P_CONFLICT+=("the remove line $ql lies inside the tracked link $qs")
  committed="${P_LINKS[$s]}"
  if p_resolve "$s" "$committed" "$home" && [[ "$P_RES" != /* ]]; then
    folder="$P_RES"
    resolved="${folder:+$folder/}${l#"$s"/}"
    if [[ -n "$folder" ]]; then printf -v named '%q' "$folder"; else named='the home'; fi
    for t in "${P_TRACKED[@]}"; do
      if [[ "$t" == "$resolved" || "$t" == "$resolved"/* ]]; then
        printf -v q '%q' "$t"
        P_CONFLICT+=("  in the snapshot, $qs names $named, so $ql resolves to $(printf '%q' "$resolved"), which names or holds the tracked target $q")
      fi
    done
  fi
  if ! p_classify "$home/$s"; then
    p_fail "cannot look up $qs"
    return
  fi
  p_desc
  if [[ "$P_KIND" == link-* ]]; then
    if [[ "$P_TARGET" == "$committed" ]]; then
      clause='; its target equals the committed one'
    else
      clause="; its target differs from the committed one, $(printf '%q' "$committed")"
    fi
    if p_resolve "$s" "$P_TARGET" "$home"; then
      linked=1
      base="$P_RES"
    fi
  fi
  P_CONFLICT+=("  the home holds at $qs: $P_DESC$clause")
  if ! p_passable; then
    P_CONFLICT+=("  a Linux apply cannot reach $ql: the home holds at $qs: $P_DESC")
    return
  fi
  rest="${l#"$s"/}"
  p="$s"
  while [[ "$rest" == */* ]]; do
    p="$p/${rest%%/*}"
    sub="${sub:+$sub/}${rest%%/*}"
    rest="${rest#*/}"
    if ! p_classify "$home/$p"; then
      p_fail "cannot look up $(printf '%q' "$p")"
      return
    fi
    p_desc
    if ! p_passable; then
      P_CONFLICT+=("  a Linux apply cannot reach $ql: the home holds at $(printf '%q' "$p")$(p_via "$linked" "$base" "$sub"): $P_DESC")
      return
    fi
    P_CONFLICT+=("  the home holds at $(printf '%q' "$p")$(p_via "$linked" "$base" "$sub"): $P_DESC")
  done
  if ! p_classify "$home/$l"; then
    p_fail "cannot look up $ql"
    return
  fi
  p_desc
  p_effect
  P_CONFLICT+=("  a Linux apply reaches $ql$(p_via "$linked" "$base" "${l#"$s"/}"); the home holds there: $P_DESC; $P_EFFECT")
}

p_obstructed() { # p_obstructed <line> <tracked file> <home>
  local ql qf
  printf -v ql '%q' "$1"
  printf -v qf '%q' "$2"
  if ! p_classify "$3/$2"; then
    p_fail "cannot look up $qf"
    P_OBSTRUCTED+=("the remove line $ql lies inside the tracked file $qf")
    return
  fi
  p_desc
  P_OBSTRUCTED+=("the remove line $ql lies inside the tracked file $qf; the home holds at $qf: $P_DESC")
}

p_outcome() { # p_outcome <plain line> <home>
  local l="$1" home="$2" t ql
  local -a covered=()
  for t in "${P_TRACKED[@]}"; do
    if [[ "$t" == "$l" || "$t" == "$l"/* ]]; then covered+=("$t"); fi
  done
  if ((${#covered[@]})); then
    p_covered_conflict "$l" "$home" "${covered[@]}"
    return
  fi
  for t in "${!P_LINKS[@]}"; do
    if [[ "$l" == "$t"/* ]]; then
      p_link_conflict "$l" "$t" "$home"
      return
    fi
  done
  for t in "${P_FILES[@]}"; do
    if [[ "$l" == "$t"/* ]]; then
      p_obstructed "$l" "$t" "$home"
      return
    fi
  done
  printf -v ql '%q' "$l"
  if ! p_classify "$home/$l"; then
    p_fail "cannot look up $ql"
  elif [[ "$P_KIND" == missing ]]; then
    P_DROP+=("$l")
  fi
}

p_check_source() { # step 2
  local head status
  if ! head="$(git -C "$1" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null)"; then
    P_HEAD_OK=0
    p_fail "the pod's source is unreadable: git rev-parse HEAD failed"
  elif [[ "$head" != "$EXPECTED" ]]; then
    P_HEAD_OK=0
    p_fail "the pod's source is at $head, not at $EXPECTED"
  fi
  if ! status="$(git -C "$1" status --porcelain --untracked-files=all 2>/dev/null)"; then
    p_fail "the pod's source is unreadable: git status failed"
  elif [[ -n "$status" ]]; then
    p_fail "the pod's source is dirty"
  fi
}

p_unmanaged() { # step 3
  if ! "${P_CZ[@]}" unmanaged --path-style relative -0 "${P_ROOTS[@]}" >"$P_TMP/unmanaged" 2>/dev/null; then
    p_fail "chezmoi unmanaged failed"
  elif ! p_read_list "$P_TMP/unmanaged" ''; then
    p_fail "cannot read the output of chezmoi unmanaged"
  else
    P_UNMANAGED=("${P_LIST[@]}")
  fi
}

p_ignored() { # step 4
  local home="$1" root entry rel
  local -a managed=() entries=()
  local -A unmanaged=()
  if ! "${P_CZ[@]}" managed --path-style relative -0 "${P_ROOTS[@]}" >"$P_TMP/managed" 2>/dev/null; then
    p_fail "chezmoi managed failed"
    return
  fi
  if ! p_read_list "$P_TMP/managed" ''; then
    p_fail "cannot read the output of chezmoi managed"
    return
  fi
  managed=("${P_LIST[@]}")
  for rel in "${managed[@]}"; do P_MANAGED["$rel"]=1; done
  for rel in "${P_UNMANAGED[@]}"; do unmanaged["$rel"]=1; done
  for root in .agents/skills .claude/skills .codex/skills; do
    # -H follows a root that is itself a link to a folder; without it find lists nothing.
    if ! find -H "$home/$root" -mindepth 1 -maxdepth 1 -print0 >"$P_TMP/entries" 2>/dev/null; then
      p_fail "cannot list $root"
      continue
    fi
    if ! p_read_list "$P_TMP/entries" ''; then
      p_fail "cannot read the entries of $root"
      return
    fi
    entries=("${P_LIST[@]}")
    for entry in "${entries[@]}"; do
      rel="${entry#"$home"/}"
      if [[ -z "${P_MANAGED[$rel]:-}" && -z "${unmanaged[$rel]:-}" ]]; then P_IGNORED+=("$rel"); fi
    done
  done
}

p_audit() { # step 5
  local home="$1" l
  if ! p_parse_block "$P_TMP/snapshot/.chezmoiremove"; then
    p_fail "cannot find the Linux block"
    return
  fi
  p_map_targets "$P_TMP/snapshot" "$home" || return
  for l in "${P_BLOCK[@]}"; do
    if p_plain "$l"; then
      p_outcome "$l" "$home"
    else
      P_INSPECT+=("$l")
    fi
  done
}

p_recheck() { # step 5c
  local head
  ((P_HEAD_OK)) || return 0
  if ! head="$(git -C "$1" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null)" || [[ "$head" != "$EXPECTED" ]]; then
    p_fail "the pod's source moved during the check"
  fi
}

p_compare() { # step 5d
  local d
  local -A unmanaged=()
  for d in "${P_UNMANAGED[@]}"; do unmanaged["$d"]=1; done
  for d in "${P_DROP[@]}"; do
    if [[ -n "${unmanaged[$d]:-}" ]]; then
      p_fail "the home changed during the check"
      return
    fi
  done
}

# The sentinel keeps the final line breaks of the folder name. The last expansion removes the
# one line break that pwd adds.
p_physical() { # p_physical <folder>: sets P_DIR to its physical path; returns 1 if cd fails
  local out
  out="$(cd -P -- "$1" 2>/dev/null && pwd && printf x)" || return 1
  out="${out%x}"
  P_DIR="${out%$'\n'}"
}

p_steps() { # p_steps <home> <source>
  local home src
  if [[ -z "${EXPECTED:-}" ]]; then
    p_fail "EXPECTED is not set"
    return
  fi
  if ! p_physical "$1"; then
    p_fail "cannot open the home $(printf '%q' "$1")"
    return
  fi
  home="$P_DIR"
  if ! p_physical "$2"; then
    p_fail "cannot open the source $(printf '%q' "$2")"
    return
  fi
  src="$P_DIR"
  if [[ -z "${LEFTOVER_LOCAL:-}" ]]; then p_check_source "$src"; fi
  # An explicit template: BSD mktemp -d without one ignores TMPDIR.
  if ! P_TMP="$(mktemp -d "${TMPDIR:-/tmp}/pod-skill-leftovers.XXXXXX" 2>/dev/null)"; then
    P_TMP=
    p_fail "cannot make a temp folder"
    return
  fi
  # A temp index keeps the source's own index untouched. Unlike git archive, checkout-index
  # also writes files that .gitattributes marks export-ignore.
  if ! GIT_INDEX_FILE="$P_TMP/index" git -C "$src" read-tree "$EXPECTED" >/dev/null 2>&1; then
    p_fail "git read-tree of $EXPECTED for the snapshot failed"
    return
  fi
  if ! GIT_INDEX_FILE="$P_TMP/index" git -C "$src" checkout-index -a --prefix="$P_TMP/snapshot/" >/dev/null 2>&1; then
    p_fail "git checkout-index of the snapshot failed"
    return
  fi
  : >"$P_TMP/chezmoi.toml"
  P_CZ=(chezmoi --source "$P_TMP/snapshot" --destination "$home" --config "$P_TMP/chezmoi.toml"
    --persistent-state "$P_TMP/state.boltdb" --cache "$P_TMP/cache" --no-tty)
  P_ROOTS=("$home/.agents/skills" "$home/.claude/skills" "$home/.codex/skills")
  p_unmanaged
  p_ignored "$home"
  p_audit "$home"
  p_recheck "$src"
  p_compare
}

p_print() {
  local e result=0
  if ((P_FAILED)); then
    result=2
  elif ((${#P_UNMANAGED[@]} + ${#P_CONFLICT[@]} + ${#P_OBSTRUCTED[@]})); then
    result=1
  fi
  for e in "${P_ERR[@]}"; do printf '%s\n' "$e" >&2; done
  if ((P_FAILED)); then printf '%s\n' 'diagnostic only: rerun before any edit'; fi
  for e in "${P_UNMANAGED[@]}"; do printf 'unmanaged: %q\n' "$e"; done
  for e in "${P_IGNORED[@]}"; do printf 'ignored: %q\n' "$e"; done
  for e in "${P_CONFLICT[@]}"; do printf 'conflict: %s\n' "$e"; done
  for e in "${P_OBSTRUCTED[@]}"; do printf 'obstructed: %s\n' "$e"; done
  for e in "${P_DROP[@]}"; do printf 'drop: %q\n' "$e"; done
  for e in "${P_INSPECT[@]}"; do printf 'inspect: %q\n' "$e"; done
  printf 'RESULT %s\n' "$result"
}

p_main() {
  export LC_ALL=C
  P_FAILED=0 P_HEAD_OK=1 P_TMP=
  P_ERR=() P_UNMANAGED=() P_IGNORED=() P_CONFLICT=() P_OBSTRUCTED=() P_DROP=() P_INSPECT=()
  P_TRACKED=() P_FILES=() P_BLOCK=()
  declare -gA P_LINKS=() P_MANAGED=()
  p_steps "${LEFTOVER_HOME:-$HOME}" "${LEFTOVER_SOURCE:-$HOME/.local/share/chezmoi}"
  if [[ -n "$P_TMP" ]] && ! rm -rf -- "$P_TMP" 2>/dev/null; then
    p_fail "cannot remove $(printf '%q' "$P_TMP")"
  fi
  p_print
}

# --- the Mac part ------------------------------------------------------------------------

pod_script() {
  local -a names
  # The caller's || turns off set -e in here, so every step checks its own status.
  mapfile -t names < <(compgen -A function p_) || return 1
  declare -f "${names[@]}" || return 1
  printf 'p_main\n'
}

# A cut-off run must not show lists that look final, so nothing from the pod reaches the
# terminal before its last line passes the check.
mac_run() { # mac_run <command...>: sends the pod script to the command's stdin
  local out last code='' rc=0
  MAC_TMP="$(mktemp -d "${TMPDIR:-/tmp}/pod-skill-leftovers.XXXXXX")" || die "cannot make a temp folder"
  # Under set -e, a failed rm in the trap would replace the script's exit status.
  trap 'rm -rf "$MAC_TMP" || true' EXIT
  # If the write fails under set -e, the script exits 1, which the review reads as a finished
  # check with findings.
  { pod_script >"$MAC_TMP/script"; } 2>/dev/null || die "cannot write the pod script"
  "$@" <"$MAC_TMP/script" >"$MAC_TMP/out" 2>"$MAC_TMP/err" || rc=$?
  # Command substitution drops NUL bytes, so `RES<NUL>ULT 0` would read as `RESULT 0`. The
  # check rejects any NUL before it reads the file into a variable.
  # shellcheck disable=SC2094 # tr and cmp both only read the file
  if ! LC_ALL=C tr -d '\000' <"$MAC_TMP/out" | cmp -s - "$MAC_TMP/out"; then
    die "incomplete response from the pod"
  fi
  if ! out="$(cat "$MAC_TMP/out" && printf x)"; then
    die "cannot read the response from the pod"
  fi
  out="${out%x}"
  last="${out%$'\n'}"
  last="${last##*$'\n'}"
  if [[ "$last" =~ ^RESULT\ ([012])$ ]]; then code="${BASH_REMATCH[1]}"; fi
  if ((rc != 0)) || [[ "$out" != *$'\n' || -z "$code" ]]; then
    die "incomplete response from the pod"
  fi
  # Under set -e a failed print would exit 1, which the review reads as a finished check with
  # findings. The lists print from the variable, so only the checked bytes reach stdout.
  # The script ignores SIGPIPE only from here on. A write to a pipe whose reader has exited then
  # fails like any other write, instead of killing the script with status 141.
  trap '' PIPE
  cat "$MAC_TMP/err" >&2 || die "cannot print the stderr of the pod"
  printf '%s' "$out" || die "cannot print the response from the pod"
  exit "$code"
}

find_pod() {
  local json names
  if ! json="$(kubectl get pods -n "$NS" -l app=claude-telegram -o json 2>/dev/null)"; then
    die "kubectl get pods -n $NS failed"
  fi
  if ! names="$(jq -r '
      if type == "object" and (.items | type) == "array" then .items[] else error("not a pod list") end
      | select(.metadata.deletionTimestamp == null)
      | select(any(.status.conditions[]?; .type == "Ready" and .status == "True"))
      | .metadata.name' <<<"$json" 2>/dev/null)"; then
    die "cannot read the pod list from kubectl get pods -n $NS"
  fi
  if [[ -z "$names" ]]; then die "no Ready pod in $NS that is not being deleted"; fi
  if [[ "$names" == *$'\n'* ]]; then die "more than one Ready pod in $NS: ${names//$'\n'/ }"; fi
  printf '%s' "$names"
}

fetch_expected() {
  local source="$HOME/.local/share/chezmoi"
  # An explicit refspec: a plain fetch that misses master would leave a stale origin/master.
  git -C "$source" fetch --quiet origin '+refs/heads/master:refs/remotes/origin/master' >/dev/null 2>&1 ||
    die "cannot fetch refs/heads/master from origin into $source"
  EXPECTED="$(git -C "$source" rev-parse --verify --quiet 'refs/remotes/origin/master^{commit}' 2>/dev/null)" ||
    die "cannot read refs/remotes/origin/master"
}

plain_run() {
  local pod
  fetch_expected
  pod="$(find_pod)" || exit 2
  mac_run kubectl exec -i -n "$NS" "$pod" -c sync -- env "EXPECTED=$EXPECTED" bash -s
}

# --- the wait ----------------------------------------------------------------------------
# The clock's and the probe's answers go to files: command substitution drops NUL bytes and
# trailing newlines, which the checks must see.

# The monotonic clock: a change to the wall clock must not move the deadline.
# shellcheck disable=SC2054 # the commas belong to one perl argument
WAIT_CLOCK=(perl -MTime::HiRes=clock_gettime,CLOCK_MONOTONIC -e 'printf "%d\n", clock_gettime(CLOCK_MONOTONIC)')

# Check each count's assignment on its own line: inside [[ ]], a wc that prints the right count
# and then fails would pass.
one_newline_at_end() {
  local n
  n="$(LC_ALL=C tr -cd '\n' <"$1" | wc -c)" || return 1
  [[ "$n" =~ ^[[:space:]]*1[[:space:]]*$ ]] || return 1
  tail -c 1 "$1" | cmp -s - <(printf '\n')
}

wait_now() { # sets NOW to the clock in whole seconds
  local f="$WAIT_TMP/clock"
  "${WAIT_CLOCK[@]}" >"$f" 2>/dev/null || die "cannot read the clock"
  if ! one_newline_at_end "$f" || ! LC_ALL=C tr -d '0-9\n' <"$f" | cmp -s - /dev/null ||
    ! IFS= read -r NOW <"$f" || [[ ! "$NOW" =~ ^[0-9]{1,18}$ ]]; then
    die "cannot read the clock"
  fi
  NOW=$((10#$NOW))
}

# Sets HEAD_SEEN to the pod's HEAD. Returns 1 if the exec fails or its answer is anything but 40
# lowercase hex digits and one newline, whatever the exec printed.
probe_head() { # probe_head <pod>
  local f="$WAIT_TMP/probe" n
  # The caller's || turns off set -e in here, so every step checks its own status.
  # shellcheck disable=SC2016 # $HOME expands on the pod
  { printf '%s\n' 'git -C "$HOME/.local/share/chezmoi" rev-parse --verify --quiet "HEAD^{commit}"' \
    >"$WAIT_TMP/probe.sh"; } 2>/dev/null || return 1
  kubectl exec -i -n "$NS" "$1" -c sync -- bash -s <"$WAIT_TMP/probe.sh" >"$f" 2>/dev/null || return 1
  n="$(wc -c <"$f")" || return 1
  [[ "$n" =~ ^[[:space:]]*41[[:space:]]*$ ]] || return 1
  LC_ALL=C tr -d '0-9a-f\n' <"$f" | cmp -s - /dev/null || return 1
  one_newline_at_end "$f" || return 1
  IFS= read -r HEAD_SEEN <"$f"
}

wait_var() { # wait_var <name> <default>: sets WAIT_VALUE
  WAIT_VALUE="${!1-$2}"
  [[ "$WAIT_VALUE" =~ ^(0|[1-9][0-9]{0,4})$ ]] ||
    die "$1 must be a whole number of seconds from 0 to 99999"
  WAIT_VALUE=$((10#$WAIT_VALUE))
}

# mac_run sets its own EXIT trap, so the wait removes its folder first. Under set -e a failed rm,
# here or in the trap, would exit 1, which the review reads as a finished check with findings.
wait_cleanup() {
  trap - EXIT
  rm -rf "$WAIT_TMP" || die "cannot remove $WAIT_TMP"
}

# The first poll always runs. A later poll starts only before the deadline. A poll that has
# started runs to its end, and its match counts even after the deadline. A call that hangs makes
# the run hang, as in a run without --wait.
wait_run() {
  local start poll limit deadline left pod
  WAIT_TMP="$(mktemp -d "${TMPDIR:-/tmp}/pod-skill-leftovers.XXXXXX")" || die "cannot make a temp folder"
  trap 'rm -rf "$WAIT_TMP" || true' EXIT
  wait_now
  start=$NOW
  wait_var LEFTOVER_WAIT_POLL 60
  poll=$WAIT_VALUE
  wait_var LEFTOVER_WAIT_LIMIT 2400
  limit=$WAIT_VALUE
  deadline=$((start + limit))
  while :; do
    fetch_expected
    pod="$(find_pod)" || exit 2
    probe_head "$pod" || die "cannot read the pod's HEAD"
    if [[ "$HEAD_SEEN" == "$EXPECTED" ]]; then
      wait_cleanup
      mac_run kubectl exec -i -n "$NS" "$pod" -c sync -- env "EXPECTED=$EXPECTED" bash -s
    fi
    wait_now
    left=$((deadline - NOW))
    if ((left <= 0)); then break; fi
    sleep "$((poll < left ? poll : left))" || die "sleep failed"
    wait_now
    if ((NOW >= deadline)); then break; fi
  done
  wait_cleanup
  plain_run
}

main() {
  local expected
  if [[ "${1:-}" == --local ]]; then
    (($# == 3)) || usage
    expected="$(git -C "$3" rev-parse --verify --quiet 'HEAD^{commit}' 2>/dev/null)" ||
      die "cannot read HEAD of $(printf '%q' "$3")"
    # $BASH passed the version check; the first bash on PATH can be macOS /bin/bash 3.2.
    mac_run env "EXPECTED=$expected" "LEFTOVER_HOME=$2" "LEFTOVER_SOURCE=$3" LEFTOVER_LOCAL=1 "$BASH" -s
  fi
  if [[ "${1:-}" == --wait ]]; then
    (($# == 1)) || usage
    wait_run
  fi
  (($# == 0)) || usage
  plain_run
}

main "$@"
