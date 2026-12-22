#!/usr/bin/env bash
# worktree-cleanup.sh — scan/remove merged+clean git worktrees and their wt-* branches.
#
# usage: worktree-cleanup.sh [--repo DIR] [--apply] [--gh] [WORKTREE_PATH]
#   default        dry-run scan: verdict per worktree + orphan branches (wt-*, or upstream gone)
#   WORKTREE_PATH  target a single worktree (post-task cleanup)
#   --apply        perform removals (dry-run otherwise)
#   --gh           once all local actions have finished, run one `gh pr list` for each named
#                  UNMERGED branch. The first branch whose merged PR head equals the tip
#                  recorded during the scan starts a "PR notes" section at the end of stdout;
#                  each later match adds one line. The script never deletes on that evidence;
#                  those branches stay kept.
#
# Verdicts: MERGED-CLEAN | SQUASH-MERGED (both removable) | FRESH | BUSY | DIRTY | UNMERGED |
#           LOCKED | PRUNABLE | MAIN
# Merged = the tip is an ancestor of origin/HEAD. If origin/HEAD is unset or points at a
# missing ref, the script removes no worktree or branch and says so on stderr.
# FRESH = branch never moved since creation. Scan mode keeps it; naming the path removes it.
# BUSY = a rebase, bisect, merge, cherry-pick or revert is in progress there, or the script
# cannot read the worktree's git dir. If any worktree is unreadable, no branch is deleted.
# MAIN = the primary worktree, or a linked worktree on the primary's branch (main if the
# primary is detached) or on origin/HEAD's branch.
# Every branch delete goes through branch-drop.sh (next to this script): it deletes only at
# the checked oid, keeps a branch any worktree uses, and removes the branch's config section.
# The output prints the restore command, which brings back the commit, not the config.
# A squash-merged branch is deleted only if merging it into origin/HEAD would change nothing.
# A merged branch whose live upstream lacks its tip is kept, as `git branch -d` does.
# "Upstream gone" comes from the last `git fetch --prune`; this script does not fetch.
# Without --gh the script makes no GitHub PR lookup. With --gh, each lookup runs under
# `timeout -k 5 30` if `timeout` is installed, and with no time limit if it is not.
# --gh needs gh, jq, origin/HEAD and a github.com origin URL; if one is missing, it prints a
# note on stderr and looks nothing up.
# Merged-ness tested on the worktree HEAD oid (detached-safe, tag-shadow-safe).
# Gitignored files do NOT count as dirty — declared disposable by definition.
# Exit: 0 ok, 2 bad args, 3 not a git repo.
set -euo pipefail

# _wtc_gh starts at 0, so a caller's exported _wtc_gh cannot switch --gh on.
REPO=. APPLY=0 _wtc_gh=0 TARGET=""
while (($#)); do
  case "$1" in
  --repo)
    REPO="$2"
    shift 2
    ;;
  --apply)
    APPLY=1
    shift
    ;;
  --gh)
    _wtc_gh=1
    shift
    ;;
  -h | --help)
    grep -E '^#( |$)' "$0" | cut -c3-
    exit 0
    ;;
  *)
    TARGET="$1"
    shift
    ;;
  esac
done
git -C "$REPO" rev-parse --git-dir >/dev/null 2>&1 || {
  echo "not a git repo: $REPO" >&2
  exit 3
}
if [[ -n $TARGET ]]; then
  RESOLVED=$(cd "$TARGET" 2>/dev/null && pwd) || {
    echo "not a directory: $TARGET" >&2
    exit 2
  }
  TARGET="$RESOLVED"
fi
# awk reads to the end: if it exits at the first match, git can receive SIGPIPE while it still
# writes. pipefail then ends this script with status 141 and no message.
MAIN_WT=$(git -C "$REPO" worktree list --porcelain | awk '/^worktree / && !n++ {print substr($0,10)}')
REPO_ABS=$(cd "$REPO" && pwd)
# full symbolic ref (refs/heads/…) so a same-named tag can never shadow it
DEFAULT=$(git -C "$MAIN_WT" symbolic-ref HEAD 2>/dev/null || echo refs/heads/main)
# Both merge checks compare against origin/HEAD, so the result does not depend on the branch
# the primary worktree has checked out or on an unpushed merge in local main.
BASE=$(git -C "$REPO" symbolic-ref -q refs/remotes/origin/HEAD || true)
if [[ -n $BASE ]] && ! git -C "$REPO" rev-parse --verify -q "$BASE^{commit}" >/dev/null; then
  BASE=""
fi
if [[ -z $BASE ]]; then
  if git -C "$REPO" remote get-url origin >/dev/null 2>&1; then
    echo "NOTE: origin/HEAD is unset or points at a missing ref; no worktree or branch is removed (git remote set-head origin -a sets it)" >&2
  else
    echo "NOTE: no origin remote; no worktree or branch is removed" >&2
  fi
fi
default_names=() # a linked worktree on one of these is MAIN; the orphan scan skips them
[[ $DEFAULT == refs/heads/* ]] && default_names+=("${DEFAULT#refs/heads/}")
[[ -n $BASE ]] && default_names+=("${BASE#refs/remotes/origin/}")
held=""    # why no branch may be deleted this run; empty if every worktree is readable
handled=() # branches the worktree pass decided; the orphan pass skips them

# --gh: the PR must have merged into origin/HEAD's branch of this repo's GitHub project.
# Each global that --gh adds starts with _wtc_. If --gh is absent, _wtc_pr_project,
# _wtc_base_name, _wtc_branches and _wtc_oids keep the caller's values: a child git can trace
# any exported variable through trace2.envVars. The prefix also keeps clear of GH_REPO, which
# gh itself reads.
gh_setup() {
  local url="" tool r rec=()
  _wtc_pr_project="" _wtc_base_name="" _wtc_branches=() _wtc_oids=()
  if [[ -z $BASE ]]; then
    echo "NOTE --gh: origin/HEAD is unset or points at a missing ref; no PR lookup" >&2
    return 1
  fi
  for tool in gh jq; do
    if ! command -v "$tool" >/dev/null 2>&1; then
      echo "NOTE --gh: $tool is not installed; no PR lookup" >&2
      return 1
    fi
  done
  # The script reads remote.origin.url with `config`, not `get-url`, so an insteadOf rewrite
  # cannot change the project. It takes the first value, because fetch uses the first and `--get`
  # returns the last, and reads it NUL-delimited, because a value can hold a newline. The last
  # record is git's exit status: `read` succeeds even if git fails after printing a value.
  while IFS= read -r -d '' r; do rec+=("$r"); done < <(
    s=0
    git -C "$REPO" config -z --get-all remote.origin.url || s=$?
    printf '%s\0' "$s"
  )
  if ((${#rec[@]} >= 2)) && [[ ${rec[${#rec[@]} - 1]} == 0 ]]; then url=${rec[0]}; fi
  if [[ $url =~ ^(git@github\.com:|https://github\.com/|ssh://git@github\.com/)([A-Za-z0-9_.-]+)/([A-Za-z0-9_.-]+)$ ]]; then
    _wtc_pr_project="${BASH_REMATCH[2]}/${BASH_REMATCH[3]%.git}"
  fi
  if [[ -z $_wtc_pr_project || $_wtc_pr_project == */ ]]; then
    echo "NOTE --gh: origin is not a github.com URL; no PR lookup" >&2
    return 1
  fi
  _wtc_base_name=${BASE#refs/remotes/origin/}
}
if ((_wtc_gh)) && ! gh_setup; then _wtc_gh=0; fi

# Two worktrees can hold one branch (`worktree add --force`); the first record wins.
gh_record() { # gh_record <branch> <oid>
  local b
  if ((_wtc_gh)) && [[ -n $1 && -n $2 ]]; then
    for b in ${_wtc_branches[@]+"${_wtc_branches[@]}"}; do
      [[ $b == "$1" ]] && return 0
    done
    _wtc_branches+=("$1")
    _wtc_oids+=("$2")
  fi
}

# Runs after the last local action, so a slow lookup cannot delay a removal. gh reads
# /dev/null, so it cannot read input meant for the caller.
# -R stops GH_REPO, GH_HOST or a gh default repo from redirecting the query.
gh_lookups() {
  local i n json t=() printed=0
  ((_wtc_gh)) || return 0
  if command -v timeout >/dev/null 2>&1; then t=(timeout -k 5 30); fi
  for ((i = 0; i < ${#_wtc_branches[@]}; i++)); do
    if json=$(${t[@]+"${t[@]}"} gh pr list -R "github.com/$_wtc_pr_project" --head "${_wtc_branches[i]}" \
      --base "$_wtc_base_name" --state merged --limit 200 --json number,headRefOid,isCrossRepository \
      </dev/null 2>/dev/null) &&
      n=$(jq -r --arg t "${_wtc_oids[i]}" \
        'map(select(.isCrossRepository == false and .headRefOid == $t)) | .[0].number // empty' \
        <<<"$json" 2>/dev/null) && [[ -n $n ]]; then
      if ((! printed)); then
        echo "PR notes (--gh): each branch below is kept"
        printed=1
      fi
      printf '  %s  PR #%s merged %s, the branch tip at scan time\n' "${_wtc_branches[i]}" "$n" "${_wtc_oids[i]}"
    fi
  done
}

act() { # act <desc> <cmd...>
  local desc="$1"
  shift
  if ((APPLY)); then
    if "$@"; then
      echo "REMOVED  $desc"
    else
      echo "FAILED   $desc" >&2
      return 1
    fi
  else
    echo "would remove  $desc"
  fi
}

# A Codex broker and its app-server child pin cwd at spawn. Delete the directory under them
# and both stay alive on an unnamed inode — nothing crashes, nothing logs, and every later
# Codex turn aborts mid-flight with turn_aborted/interrupted. Evict before removing, not after.
# Scoped to broker processes on purpose: a user shell parked in the worktree is harmless, and
# killing it would not be. Anchored to the plugin's real argv, since `pgrep -f` on a bare name
# also selects a grep or an editor that merely mentions it.
BROKER_RE='app-server-broker\.mjs serve( |$)|/codex app-server$|/codex-code-mode-host$'

# Returns non-zero when a broker is still holding the directory, so the caller skips removal.
# Removing it anyway is what strands the broker in the first place.
evict_brokers() { # evict_brokers <worktree-path>
  local root="$1" root_raw="$1" pid cwd argv chain p rc=0
  # A MERGED-CLEAN worktree was just stat'd by git, so failing to resolve it here means
  # something unexpected (permissions, a race) — not "already gone". Block rather than assume.
  root=$(cd "$root" 2>/dev/null && pwd -P) || {
    echo "BLOCKED  cannot resolve $root_raw — not removing it" >&2
    return 1
  }
  if ! command -v lsof >/dev/null 2>&1; then
    # No lsof: harmless when no broker exists at all, unsafe to guess otherwise. pgrep exits 1
    # for "no match" and 2/3 for its own failures — only the first means "none", so anything
    # else has to block rather than read as an all-clear.
    pgrep -f "$BROKER_RE" >/dev/null 2>&1 && rc=0 || rc=$?
    if ((rc == 1)); then return 0; fi
    if ((rc > 1)); then
      echo "BLOCKED  pgrep failed (exit $rc) — cannot prove no broker holds $root" >&2
      return 1
    fi
    echo "BLOCKED  no lsof — cannot prove no broker holds $root" >&2
    return 1
  fi
  chain="" p=$$
  while [[ -n $p && $p -gt 1 ]]; do
    chain="$chain $p"
    p=$(ps -o ppid= -p "$p" 2>/dev/null | tr -d ' ' || true)
  done
  for pid in $(pgrep -f "$BROKER_RE" 2>/dev/null || true); do
    cwd=$(lsof -a -p "$pid" -d cwd -Fn 2>/dev/null | sed -n 's/^n//p' | tail -1 || true)
    [[ -n $cwd ]] || continue
    # Fall back to the raw path when it will not resolve (already-deleted cwd) rather than
    # skipping the process: an unresolvable path must not read as "not in this worktree".
    cwd=$(cd "$cwd" 2>/dev/null && pwd -P || echo "$cwd")
    # Compare against both spellings: an unresolvable cwd keeps its raw path, which may match
    # the pre-canonical root even when it cannot match the resolved one.
    [[ $cwd == "$root" || $cwd == "$root"/* || $cwd == "$root_raw" || $cwd == "$root_raw"/* ]] ||
      continue
    # Never signal the process tree running this cleanup — that is a Codex turn removing its
    # own worktree, and killing it would abort the very task doing the tidying.
    if [[ " $chain " == *" $pid "* ]]; then
      echo "BLOCKED  broker pid $pid is this process's own ancestor — not removing $root" >&2
      rc=1
      continue
    fi
    if ((APPLY)); then
      # Recheck argv immediately before signalling: the pid may have been recycled since pgrep.
      # Empty output is ambiguous — the process exited, or ps failed while it is still there.
      # Only the first is safe to walk away from, so ask kill -0 which one it was.
      argv=$(ps -o command= -p "$pid" 2>/dev/null || true)
      if [[ -z $argv ]]; then
        if kill -0 "$pid" 2>/dev/null; then
          echo "BLOCKED  cannot read argv of live pid $pid — not removing $root" >&2
          rc=1
        fi
        continue
      fi
      if ! grep -Eq "$BROKER_RE" <<<"$argv"; then
        echo "SKIPPED  pid $pid no longer a broker"
        continue
      fi
      # A failed kill means gone (ESRCH) or alive-but-unsignallable (EPERM); only the first is
      # safe to treat as evicted. kill returning 0 only means the signal was accepted, so the
      # loop below still waits for the process to actually go.
      if ! kill -TERM "$pid" 2>/dev/null; then
        if kill -0 "$pid" 2>/dev/null; then
          echo "BLOCKED  cannot signal broker pid $pid — not removing $root" >&2
          rc=1
        fi
        continue
      fi
      for _ in $(seq 1 20); do
        kill -0 "$pid" 2>/dev/null || break
        sleep 0.25
      done
      if kill -0 "$pid" 2>/dev/null; then
        echo "BLOCKED  broker pid $pid survived SIGTERM — not removing $root" >&2
        rc=1
      else
        echo "EVICTED  codex broker pid $pid (cwd $cwd)"
      fi
    else
      echo "would evict   codex broker pid $pid (cwd $cwd)"
    fi
  done
  return $rc
}

# A just-created worktree is clean and its HEAD is an ancestor of main, so it looks merged. It
# holds a session that has not committed yet, and removing it deletes that session's worktree and
# branch. A branch reflog with one entry ("Created from") has never moved. A missing reflog cannot
# prove that main contains the branch's work, so scan mode keeps the worktree.
fresh() { # fresh <branch> <head-oid>
  if [[ -n $1 ]]; then
    (($(git -C "$REPO" reflog show --format=%H "refs/heads/$1" 2>/dev/null | wc -l) <= 1))
  else
    # Detached at the tip of DEFAULT or origin/HEAD: no commit of its own, as a just-created one.
    [[ $2 == "$(git -C "$REPO" rev-parse "$DEFAULT")" ]] ||
      [[ -n $BASE && $2 == "$(git -C "$REPO" rev-parse "$BASE")" ]]
  fi
}

merged() { # merged <oid>
  [[ -n $BASE ]] && git -C "$REPO" merge-base --is-ancestor "$1" "$BASE" 2>/dev/null
}

is_default() { # is_default <branch>
  local n
  [[ -n $1 ]] || return 1
  for n in ${default_names[@]+"${default_names[@]}"}; do
    [[ $n == "$1" ]] && return 0
  done
  return 1
}

busy() { # busy <worktree-path>
  # The state files git keeps while an operation is stopped. `sequencer` alone remains after
  # the conflicting commit of a multi-commit cherry-pick or revert is committed, before
  # --continue. A git dir that cannot be read counts as busy: nothing proves it is idle.
  local gd f
  gd=$(git -C "$1" rev-parse --absolute-git-dir 2>/dev/null) || return 0
  for f in rebase-merge rebase-apply sequencer BISECT_START MERGE_HEAD CHERRY_PICK_HEAD REVERT_HEAD; do
    [[ -e $gd/$f ]] && return 0
  done
  return 1
}

# A squash merge applies the branch's net change to main as one new commit, so the branch tip
# is never an ancestor of main and `branch --delete` refuses it unless its upstream holds the
# tip. Instead, every path the branch
# changed since its merge base must hold the same mode and blob on main as on the branch tip.
# If main edited one of those paths since, the script keeps the branch. The comparison uses the
# plumbing command diff-tree, which reads no diff config, attributes or merge drivers, with
# --no-renames, so a moved file counts as changed. Rejected: `git cherry` (its patch ids ignore
# whitespace and line position) and merge-tree tree equality (a merge driver or renormalization
# can drop the branch's side and still return main's tree).
squash_merged() { # squash_merged <oid>
  local mb changed differ
  [[ -n $BASE ]] || return 1
  mb=$(git -C "$REPO" merge-base "$BASE" "$1" 2>/dev/null) || return 1
  changed=$(git -C "$REPO" diff-tree -r --no-renames --name-only -z "$mb" "$1" | wc -c) || return 1
  # No net change leaves nothing to compare, so the branch is not proven merged.
  ((changed > 0)) || return 1
  # NUL-separated literal paths, because a path may hold a tab, a newline or a glob character.
  differ=$(git -C "$REPO" diff-tree -r --no-renames --name-only -z "$mb" "$1" |
    xargs -0 git --literal-pathspecs -C "$REPO" diff-tree -r --no-renames -z "$1" "$BASE" -- |
    wc -c) || return 1
  ((differ == 0))
}

drop_branch() { # drop_branch <kind or ""> <branch> <oid>
  # Every delete goes through branch-drop.sh: it deletes only if the branch still points at the
  # checked oid, keeps a branch that any worktree has checked out, rebases or bisects, refuses a
  # symbolic ref, and with --drop-config removes the branch's config as `git branch -d` does.
  # %q keeps the restore command safe to paste: a path or branch name may hold `$`, `;` or a
  # backtick.
  local b=$2 oid=$3 restore desc up bd out rc=0
  handled+=("$b")
  printf -v restore 'git -C %q branch %q %q' "$REPO_ABS" "$b" "$oid"
  desc="${1:+$1 }branch $b (restore: $restore)"
  if [[ -n $held ]]; then
    echo "KEPT     $desc: $held" >&2
    return 0
  fi
  # `git branch -d` refuses a merged branch whose live upstream lacks its tip; keep that rule
  # for the ancestor path. The squash check already proved that origin/HEAD holds the change.
  if [[ $1 != squash-merged ]]; then
    up=$(git -C "$REPO" for-each-ref --format='%(upstream)' "refs/heads/$b")
    if [[ -n $up ]] && git -C "$REPO" rev-parse --verify -q "$up^{commit}" >/dev/null &&
      ! git -C "$REPO" merge-base --is-ancestor "$oid" "$up"; then
      echo "KEPT     $desc: its upstream $up lacks the tip" >&2
      return 0
    fi
  fi
  if ((! APPLY)); then
    echo "would remove  $desc"
    return 0
  fi
  bd="$(dirname "${BASH_SOURCE[0]}")/branch-drop.sh"
  if [[ ! -x $bd ]]; then
    echo "KEPT     $desc: branch-drop.sh not found next to this script" >&2
    return 0
  fi
  out=$("$bd" drop --drop-config --repo "$REPO_ABS" --branch "$b" --expect "$oid" 2>&1) || rc=$?
  if ((rc == 0)) && grep -q '^deleted local ' <<<"$out"; then
    echo "REMOVED  $desc"
    grep '^branch-drop: NOTE: ' <<<"$out" >&2 || true
  elif ((rc == 0)); then
    echo "SKIPPED  $desc: no local branch"
  elif ((rc == 3)); then
    echo "KEPT     $desc: $(sed -n 's/^branch-drop: kept: //p' <<<"$out" | head -1)" >&2
  else
    echo "FAILED   $desc: $out" >&2
  fi
}

hold_unreadable() { # hold_unreadable <worktree-path> <prunable 0|1>
  # branch-drop.sh keeps the branch it was asked about if a worktree is unreadable. This
  # pre-pass makes that a run-wide hold: no branch is deleted, with one NOTE.
  [[ -n $1 && $2 == 0 && -z $held ]] || return 0
  if ! git -C "$1" rev-parse --absolute-git-dir >/dev/null 2>&1; then
    held="worktree $1 is unreadable"
    echo "NOTE: $held; no branch is deleted this run" >&2
  fi
}
p="" pr=0
if wl=$(git -C "$REPO" worktree list --porcelain); then
  while IFS= read -r line; do
    case "$line" in
    worktree\ *)
      hold_unreadable "$p" "$pr"
      p="${line#worktree }" pr=0
      ;;
    prunable*) pr=1 ;;
    esac
  done <<<"$wl"
  hold_unreadable "$p" "$pr"
else
  held="git worktree list failed"
  echo "NOTE: $held; no branch is deleted this run" >&2
fi

# --- worktrees ---
wt_path="" wt_branch="" wt_head="" wt_locked=0 wt_prunable=0
flush() {
  [[ -z $wt_path ]] && return 0
  [[ -n $TARGET && $wt_path != "$TARGET" ]] && return 0
  local verdict
  if [[ $wt_path == "$MAIN_WT" ]]; then
    verdict=MAIN
  elif ((wt_prunable)); then
    verdict=PRUNABLE # dir gone; git worktree prune handles it
  elif ((wt_locked)); then
    verdict=LOCKED
  elif is_default "$wt_branch"; then
    verdict=MAIN
  elif busy "$wt_path"; then
    verdict=BUSY
  elif [[ -n $(git -C "$wt_path" status --porcelain 2>/dev/null) ]]; then
    verdict=DIRTY
  elif [[ -z $wt_head ]]; then
    verdict=UNMERGED
  elif ! merged "$wt_head"; then
    # worktree HEAD oid — correct for detached too
    if squash_merged "$wt_head"; then verdict=SQUASH-MERGED; else verdict=UNMERGED; fi
  elif [[ -z $TARGET ]] && fresh "$wt_branch" "$wt_head"; then
    verdict=FRESH
  else
    verdict=MERGED-CLEAN
  fi
  printf '%-13s %s  (branch: %s)\n' "$verdict" "$wt_path" "${wt_branch:-detached}"
  [[ $verdict == UNMERGED ]] && gh_record "$wt_branch" "$wt_head"
  if [[ $verdict == MERGED-CLEAN || $verdict == SQUASH-MERGED ]]; then
    if ! evict_brokers "$wt_path"; then
      echo "SKIPPED  $wt_path (broker still holds it)" >&2
      return 0
    fi
    if act "worktree $wt_path" git -C "$REPO" worktree remove "$wt_path"; then
      if [[ -n $wt_branch && $verdict == SQUASH-MERGED ]]; then
        drop_branch squash-merged "$wt_branch" "$wt_head"
      elif [[ -n $wt_branch ]]; then
        drop_branch "" "$wt_branch" "$wt_head"
      fi
    elif [[ -n $wt_branch ]]; then
      handled+=("$wt_branch")
      echo "KEPT     branch $wt_branch: its worktree is still there" >&2
    fi
  fi
}
while IFS= read -r line; do
  case "$line" in
  worktree\ *)
    flush
    wt_path="${line#worktree }" wt_branch="" wt_head="" wt_locked=0 wt_prunable=0
    ;;
  HEAD\ *) wt_head="${line#HEAD }" ;;
  branch\ *) wt_branch="${line#branch refs/heads/}" ;;
  locked*) wt_locked=1 ;;
  prunable*) wt_prunable=1 ;;
  esac
done < <(git -C "$REPO" worktree list --porcelain)
flush

# --- orphan branches (no worktree): wt-*, plus any whose upstream is gone ---
# A gone upstream usually means the PR merged and GitHub deleted its branch. The scan leaves
# alone a branch outside wt-* that has no upstream.
if [[ -z $TARGET ]]; then
  inuse=$(git -C "$REPO" worktree list --porcelain | grep -E '^branch ' | sed 's|branch refs/heads/||' || true)
  candidates=$({
    git -C "$REPO" for-each-ref --format='%(refname:short)' 'refs/heads/wt-*'
    git -C "$REPO" for-each-ref --format='%(refname:short) %(upstream:track)' refs/heads |
      awk '$2 == "[gone]" {print $1}'
  } | sort -u)
  for b in $candidates; do
    grep -qxF "$b" <<<"$inuse" && continue
    is_default "$b" && continue
    # A branch the worktree pass decided is not judged again: one kept because it moved
    # would otherwise be judged at its new tip.
    for h in ${handled[@]+"${handled[@]}"}; do
      [[ $h == "$b" ]] && continue 2
    done
    oid=$(git -C "$REPO" rev-parse "refs/heads/$b")
    if merged "$oid"; then
      drop_branch "orphan merged" "$b" "$oid"
    elif squash_merged "$oid"; then
      drop_branch squash-merged "$b" "$oid"
    else
      echo "UNMERGED      orphan branch $b (kept)"
      gh_record "$b" "$oid"
    fi
  done
  ((APPLY)) && git -C "$REPO" worktree prune
fi
gh_lookups
exit 0
