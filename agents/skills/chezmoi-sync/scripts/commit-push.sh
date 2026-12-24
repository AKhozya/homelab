#!/usr/bin/env bash
# Commit only the named files of the dotfiles source checkout, run the
# skill-removal hint on that commit, push it, and report what the push sent.
#
# Usage: commit-push.sh [--source <dir>] [--expect-branch <name>] [--expect-tip <commit>]
#                       -m <message> -- <file>...
#   --source  the checkout; default ~/.local/share/chezmoi
#   --expect-branch  the branch that HEAD must name when the run starts. If HEAD
#             names another branch, the run stops with exit 6 before it writes
#             anything. Pass the name the caller read before its own checks, so a
#             switch between those checks and this run cannot send the commit to
#             another branch
#   --expect-tip  the commit that the branch must be at, here and on the remote, so
#             the push carries only the new commit. If the local branch is elsewhere,
#             the run stops with exit 6. If the remote branch is elsewhere, git
#             refuses the push (a lease on that commit), and the run exits 1; the
#             new commit then stays on the local branch
#   -m        one line; no line break and no AI marker (git-commit-style.sh sees
#             only command text that holds `git commit`, so it never sees this one)
#   <file>    a file, relative to the top of the checkout (as `git status --short`
#             prints it) or absolute inside it. Never a folder or the top itself.
#             Git reads each name literally, so * and [ are plain characters.
#
# Exit  0 committed; the remote has the commit
#       1 committed; the push failed, was refused, or its result is unknown.
#         Do not run the script again: report its output to the operator
#       2 usage error, or the checkout is not on a branch
#       3 a file is refused, matches nothing, or the change reaches an unnamed path
#       4 nothing to commit in the named files
#       5 a git step, the pre-commit hook (or no such hook) or the commit failed
#       6 another session switched or moved the branch, or has a merge,
#         cherry-pick, revert or rebase in progress, or HEAD does not name
#         --expect-branch, or the branch is not at --expect-tip
#       8 committed and pushed, but one or more shared index entries were left
#         as they were; the report names each file
# Only exits 0, 1 and 8 mean this run moved the branch or wrote the shared
# index. A pre-commit hook that fails can still have changed working-tree files.
#
# After a push to master on GitHub, the script also prints a line if the CI run of the
# previous tip did not succeed or the script could not read its result. The line does not
# change the exit status.
#
# The script builds the commit from a private index, so other sessions' staged
# and unstaged changes stay out of it, and it moves the branch only with a
# compare-and-swap. It runs .githooks/pre-commit through `git hook run`; other
# commit hooks (commit-msg, prepare-commit-msg) do not run.
# Assumption: no session switches branches in this checkout during a run. If
# the caller checks the branch before this run, it passes --expect-branch, so
# the script sees a switch between that check and its start. A checkout writes
# files before it moves HEAD, so no check here can see one that is still
# running. A gap also remains between the last check of an index entry
# and the update-index that writes it.
# bash 3.2 syntax only: `env bash` resolves to /bin/bash 3.2 if Homebrew's PATH
# setup has not run.
set -euo pipefail
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE GIT_PREFIX GIT_COMMON_DIR GIT_OBJECT_DIRECTORY
unset GIT_GLOB_PATHSPECS GIT_NOGLOB_PATHSPECS GIT_ICASE_PATHSPECS GIT_LITERAL_PATHSPECS

say() { printf 'commit-push: %s\n' "$*" >&2; }
quit() {
  local code=$1
  shift
  say "$*"
  exit "$code"
}

src=${HOME:-}/.local/share/chezmoi
msg=""
have_msg=0
expect=""
expect_branch=""
files=()
while [ $# -gt 0 ]; do
  case $1 in
  --source)
    [ $# -ge 2 ] && [ -n "$2" ] || quit 2 "--source needs a folder"
    src=$2
    shift 2
    ;;
  --expect-branch)
    [ $# -ge 2 ] && [ -n "$2" ] || quit 2 "--expect-branch needs a branch name"
    expect_branch=$2
    shift 2
    ;;
  --expect-tip)
    [ $# -ge 2 ] && [ -n "$2" ] || quit 2 "--expect-tip needs a commit"
    expect=$2
    shift 2
    ;;
  -m)
    [ $# -ge 2 ] || quit 2 "-m needs a message"
    msg=$2
    have_msg=1
    shift 2
    ;;
  --)
    shift
    files=("$@")
    break
    ;;
  -h | --help)
    awk 'NR == 1 { next } /^#/ { print; next } { exit }' "$0" >&2
    exit 2
    ;;
  *) quit 2 "unknown argument: $1 (give the files after --)" ;;
  esac
done
[ "$have_msg" = 1 ] && [ -n "$msg" ] || quit 2 "give a commit message with -m"
[ ${#files[@]} -gt 0 ] || quit 2 "give the files after --"

case $msg in
*$'\n'* | *$'\r'*) quit 2 "the message must be one line" ;;
esac
robot=$'\xf0\x9f\xa4\x96'
case $msg in
*"Claude Code"* | *"$robot"*) quit 2 "the message names an AI tool; remove it" ;;
esac
shopt -s nocasematch
if [[ $msg =~ co-authored-by:[[:space:]]*claude ]] || [[ $msg =~ generated\ with\ .*claude ]]; then
  quit 2 "the message names an AI tool; remove it"
fi
shopt -u nocasematch

top=$(git -C "$src" rev-parse --show-toplevel 2>/dev/null) || quit 2 "not a git checkout: $src"
gitdir=$(git -C "$top" rev-parse --absolute-git-dir) || quit 2 "no git folder for $top"
g() { git -C "$top" "$@"; }

ref=$(g symbolic-ref -q HEAD) || quit 2 "HEAD is detached in $top; check out a branch"
case $ref in
refs/heads/?*) branch=${ref#refs/heads/} ;;
*) quit 2 "HEAD names $ref, not a branch" ;;
esac
# check_branch compares HEAD with $ref from here on, so this one check covers the run.
[ -z "$expect_branch" ] || [ "$ref" = "refs/heads/$expect_branch" ] ||
  quit 6 "HEAD names $branch, not the expected branch $expect_branch; this run did not move a branch"
before=$(g rev-parse -q --verify "$ref^{commit}") || quit 2 "$branch has no commit yet"
expect_oid=""
if [ -n "$expect" ]; then
  expect_oid=$(g rev-parse -q --verify "$expect^{commit}") || quit 2 "--expect-tip names no commit: $expect"
  # check_branch compares the tip with $before from here on, so this one check covers the run.
  [ "$before" = "$expect_oid" ] ||
    quit 6 "$branch is at $before, not at the expected tip $expect_oid; this run did not move the branch"
fi
remote=$(g config "branch.$branch.remote" 2>/dev/null) || remote=origin

# Paths: relative to the top, no empty, `.` or `..` part, never a folder.
paths=()
for f in "${files[@]}"; do
  p=$f
  case $p in
  /*)
    case $p in
    "$top"/?*) p=${p#"$top"/} ;;
    *) quit 3 "$f is outside $top; for a target path, run chezmoi source-path first" ;;
    esac
    ;;
  esac
  case /$p/ in
  *//* | */./* | */../*) quit 3 "refused path: '$f' (give a plain file path, as git status prints it)" ;;
  esac
  if [ -d "$top/$p" ] && [ ! -L "$top/$p" ]; then
    quit 3 "$f is a folder; name its files"
  fi
  if [ "$(g cat-file -t "$before:$p" 2>/dev/null || true)" = tree ]; then
    quit 3 "$f is a folder in $branch; name its files"
  fi
  paths+=("$p")
done

tmp=""
trap 'rm -rf -- ${tmp:+"$tmp"}' EXIT
tmp=$(mktemp -d "$gitdir/commit-push.XXXXXX") || quit 5 "mktemp failed in $gitdir"
idx=$tmp/index
pg() { GIT_INDEX_FILE=$idx git -C "$top" "$@"; }

pg read-tree "$before" || quit 5 "read-tree failed; this run did not move the branch"
pg -c core.hooksPath=/dev/null --literal-pathspecs add -A -- "${paths[@]}" ||
  quit 3 "git add refused the files above; this run did not move the branch"

busy() {
  local h d
  for h in MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD; do
    if g rev-parse -q --verify "$h" >/dev/null; then
      printf '%s' "$h"
      return 0
    fi
  done
  # --git-path alone prints a path relative to $top, not to the caller's folder.
  # A multi-commit cherry-pick or revert can leave sequencer/ without a *_HEAD.
  for d in rebase-merge rebase-apply sequencer; do
    if [ -e "$(g rev-parse --path-format=absolute --git-path "$d")" ]; then
      printf '%s' "$d"
      return 0
    fi
  done
  return 1
}

check_branch() {
  local now_ref now_tip op
  # A merge left in the shared checkout would later be committed on top of
  # this commit with the other session's index.
  if op=$(busy); then
    quit 6 "another session has an operation in progress ($op); this run did not move the branch"
  fi
  now_ref=$(g symbolic-ref -q HEAD) || now_ref=""
  now_tip=$(g rev-parse -q --verify "$ref^{commit}") || now_tip=""
  [ "$now_ref" = "$ref" ] && [ "$now_tip" = "$before" ] ||
    quit 6 "another session switched or moved $branch during the run; this run did not move the branch"
}
check_branch

changed=0
extra=""
while IFS= read -r -d '' c; do
  changed=$((changed + 1))
  named=0
  for p in "${paths[@]}"; do
    if [ "$p" = "$c" ]; then
      named=1
      break
    fi
  done
  [ "$named" = 1 ] || extra="$extra '$c'"
done < <(pg diff --cached --name-only -z --no-renames "$before" || printf 'commit-push-diff-failed\0')
case $extra in
*"'commit-push-diff-failed'"*) quit 5 "git diff failed; this run did not move the branch" ;;
esac
[ "$changed" -gt 0 ] || quit 4 "nothing to commit in the named files"
[ -z "$extra" ] || quit 3 "the change reaches unnamed paths:$extra; this run did not move the branch"

tree=$(pg write-tree) || quit 5 "write-tree failed; this run did not move the branch"

# The dotfiles pre-commit hook runs gitleaks with the repo's own rules; a
# second scan here would ignore that allowlist and refuse what CI accepts.
# No --ignore-missing: if git cannot find or run the configured pre-commit
# hook, the run stops instead of committing an unscanned change.
pg hook run pre-commit >&2 || quit 5 "the pre-commit hook failed or was not found; this run did not move the branch"
tree2=$(pg write-tree) || quit 5 "write-tree failed; this run did not move the branch"
[ "$tree2" = "$tree" ] || quit 5 "the pre-commit hook changed the staged tree; this run did not move the branch"
check_branch

sign=()
gpgsign=$(g config --bool commit.gpgsign) && grc=0 || grc=$?
case $grc in
0) [ "$gpgsign" != true ] || sign=(-S) ;;
1) ;;
*) quit 5 "git cannot read commit.gpgsign; this run did not move the branch" ;;
esac
err=$tmp/commit.err
make_commit() {
  # commit-tree ignores commit.gpgsign, so the caller passes -S itself.
  g commit-tree "$@" "$tree" -p "$before" -m "$msg" 2>"$err"
}
if [ ${#sign[@]} -gt 0 ]; then
  oid=$(make_commit -S) || oid=""
else
  oid=$(make_commit) || oid=""
fi
cat "$err" >&2
if [ -z "$oid" ] && [ ${#sign[@]} -gt 0 ] && grep -qF 'error: 1Password:' "$err"; then
  say "1Password could not sign; retrying once unsigned"
  oid=$(make_commit) || oid=""
  cat "$err" >&2
  [ -n "$oid" ] || quit 5 "the unsigned retry failed too; this run did not move the branch"
fi
[ -n "$oid" ] || quit 5 "the commit failed; this run did not move the branch"

# Signing can wait for 1Password, so another session may have started a merge
# since check_branch. Git has no lock that spans this check and update-ref.
check_branch
if ! g update-ref -m "commit-push: $msg" "$ref" "$oid" "$before"; then
  if [ "$(g rev-parse -q --verify "$ref^{commit}" || true)" = "$before" ]; then
    quit 5 "git could not write $ref (see the error above); this run did not move the branch"
  fi
  quit 6 "another session moved $branch; your commit $oid is not on it"
fi
say "committed $oid on $branch"

# Each entry changes only if it still holds what this run started from, so a
# newer staging by another session or a later commit keeps its entry.
left=""
for p in "${paths[@]}"; do
  why=""
  now_ref=$(g symbolic-ref -q HEAD) || now_ref=""
  now_tip=$(g rev-parse -q --verify "$ref^{commit}") || now_tip=""
  if [ "$now_ref" != "$ref" ]; then
    why="HEAD no longer names $branch"
  elif [ "$now_tip" != "$oid" ]; then
    why="$branch moved past $oid"
  else
    shared=$(g --literal-pathspecs ls-files -s -- "$p" | awk '{ print $1, $2, $3 }') || shared="?"
    base=$(g --literal-pathspecs ls-tree "$before" -- "$p" | awk '{ print $1, $3, 0 }') || base="!"
    if [ "$shared" != "$base" ]; then
      why="its staged entry differs from $before (another session's staging)"
    else
      new=$(g --literal-pathspecs ls-tree "$oid" -- "$p" | awk '{ print $1, $3 }') || new="?"
      case $new in
      "") g update-index --force-remove -- "$p" || why="update-index failed" ;;
      "?") why="ls-tree failed" ;;
      *) g update-index --add --cacheinfo "${new% *}" "${new#* }" "$p" || why="update-index failed" ;;
      esac
    fi
  fi
  if [ -n "$why" ]; then
    left=yes
    say "index entry of $p left as it was: $why"
    say "  inspect: git -C '$top' --literal-pathspecs diff --cached $oid -- '$p'"
  fi
done

estimate=$(g log --format='%H %h %s' "$oid" --not --remotes="$remote" 2>/dev/null) || estimate=""

self_dir=$(cd -P -- "$(dirname -- "$0")" && pwd -P)
hint=$self_dir/skill-removal-hint.sh
[ -f "$hint" ] || hint=$self_dir/executable_skill-removal-hint.sh
if [ -f "$hint" ]; then
  # The hint's report never stops the push, as in the old sync block.
  bash "$hint" --source "$top" "$oid" || true
else
  say "skill-removal hint not found beside $0; no report"
fi

list() {
  local h short subject
  while IFS=' ' read -r h short subject; do
    [ -n "$h" ] || continue
    if [ "$h" = "$oid" ]; then
      printf '  %s %s\n' "$short" "$subject"
    else
      printf '  %s %s [not this run]\n' "$short" "$subject"
    fi
  done
}

# This reads the run of the previous tip, because waiting for this push's own run would hold up
# every sync. Nothing here changes the exit status, because the push has already succeeded.
ci_report() {
  local old=$1 url slug say_ci run status result link
  # A push starts validate.yaml on master only.
  [ "$branch" = master ] || return 0
  g cat-file -e "$old:.github/workflows/validate.yaml" 2>/dev/null || return 0
  url=$(g remote get-url --push "$remote" 2>/dev/null) || return 0
  case $url in
  https://github.com/?* | ssh://git@github.com/?* | git@github.com:?*) slug=${url#*github.com?} ;;
  *) return 0 ;;
  esac
  slug=${slug%.git}
  say_ci="commit-push: CI before this push ($(g rev-parse --short "$old")):"
  if ! command -v gh >/dev/null || ! command -v timeout >/dev/null; then
    printf '%s not read, because gh or timeout is missing\n' "$say_ci"
    return 0
  fi
  run=$(GH_PROMPT_DISABLED=1 timeout -k 5 15 gh run list -R "$slug" --workflow validate.yaml \
    --branch master --commit "$old" --limit 1 --json status,conclusion,url \
    --jq '.[] | [.status, .conclusion, .url] | join(" ")' </dev/null 2>/dev/null) || {
      printf '%s not read, because gh failed or did not answer in 15 seconds\n' "$say_ci"
      return 0
    }
  read -r status result link <<<"$run"
  case "$status $result" in
  " ") printf '%s GitHub has no run for it\n' "$say_ci" ;;
  "completed success") ;;
  "completed "*) printf '%s %s %s\n' "$say_ci" "$result" "$link" ;;
  *) printf '%s not finished yet\n' "$say_ci" ;;
  esac
}

push_out=$tmp/push.out
rc=0
# A plain push accepts any fast-forward, so a remote rewound to an older commit would get
# the commits between back. The lease refuses unless the remote branch is at the expected tip.
lease=()
[ -z "$expect_oid" ] || lease=("--force-with-lease=refs/heads/$branch:$expect_oid")
g push --porcelain ${lease[@]+"${lease[@]}"} "$remote" "$oid:refs/heads/$branch" >"$push_out" 2>"$tmp/push.err" || rc=$?
cat "$tmp/push.err" >&2
line=$(awk -F '\t' -v want="$oid:refs/heads/$branch" '$2 == want' "$push_out")
lines=$(awk -F '\t' -v want="$oid:refs/heads/$branch" '$2 == want' "$push_out" | wc -l | tr -d ' ')
flag=${line:0:1}
summary=$(printf '%s' "$line" | awk -F '\t' '{ print $3 }')
if [ "$rc" -ne 0 ] || [ "$lines" != 1 ]; then
  # This report expects exactly one result for the branch.
  [ "$lines" = 1 ] || say "the push printed $lines results for $branch; check each push URL"
  flag="!"
fi
case $flag in
" ")
  printf 'commit-push: pushed %s to %s %s:\n' "$summary" "$remote" "$branch"
  g log --format='%H %h %s' "$summary" | list
  if old=$(g rev-parse -q --verify "${summary%%..*}^{commit}"); then ci_report "$old" || true; fi
  ;;
"*")
  printf 'commit-push: created %s on %s at %s\n' "$branch" "$remote" "$oid"
  printf 'commit-push: commits sent, estimated from local remote-tracking refs:\n'
  printf '%s\n' "$estimate" | list
  ;;
"=")
  printf 'commit-push: the push sent no commits: %s %s already had %s\n' "$remote" "$branch" "$oid"
  ;;
*)
  cat "$push_out" >&2
  say "the push to $remote refs/heads/$branch failed or its result is unknown"
  say "commit $oid is on local $branch. Do not run this script again; report this output to the operator"
  exit 1
  ;;
esac
[ -z "$left" ] || exit 8
exit 0
