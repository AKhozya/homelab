#!/usr/bin/env bash
# worktree-cleanup-selfcheck.sh — prove worktree-cleanup.sh deletes merged and squash-merged
# branches and keeps everything else. Builds a scratch repo with a bare "remote", so
# "[gone]" upstreams come from a real `git fetch --prune`. Runs isolated from the user's git
# config, because signing or hooks there would make the setup commits fail or prompt.
#
# usage: worktree-cleanup-selfcheck.sh     exit 0 = all cases pass, 1 = a case failed
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
cleanup="$here/worktree-cleanup.sh"
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$tmp/gitconfig"
git config --global user.name selfcheck
git config --global user.email selfcheck@localhost
git config --global init.defaultBranch main

fail=0
check() { # check <description> <command...>
  if "${@:2}"; then echo "ok    $1"; else
    echo "FAIL  $1"
    fail=1
  fi
}
# shellcheck disable=SC2329 # called through check()
has() { git -C "$repo" show-ref --verify --quiet "refs/heads/$1"; }
# shellcheck disable=SC2329 # called through check()
lacks() { ! has "$1"; }
state() { git -C "$repo" for-each-ref --format='%(refname) %(objectname)' refs/heads && git -C "$repo" worktree list; }
# shellcheck disable=SC2329 # called through check()
kept() { grep -qxF "refs/heads/$1 $(git -C "$repo" rev-parse --verify -q "refs/heads/$1")" <<<"$before"; }

git init -q --bare "$tmp/remote.git"
# A space and an apostrophe in the path catch a quoting slip in the script or the restore command.
repo="$tmp/re po'x"
git clone -q "$tmp/remote.git" "$repo" 2>/dev/null
cd "$repo"
echo base >f && git add f && git commit -qm base
# If both sides edit a keep-ours path, a merge returns main's version of it, so a check built on
# merging would call the branch merged.
git config merge.keepours.driver true
mkdir keep && echo "* merge=keepours" >keep/.gitattributes
echo "m.txt merge=keepours" >.gitattributes && echo base >m.txt && echo base >keep/$'a\tb\tunspecified' &&
  git add .gitattributes m.txt keep && git commit -qm attributes && git push -q origin main
# A clone of an empty remote has no origin/HEAD; a real clone of a GitHub repo does.
git remote set-head -q origin main 2>/dev/null || git remote set-head origin main >/dev/null
root=$(git rev-parse main)

# branch <name> <file> <content>: one commit on a new branch off main, pushed with upstream.
branch() {
  git switch -qc "$1" main
  echo "$3" >"$2" && git add "$2" && git commit -qm "$1"
  git push -qu origin "$1" 2>/dev/null
  git switch -q main
}
squash() { # squash <branch>: land the branch on main as one new commit
  git merge -q --squash "$1" >/dev/null 2>&1 && git commit -qm "squash $1"
}
worktree() { # worktree <branch> <file>: a worktree on a new branch with one commit
  git worktree add -q -b "$1" "$tmp/$1" "$root"
  (cd "$tmp/$1" && echo "$1" >"$2" && git add "$2" && git commit -qm "$1")
}

branch sq a.txt "squashed change"   # squash-merged, then main moves on -> delete
branch un b.txt "never merged"      # upstream gone, not on main -> keep
branch anc c.txt "fast-forwarded"   # ancestor-merged -> delete
branch rework d.txt "first version" # main lands a different version -> keep
branch ws p.py "    x = 1"          # main lands the same line with other indentation -> keep
branch rev r.txt "reverted later"   # squash-merged, then main reverts it -> keep
branch drv m.txt "branch version"   # main edits a keep-ours path differently -> keep
# A path holding tabs catches a slip in NUL-separated path handling.
branch tab keep/$'a\tb\tunspecified' "branch version" # same, inside a keep-ours directory -> keep
# Same blob, other mode: a check that compares only blob ids would call it merged.
git switch -qc mode main && chmod +x f && git add f && git commit -qm mode &&
  git push -qu origin mode 2>/dev/null && git switch -q main # never merged -> keep
# Two commits that cancel out leave no net change, so nothing proves the branch merged.
git switch -qc empty main && echo tmp >t.txt && git add t.txt && git commit -qm add &&
  git rm -q t.txt && git commit -qm remove && git push -qu origin empty 2>/dev/null &&
  git switch -q main # no net change -> keep
git switch -qc local main && echo local >e.txt && git add e.txt && git commit -qm local &&
  git switch -q main # never pushed, unmerged -> not a candidate, keep

echo unrelated >g.txt && git add g.txt && git commit -qm unrelated # main moves before the squash
squash sq
git merge -q --ff-only anc 2>/dev/null || git merge -q --no-edit anc
echo "second version" >d.txt && git add d.txt && git commit -qm "rework landed differently"
# git cherry's patch ids ignore whitespace, so it reports ws as merged.
echo "  x = 1" >p.py && git add p.py && git commit -qm "same line, other indentation"
echo "main version" >m.txt && echo "main version" >keep/$'a\tb\tunspecified' &&
  git add m.txt keep && git commit -qm "main edits the keep-ours paths"
squash rev && git revert --no-edit HEAD >/dev/null
echo later >h.txt && git add h.txt && git commit -qm later # main moves after the squash

worktree wt-sq w.txt # squash-merged and clean -> remove
squash wt-sq
worktree wt-un u.txt    # unmerged -> keep
worktree wt-dirty x.txt # squash-merged but holds an uncommitted file -> keep
squash wt-dirty
echo uncommitted >"$tmp/wt-dirty/y.txt"

git push -q origin main
git push -q origin --delete sq un anc rework ws rev drv tab mode empty 2>/dev/null
git fetch -q --prune

before=$(state)
main_oid=$(git rev-parse main)
sq_oid=$(git rev-parse sq)
printf -v want 'git -C %q branch sq %s' "$repo" "$sq_oid"

dry=$("$cleanup" --repo "$repo")
check "dry run changes no branch and no worktree" test "$before" == "$(state)"
check "dry run reports the squash-merged worktree" grep -q "^SQUASH-MERGED .*wt-sq" <<<"$dry"
check "dry run names the restore command" grep -qF "would remove  squash-merged branch sq (restore: $want)" <<<"$dry"

out=$("$cleanup" --repo "$repo" --apply)
check "squash-merged branch with gone upstream is deleted" lacks sq
check "ancestor-merged branch with gone upstream is deleted" lacks anc
check "unmerged branch with gone upstream is kept at its tip" kept un
check "branch whose change main reworked is kept at its tip" kept rework
check "branch whose line main holds with other whitespace is kept at its tip" kept ws
check "squash-merged branch that main later reverted is kept at its tip" kept rev
check "branch touching a keep-ours merge-driver path is kept at its tip" kept drv
check "branch touching a keep-ours path with tabs in its name is kept at its tip" kept tab
check "never-pushed unmerged branch is kept at its tip" kept local
check "branch that changes only a file mode is kept at its tip" kept mode
check "branch with no net change is kept at its tip" kept empty
check "squash-merged wt-* branch is deleted" lacks wt-sq
check "squash-merged worktree directory is removed" test ! -d "$tmp/wt-sq"
# shellcheck disable=SC2016 # $1 and $2 expand in the inner shell
check "unmerged worktree and its branch are kept" bash -c 'test -d "$1" && grep -qF "$1" <<<"$(git -C "$2" worktree list)"' _ "$tmp/wt-un" "$repo"
check "unmerged worktree branch is kept at its tip" kept wt-un
check "dirty worktree keeps its uncommitted file" test -f "$tmp/wt-dirty/y.txt"
check "dirty worktree branch is kept at its tip" kept wt-dirty
check "main still points at the same commit" test "$main_oid" == "$(git rev-parse main)"

check "output prints the restore command with the repo and the deleted oid" \
  grep -qF "REMOVED  squash-merged branch sq (restore: $want)" <<<"$out"
(cd "$tmp" && eval "$want") || true # from another directory, so the command must carry -C
check "restore command brings the branch back at the same commit" \
  test "$(git -C "$repo" rev-parse --verify -q refs/heads/sq)" == "$sq_oid"

# Merge and diff config must not change a verdict: the check compares blobs, not merge results.
branch sq2 s.txt "second squash" && squash sq2
git push -q origin main && git push -q origin --delete sq2 2>/dev/null && git fetch -q --prune
git config merge.default keepours && git config merge.renormalize true &&
  git config diff.ignoreSubmodules all && git config diff.external false
# shellcheck disable=SC2016 # $1 and $2 expand in the inner shell
check "a second run with hostile merge and diff config succeeds" \
  bash -c '"$1" --repo "$2" --apply >/dev/null' _ "$cleanup" "$repo"
check "squash-merged branch is deleted under that config" lacks sq2
check "branch touching a keep-ours path is still kept at its tip under that config" kept drv
git config --unset merge.default && git config --unset merge.renormalize &&
  git config --unset diff.ignoreSubmodules && git config --unset diff.external

# The primary worktree on a branch that alone holds a squash: origin/main lacks the work.
branch ysq y.txt "only on feat"
git switch -qc feat main && squash ysq && git push -q origin --delete ysq 2>/dev/null &&
  git fetch -q --prune
ysq_oid=$(git rev-parse ysq)
# shellcheck disable=SC2016 # $1 and $2 expand in the inner shell
check "a run with the primary worktree on another branch succeeds" \
  bash -c '"$1" --repo "$2" --apply >/dev/null' _ "$cleanup" "$repo"
check "branch squashed only into the checked-out branch is kept at its tip" \
  test "$(git rev-parse --verify -q refs/heads/ysq)" == "$ysq_oid"
git switch -q main

# If origin/HEAD is unset, there is no remote default branch to compare against.
git remote set-head -q origin -d 2>/dev/null || git remote set-head origin -d >/dev/null
# shellcheck disable=SC2016 # $1 and $2 expand in the inner shell
check "no branch is reported squash-merged while origin/HEAD is unset" \
  bash -c 'out=$("$1" --repo "$2") && ! grep -q "squash-merged branch" <<<"$out"' _ "$cleanup" "$repo"

# --- merged-ness against origin/HEAD, deletes through branch-drop.sh, BUSY ---
# Each case below builds its own small repo, so one case's state cannot decide another's.
realgit=$(command -v git)
mk() { # mk <name>: a clone with one pushed commit and origin/HEAD; prints its path
  local r="$tmp/$1"
  git init -q --bare "$r.git"
  git clone -q "$r.git" "$r" 2>/dev/null
  echo base >"$r/f" && git -C "$r" add f && git -C "$r" commit -qm base
  git -C "$r" push -q origin main
  git -C "$r" remote set-head origin main >/dev/null 2>&1 || git -C "$r" remote set-head -q origin main
  printf '%s' "$r"
}
commit_to() { # commit_to <dir> <file> <content>
  echo "$3" >"$1/$2" && git -C "$1" add "$2" && git -C "$1" commit -qm "$2 $3"
}
on() { git -C "$1" rev-parse --verify -q "refs/heads/$2"; }
# shellcheck disable=SC2329 # called through check()
at() { [[ $(git -C "$1" rev-parse --verify -q "refs/heads/$2") == "$3" ]]; }
# shellcheck disable=SC2329 # called through check()
gone() { ! git -C "$1" show-ref --verify --quiet "refs/heads/$2"; }
# A git wrapper, first on PATH, for the cases that need git to fail or race.
mkdir -p "$tmp/gw"
cat >"$tmp/gw/git" <<'EOF'
#!/usr/bin/env bash
if [[ -n ${GW_FAIL_REMOVE:-} && " $* " == *" worktree remove "* ]]; then
  echo "wrapper: worktree remove refused" >&2
  exit 1
fi
"$REAL_GIT" "$@"
rc=$?
if [[ $rc == 0 && -n ${GW_MOVE:-} && " $* " == *" worktree remove "* ]]; then
  "$REAL_GIT" -C "$GW_REPO" update-ref "refs/heads/$GW_MOVE" "$GW_TO"
fi
exit $rc
EOF
chmod 755 "$tmp/gw/git"

# T1
r=$(mk t1)
git -C "$r" switch -qc wt-t1 && commit_to "$r" a.txt t1 && git -C "$r" switch -q main
git -C "$r" merge -q --ff-only wt-t1
t1=$(on "$r" wt-t1)
"$cleanup" --repo "$r" --apply >/dev/null 2>&1
check "T1 a branch merged only into unpushed local main is kept at its tip" at "$r" wt-t1 "$t1"

# T2
r=$(mk t2)
git -C "$r" switch -qc wt-t2 && commit_to "$r" a.txt t2 && git -C "$r" switch -q main
git -C "$r" push -q origin wt-t2:main && git -C "$r" fetch -q
check "T2 fixture: local main lacks the tip" bash -c '! git -C "$1" merge-base --is-ancestor wt-t2 main' _ "$r"
"$cleanup" --repo "$r" --apply >/dev/null 2>&1
check "T2 a branch merged on origin is deleted while local main is stale" gone "$r" wt-t2

# T3
r=$(mk t3)
git -C "$r" worktree add -q -b wt-mv "$tmp/t3-wt" main
commit_to "$tmp/t3-wt" a.txt one
t3a=$(on "$r" wt-mv)
git -C "$r" merge -q --ff-only wt-mv && commit_to "$r" b.txt two && git -C "$r" push -q origin main
t3b=$(git -C "$r" rev-parse main)
out=$(GW_MOVE=wt-mv GW_TO="$t3b" GW_REPO="$r" REAL_GIT="$realgit" PATH="$tmp/gw:$PATH" \
  "$cleanup" --repo "$r" --apply 2>&1)
check "T3 fixture: the first tip was merged" git -C "$r" merge-base --is-ancestor "$t3a" origin/main
check "T3 a branch that moved during the run is kept at its new tip, after the orphan pass" at "$r" wt-mv "$t3b"
check "T3 the output says it kept the branch because it moved" grep -q "^KEPT .*branch wt-mv .*is at $t3b, not $t3a" <<<"$out"

# T4
r=$(mk t4)
git -C "$r" worktree add -q -b wt-m4 "$tmp/t4-m" main && commit_to "$tmp/t4-m" a.txt m4
git -C "$r" worktree add -q -b wt-s4 "$tmp/t4-s" main && commit_to "$tmp/t4-s" b.txt s4
git -C "$r" merge -q --ff-only wt-m4 && git -C "$r" merge -q --squash wt-s4 >/dev/null 2>&1 &&
  git -C "$r" commit -qm "squash s4" && git -C "$r" push -q origin main
m4=$(on "$r" wt-m4) s4=$(on "$r" wt-s4)
mkdir -p "$tmp/t4bin"
cp "$cleanup" "$tmp/t4bin/worktree-cleanup.sh"
cat >"$tmp/t4bin/branch-drop.sh" <<'EOF'
#!/usr/bin/env bash
echo "$*" >>"$BD_LOG"
EOF
chmod 755 "$tmp/t4bin/branch-drop.sh"
out=$(BD_LOG="$tmp/t4.log" GW_FAIL_REMOVE=1 REAL_GIT="$realgit" PATH="$tmp/gw:$PATH" \
  "$tmp/t4bin/worktree-cleanup.sh" --repo "$r" --apply 2>&1)
check "T4 fixture: both worktrees were up for removal" bash -c 'grep -q "^MERGED-CLEAN .*t4-m" <<<"$1" && grep -q "^SQUASH-MERGED .*t4-s" <<<"$1"' _ "$out"
check "T4 a failed worktree removal makes no branch-drop call" test ! -s "$tmp/t4.log"
check "T4 merged branch is kept when its worktree stays" at "$r" wt-m4 "$m4"
check "T4 squash-merged branch is kept when its worktree stays" at "$r" wt-s4 "$s4"
check "T4 the output says why" grep -q "^KEPT .*branch wt-s4: its worktree is still there" <<<"$out"

# T5
r=$(mk t5)
git -C "$r" worktree add -q -b wt-t5 "$tmp/t5-a" main && commit_to "$tmp/t5-a" a.txt t5
git -C "$r" merge -q --ff-only wt-t5 && git -C "$r" push -q origin main
git -C "$r" worktree add -q --force "$tmp/t5-b" wt-t5
echo wip >"$tmp/t5-b/wip.txt"
t5=$(on "$r" wt-t5)
"$cleanup" --repo "$r" --apply >/dev/null 2>&1
check "T5 a branch checked out in a second worktree is kept" at "$r" wt-t5 "$t5"
check "T5 the second worktree keeps its file" test -f "$tmp/t5-b/wip.txt"

# T6 and T14 (rebase-merge): a stopped rebase with a rewritten commit leaves a clean, detached
# worktree whose branch is an orphan candidate.
stop_rebase() { # stop_rebase <worktree>
  (cd "$1" && GIT_COMMITTER_DATE='2001-01-01T00:00:00' git rebase -q --force-rebase --exec false HEAD~1 >/dev/null 2>&1) || true
}
gitdir_of() { git -C "$1" rev-parse --absolute-git-dir; }
r=$(mk t6)
git -C "$r" worktree add -q -b wt-t6 "$tmp/t6-wt" main && commit_to "$tmp/t6-wt" a.txt t6
git -C "$r" merge -q --ff-only wt-t6 && git -C "$r" push -q origin main
t6=$(on "$r" wt-t6)
stop_rebase "$tmp/t6-wt"
check "T6 fixture: the worktree is mid-rebase and clean" bash -c '[[ -d $1/rebase-merge && -z $(git -C "$2" status --porcelain) ]]' _ "$(gitdir_of "$tmp/t6-wt")" "$tmp/t6-wt"
out=$("$cleanup" --repo "$r" --apply 2>&1)
check "T6 the rebasing worktree is BUSY" grep -q "^BUSY .*t6-wt" <<<"$out"
check "T6 the branch it is rebasing is kept" at "$r" wt-t6 "$t6"
check "T6 the rebasing worktree stays" test -d "$tmp/t6-wt"

# T7
r=$(mk t7)
git -C "$r" branch keepme main
git -C "$r" symbolic-ref refs/heads/wt-alias refs/heads/keepme
k7=$(on "$r" keepme)
"$cleanup" --repo "$r" --apply >/dev/null 2>&1
check "T7 the target of a symbolic orphan is kept" at "$r" keepme "$k7"
check "T7 the symbolic orphan stays symbolic" bash -c '[[ $(git -C "$1" symbolic-ref refs/heads/wt-alias) == refs/heads/keepme ]]' _ "$r"

# T8
r=$(mk t8)
git -C "$r" branch wt-cfg main
git -C "$r" config branch.wt-cfg.remote origin
git -C "$r" config branch.wt-cfg.merge refs/heads/wt-cfg
git -C "$r" config branch.wt-cfg.extra.merge refs/heads/x
git init -q "$tmp/t8-other"
git -C "$tmp/t8-other" config branch.wt-cfg.remote keepme
(cd "$tmp/t8-other" && "$cleanup" --repo "$r" --apply >/dev/null 2>&1)
check "T8 the merged orphan is deleted" gone "$r" wt-cfg
check "T8 its config section is removed" bash -c '! git -C "$1" config --get branch.wt-cfg.remote && ! git -C "$1" config --get branch.wt-cfg.merge' _ "$r"
check "T8 the section of branch wt-cfg.extra is kept" bash -c '[[ $(git -C "$1" config --get branch.wt-cfg.extra.merge) == refs/heads/x ]]' _ "$r"
check "T8 the run's own directory, another repo, keeps its section" bash -c '[[ $(git -C "$1" config --get branch.wt-cfg.remote) == keepme ]]' _ "$tmp/t8-other"

# T9
r=$(mk t9)
git -C "$r" switch -qc feature
git -C "$r" worktree add -q "$tmp/t9-main" main
m9=$(on "$r" main)
out=$("$cleanup" --repo "$r" --apply 2>&1)
check "T9 a linked worktree on main is MAIN" grep -q "^MAIN .*t9-main" <<<"$out"
check "T9 local main is kept" at "$r" main "$m9"
check "T9 its worktree stays" test -d "$tmp/t9-main"

# T10
r=$(mk t10)
git -C "$r" switch -qc wt-t10a && commit_to "$r" a.txt a && git -C "$r" switch -q main
git -C "$r" merge -q --ff-only wt-t10a # merged into local main only
git -C "$r" switch -qc wt-t10b main~1 2>/dev/null || git -C "$r" switch -qc wt-t10b HEAD~1
commit_to "$r" b.txt b && git -C "$r" switch -q main
git -C "$r" push -q origin wt-t10b:refs/heads/side && git -C "$r" fetch -q
a10=$(on "$r" wt-t10a) b10=$(on "$r" wt-t10b)
git -C "$r" symbolic-ref -d refs/remotes/origin/HEAD # after the last plain fetch, which would recreate it
err=$("$cleanup" --repo "$r" --apply 2>&1 >/dev/null)
check "T10 unset origin/HEAD: a branch merged into local main is kept" at "$r" wt-t10a "$a10"
check "T10 unset origin/HEAD: the other branch is kept" at "$r" wt-t10b "$b10"
check "T10 unset origin/HEAD: one NOTE" bash -c '[[ $(grep -c "^NOTE: origin/HEAD is unset or points at a missing ref" <<<"$1") == 1 ]]' _ "$err"
git -C "$r" symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/gone
err=$("$cleanup" --repo "$r" --apply 2>&1 >/dev/null)
check "T10 dangling origin/HEAD: a branch merged into local main is kept" at "$r" wt-t10a "$a10"
check "T10 dangling origin/HEAD: one NOTE" bash -c '[[ $(grep -c "^NOTE: origin/HEAD is unset or points at a missing ref" <<<"$1") == 1 ]]' _ "$err"
git init -q "$tmp/t10-noremote"
git -C "$tmp/t10-noremote" commit -q --allow-empty -m base
err=$("$cleanup" --repo "$tmp/t10-noremote" 2>&1 >/dev/null)
check "T10 no origin remote: its own NOTE" grep -q "^NOTE: no origin remote; no worktree or branch is removed" <<<"$err"

# T11
r=$(mk t11)
git -C "$r" switch -qc tmp11 && commit_to "$r" a.txt t11 && git -C "$r" switch -q main
git -C "$r" push -q origin tmp11:main && git -C "$r" fetch -q
git -C "$r" worktree add -q --detach "$tmp/t11-det" origin/main
out=$("$cleanup" --repo "$r" --apply 2>&1)
check "T11 a detached worktree at origin/HEAD is FRESH" grep -q "^FRESH .*t11-det" <<<"$out"
check "T11 it stays" test -d "$tmp/t11-det"

# T12
r=$(mk t12)
git -C "$r" branch wt-t12 main
git -C "$r" config branch.wt-t12.description d
: >"$r/.git/config.lock"
set +e
"$cleanup" --repo "$r" --apply >"$tmp/t12.out" 2>"$tmp/t12.err"
rc=$?
set -e
rm -f "$r/.git/config.lock"
check "T12 the branch is deleted under a config lock" gone "$r" wt-t12
check "T12 the run exits 0" test "$rc" == 0
check "T12 the delete is reported as REMOVED" grep -q "^REMOVED  orphan merged branch wt-t12 " "$tmp/t12.out"
check "T12 a NOTE says the section is left" grep -q "^branch-drop: NOTE: deleted wt-t12; its config section branch.wt-t12 is left" "$tmp/t12.err"
check "T12 the section stays" test "$(git -C "$r" config branch.wt-t12.description)" == d

# T13
r=$(mk t13)
git -C "$r" branch wt-t13 main
mkdir -p "$tmp/t13bin" && cp "$cleanup" "$tmp/t13bin/worktree-cleanup.sh"
err=$("$tmp/t13bin/worktree-cleanup.sh" --repo "$r" --apply 2>&1 >/dev/null)
check "T13 without branch-drop.sh the branch is kept" on "$r" wt-t13
check "T13 the output says branch-drop.sh is missing" grep -q "^KEPT .*branch wt-t13 .*branch-drop.sh not found" <<<"$err"

# T14
r=$(mk t14)
git -C "$r" switch -qc side && commit_to "$r" f side && git -C "$r" switch -q main
busy_wt() { # busy_wt <branch>: a worktree on a new branch with one commit to f
  git -C "$r" worktree add -q -b "$1" "$tmp/t14-$1" main
  commit_to "$tmp/t14-$1" f "$1"
}
busy_wt wt-rm  # rebase-merge
busy_wt wt-ra  # rebase-apply
busy_wt wt-bi  # bisect
busy_wt wt-mg  # merge
busy_wt wt-cp  # cherry-pick
busy_wt wt-sqn # sequencer
busy_wt wt-rv  # revert
commit_to "$tmp/t14-wt-rv" f wt-rv-2
w() { printf '%s' "$tmp/t14-$1"; }
stop_rebase "$(w wt-rm)"
(cd "$(w wt-ra)" && git rebase --apply side >/dev/null 2>&1) || true
(cd "$(w wt-bi)" && git bisect start >/dev/null 2>&1) || true
(cd "$(w wt-mg)" && git merge side >/dev/null 2>&1) || true
(cd "$(w wt-cp)" && git cherry-pick side >/dev/null 2>&1) || true
(cd "$(w wt-rv)" && git revert --no-edit HEAD~1 >/dev/null 2>&1) || true
# Two picks; the first conflicts. Committing the resolution leaves only sequencer/.
git -C "$r" switch -qc pick2 side && commit_to "$r" g pick2 && git -C "$r" switch -q main
(cd "$(w wt-sqn)" && git cherry-pick side pick2 >/dev/null 2>&1) || true
(cd "$(w wt-sqn)" && echo resolved >f && git add f && git commit -qm resolved) || true
git -C "$r" worktree add -q -b wt-bk "$tmp/t14-wt-bk" main
check "T14 fixture: each worktree holds its marker" bash -c '
  [[ -d $(git -C "$1" rev-parse --absolute-git-dir)/rebase-merge ]] &&
  [[ -d $(git -C "$2" rev-parse --absolute-git-dir)/rebase-apply ]] &&
  [[ -f $(git -C "$3" rev-parse --absolute-git-dir)/BISECT_START ]] &&
  [[ -f $(git -C "$4" rev-parse --absolute-git-dir)/MERGE_HEAD ]] &&
  [[ -f $(git -C "$5" rev-parse --absolute-git-dir)/CHERRY_PICK_HEAD ]] &&
  [[ -f $(git -C "$6" rev-parse --absolute-git-dir)/REVERT_HEAD ]] &&
  gd=$(git -C "$7" rev-parse --absolute-git-dir) && [[ -d $gd/sequencer && ! -e $gd/CHERRY_PICK_HEAD ]] &&
  [[ -z $(git -C "$7" status --porcelain) ]]' _ "$(w wt-rm)" "$(w wt-ra)" "$(w wt-bi)" "$(w wt-mg)" "$(w wt-cp)" "$(w wt-rv)" "$(w wt-sqn)"
before14=$(git -C "$r" for-each-ref --format='%(refname) %(objectname)' refs/heads)
echo "gitdir: $tmp/nonexistent" >"$tmp/t14-wt-bk/.git"
out=$("$cleanup" --repo "$r" --apply 2>&1)
for b in wt-rm wt-ra wt-bi wt-mg wt-cp wt-rv wt-sqn wt-bk; do
  check "T14 $b is BUSY" grep -q "^BUSY .*t14-$b " <<<"$out"
  check "T14 $b keeps its worktree" test -e "$tmp/t14-$b"
done
check "T14 every branch is kept at its tip" test "$before14" == "$(git -C "$r" for-each-ref --format='%(refname) %(objectname)' refs/heads)"
check "T14 the stopped sequence keeps its todo" test -f "$(git -C "$(w wt-sqn)" rev-parse --absolute-git-dir)/sequencer/todo"

# T15 and T16: a live upstream that lacks the tip.
r=$(mk t15)
git -C "$r" switch -qc wt-t15 && commit_to "$r" a.txt one && git -C "$r" push -qu origin wt-t15
commit_to "$r" a.txt two && git -C "$r" switch -q main
git -C "$r" push -q origin wt-t15:main && git -C "$r" fetch -q
t15=$(on "$r" wt-t15)
git -C "$r" switch -qc wt-t16 && commit_to "$r" c.txt one && git -C "$r" push -qu origin wt-t16
commit_to "$r" c.txt two && git -C "$r" switch -q main && git -C "$r" merge -q --ff-only origin/main
git -C "$r" merge -q --squash wt-t16 >/dev/null 2>&1 && git -C "$r" commit -qm "squash t16" && git -C "$r" push -q origin main
dry=$("$cleanup" --repo "$r" 2>&1)
check "T15 dry run: no removal line for a merged branch whose upstream lacks the tip" bash -c '! grep -q "would remove .*branch wt-t15 " <<<"$1" && grep -q "^KEPT .*branch wt-t15 .*its upstream refs/remotes/origin/wt-t15 lacks the tip" <<<"$1"' _ "$dry"
"$cleanup" --repo "$r" --apply >/dev/null 2>&1
check "T15 apply: that branch is kept at its tip" at "$r" wt-t15 "$t15"
check "T16 a squash-merged branch whose upstream lacks the tip is deleted, as before" gone "$r" wt-t16

# T17
r=$(mk t17)
git -C "$r" worktree add -q -b wt-ur "$tmp/t17-wt" main && commit_to "$tmp/t17-wt" a.txt ur
git -C "$r" merge -q --ff-only wt-ur && git -C "$r" push -q origin main
git -C "$r" branch wt-other main
ur=$(on "$r" wt-ur) ot=$(on "$r" wt-other)
stop_rebase "$tmp/t17-wt"
echo "gitdir: $tmp/nonexistent" >"$tmp/t17-wt/.git"
out=$("$cleanup" --repo "$r" --apply 2>&1)
check "T17 the unreadable worktree is BUSY" grep -q "^BUSY .*t17-wt" <<<"$out"
check "T17 the branch it was rebasing is kept" at "$r" wt-ur "$ur"
check "T17 another merged branch is kept in that run" at "$r" wt-other "$ot"
check "T17 one NOTE names the unreadable worktree" bash -c '[[ $(grep -c "^NOTE: worktree .*t17-wt is unreadable; no branch is deleted this run" <<<"$1") == 1 ]]' _ "$out"

# T18
r=$(mk t18)
git -C "$r" switch -qc wt-low && commit_to "$r" l.txt low
git -C "$r" switch -qc wt-top && commit_to "$r" t.txt top
git -C "$r" switch -q main
git -C "$r" push -q origin wt-low:main && git -C "$r" fetch -q
low18=$(on "$r" wt-low)
git -C "$r" worktree add -q "$tmp/t18-wt" wt-top
(cd "$tmp/t18-wt" && git rebase -q --update-refs --force-rebase --exec false HEAD~2 >/dev/null 2>&1) || true
check "T18 fixture: the stopped rebase will update wt-low" grep -qxF refs/heads/wt-low "$(git -C "$tmp/t18-wt" rev-parse --absolute-git-dir)/rebase-merge/update-refs"
"$cleanup" --repo "$r" --apply >/dev/null 2>&1
check "T18 a merged orphan that a stopped rebase --update-refs will move is kept" at "$r" wt-low "$low18"

# T19: the second `worktree list` call is the pre-pass; the first finds the primary worktree.
r=$(mk t19)
git -C "$r" branch wt-t19 main
mkdir -p "$tmp/t19bin"
cat >"$tmp/t19bin/git" <<'EOF'
#!/usr/bin/env bash
if [[ " $* " == *" worktree list "* ]]; then
  n=$(($(cat "$GW_COUNT" 2>/dev/null || echo 0) + 1))
  echo "$n" >"$GW_COUNT"
  [[ $n == 2 ]] && exit 1
fi
exec "$REAL_GIT" "$@"
EOF
chmod 755 "$tmp/t19bin/git"
out=$(GW_COUNT="$tmp/t19.count" REAL_GIT="$realgit" PATH="$tmp/t19bin:$PATH" "$cleanup" --repo "$r" --apply 2>&1)
check "T19 fixture: the pre-pass listing failed" grep -q "^NOTE: git worktree list failed; no branch is deleted this run" <<<"$out"
check "T19 a failed pre-pass listing keeps every branch" at "$r" wt-t19 "$(git -C "$r" rev-parse main)"
check "T19 the output says why" grep -q "^KEPT .*branch wt-t19 .*: git worktree list failed" <<<"$out"

# T20: the stub adds more text than a pipe can hold, so git still writes when a reader stops early.
# A short list fits in the pipe, and the fault then shows only on some runs.
r=$(mk t20)
git -C "$r" worktree add -q -b wt-t20 "$tmp/t20-wt" main
mkdir -p "$tmp/t20bin"
cat >"$tmp/t20bin/git" <<'EOF'
#!/usr/bin/env bash
if [[ " $* " == *" worktree list --porcelain "* ]]; then
  list=$("$REAL_GIT" "$@") || exit
  echo padded >>"$PAD_LOG"
  printf '%s\npadding %200000s\n\n' "$list" x
  exit
fi
exec "$REAL_GIT" "$@"
EOF
chmod 755 "$tmp/t20bin/git"
rc=0
out=$(PAD_LOG="$tmp/t20.log" REAL_GIT="$realgit" PATH="$tmp/t20bin:$PATH" "$cleanup" --repo "$r" 2>&1) || rc=$?
check "T20 fixture: the stub sends the long list" test -s "$tmp/t20.log"
check "T20 a long worktree list does not end the script: exit 0" test "$rc" = 0
check "T20 the scan reaches the second worktree" grep -q "t20-wt" <<<"$out"

# The --gh cases need a gh stub, a trunk default branch and a github.com origin URL, so they build
# their own fixture.
bash "$here/worktree-cleanup-gh-selfcheck.sh" || fail=1

exit "$fail"
