#!/usr/bin/env bash
# Test for commit-push.sh. Each case builds a bare remote and a clone in a temp
# folder, with git's global and system config turned off, and runs a copy of the
# script beside a stub skill-removal hint. Each case runs under every bash below.
#
# Usage: test-commit-push.sh [<case name>...]
# Environment:
#   COMMIT_PUSH_BASHES  bash binaries to run the script with
#                       (default: /bin/bash and /opt/homebrew/bin/bash, if present)
#   KEEP_TEST_TMP=1     keep the temp folder and print its path
# Exit: 0 every selected case passed, 1 a case failed, 2 the test could not start.
set -euo pipefail
exec </dev/null

self_dir=$(cd -P -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd -P)
SCRIPT=$self_dir/../commit-push.sh
[ -f "$SCRIPT" ] || SCRIPT=$self_dir/../executable_commit-push.sh
[ -f "$SCRIPT" ] || {
  echo "test-commit-push: commit-push.sh not found beside $self_dir" >&2
  exit 2
}
REAL_GIT=$(command -v git)
export REAL_GIT
for t in jq timeout; do
  command -v "$t" >/dev/null || {
    echo "test-commit-push: $t is not on PATH" >&2
    exit 2
  }
done
REAL_TIMEOUT=$(command -v timeout)
export REAL_TIMEOUT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
unset GIT_DIR GIT_WORK_TREE GIT_INDEX_FILE

bashes=()
if [ -n "${COMMIT_PUSH_BASHES:-}" ]; then
  read -r -a bashes <<<"$COMMIT_PUSH_BASHES"
else
  for b in /bin/bash /opt/homebrew/bin/bash; do
    [ -x "$b" ] && bashes+=("$b")
  done
fi
[ ${#bashes[@]} -gt 0 ] || {
  echo "test-commit-push: no bash to run" >&2
  exit 2
}

ROOT=$(mktemp -d "${TMPDIR:-/tmp}/test-commit-push.XXXXXX")
cleanup() {
  chmod -R u+w "$ROOT" 2>/dev/null || true
  if [ "${KEEP_TEST_TMP:-}" = 1 ]; then
    echo "kept $ROOT"
  else
    rm -rf -- "$ROOT"
  fi
}
trap cleanup EXIT

pass=0
fail=0
ok() { pass=$((pass + 1)); }
bad() {
  fail=$((fail + 1))
  printf '  FAIL %s [%s]: %s\n' "$CASE" "$RUN_BASH" "$*"
  printf '  --- output ---\n%s\n  ---\n' "$OUT" | sed 's/^/    /'
}
eq() { if [ "$1" = "$2" ]; then ok; else bad "$3: got '$1', want '$2'"; fi; }
has() { case $OUT in *"$1"*) ok ;; *) bad "output lacks: $1" ;; esac; }
lacks() { case $OUT in *"$1"*) bad "output holds: $1" ;; *) ok ;; esac; }

# A fresh remote and clone: files a, b, c, keep/k on master, pushed.
setup() {
  T=$ROOT/$CASE-$(basename "$RUN_BASH")-$RANDOM
  mkdir -p "$T/bin" "$T/stub" "$T/hooks"
  W=$T/w
  git init -q --bare -b master "$T/remote.git"
  git init -q -b master "$W"
  git -C "$W" config user.name test
  git -C "$W" config user.email test@example.invalid
  git -C "$W" remote add origin "$T/remote.git"
  git -C "$W" config branch.master.remote origin
  git -C "$W" config branch.master.merge refs/heads/master
  mkdir -p "$W/keep"
  printf 'a\n' >"$W/a"
  printf 'b\n' >"$W/b"
  printf 'c\n' >"$W/c"
  printf 'k\n' >"$W/keep/k"
  git -C "$W" add -A
  git -C "$W" commit -qm init
  git -C "$W" push -q origin master 2>/dev/null
  git -C "$W" config core.hooksPath "$T/hooks"
  printf '#!/bin/bash\nexit 0\n' >"$T/hooks/pre-commit"
  chmod +x "$T/hooks/pre-commit"
  cp "$SCRIPT" "$T/bin/commit-push.sh"
  # The stub hint records its call and runs $T/hint-action if that exists.
  cat >"$T/bin/skill-removal-hint.sh" <<'EOF'
printf 'HINT %s\n' "$*"
if [ -f "$T/hint-action" ]; then bash "$T/hint-action"; fi
EOF
  # A git that counts commit-tree calls and can run an action after the first
  # update-index on the shared index.
  cat >"$T/stub/git" <<'EOF'
#!/bin/bash
case " $* " in *" commit-tree "*) echo x >>"$T/commit-tree.calls" ;; esac
if [ -f "$T/push-url" ]; then
  case " $* " in *" remote get-url --push $(cat "$T/push-name") "*) exec cat "$T/push-url" ;; esac
fi
case " $* " in
*" update-ref -m commit-push: "*)
  if [ -f "$T/before-update-ref" ]; then bash "$T/before-update-ref"; fi
  ;;
esac
case " $* " in
*" update-index "*)
  if [ -z "${GIT_INDEX_FILE:-}" ] && [ -f "$T/after-update-index" ] && [ ! -e "$T/after.done" ]; then
    "$REAL_GIT" "$@"
    rc=$?
    touch "$T/after.done"
    bash "$T/after-update-index"
    exit "$rc"
  fi
  ;;
esac
exec "$REAL_GIT" "$@"
EOF
  chmod +x "$T/stub/git"
  export T
}

run() {
  OUT=$(PATH="$T/stub:$PATH" "$RUN_BASH" "$T/bin/commit-push.sh" --source "$W" "$@" 2>&1) && RC=0 || RC=$?
}
tip() { git -C "$W" rev-parse "${1:-refs/heads/master}"; }
count() { if [ -f "$1" ]; then wc -l <"$1" | tr -d ' '; else echo 0; fi; }
rtip() { git -C "$T/remote.git" rev-parse "${1:-refs/heads/master}" 2>/dev/null || echo none; }
files_in() { git -C "$W" diff-tree --no-commit-id --name-only -r --no-renames "$1" | sort | tr '\n' ' '; }
staged() { git -C "$W" diff --cached --name-only | tr '\n' ' '; }
hook() {
  git -C "$W" config core.hooksPath "$T/hooks"
  printf '#!/bin/bash\n%s\n' "$1" >"$T/hooks/pre-commit"
  chmod +x "$T/hooks/pre-commit"
}

case_only_named() {
  setup
  printf 'a2\n' >"$W/a"
  printf 'b2\n' >"$W/b"
  git -C "$W" add b
  printf 'c2\n' >"$W/c"
  hook "git diff --cached --name-only >'$T/hook.saw'"
  local before
  before=$(tip)
  run -m "change a" -- a
  eq "$RC" 0 exit
  eq "$(files_in "$(tip)")" "a " "files in the commit"
  eq "$(git -C "$W" rev-parse "$(tip)^")" "$before" parent
  eq "$(rtip)" "$(tip)" "remote tip"
  eq "$(staged)" "b " "still staged"
  eq "$(git -C "$W" diff --name-only | tr '\n' ' ')" "c " "unstaged edit"
  eq "$(cat "$T/hook.saw")" "a" "what the pre-commit hook saw"
  eq "$(git -C "$W" ls-files -s a | awk '{ print $2 }')" "$(git -C "$W" rev-parse "$(tip):a")" "index entry of a"
  has "HINT --source $(git -C "$W" rev-parse --show-toplevel) $(tip)"
  has "pushed "
}

case_delete_and_add() {
  setup
  git -C "$W" rm -q --cached c && rm "$W/c"
  git -C "$W" reset -q -- c
  printf 'n\n' >"$W/x[1]"
  printf 'n\n' >"$W/x1"
  run -m "delete c, add x[1]" -- c 'x[1]'
  eq "$RC" 0 exit
  eq "$(files_in "$(tip)")" "c x[1] " "files in the commit"
  eq "$(git -C "$W" ls-files -s -- ':(literal)x[1]' | awk '{ print $2 }')" "$(git -C "$W" rev-parse "$(tip):x[1]")" "index entry of the new file"
  eq "$(git -C "$W" ls-files -- c)" "" "c gone from the index"
}

case_refused_paths() {
  setup
  printf 'k2\n' >"$W/keep/k"
  local before
  before=$(tip)
  for arg in keep . "$T/elsewhere" ./a a/ "" ../w/a; do
    run -m m -- "$arg"
    eq "$RC" 3 "exit for '$arg'"
  done
  eq "$(tip)" "$before" "branch"
  eq "$(staged)" "" "shared index"
}

case_file_to_folder() {
  setup
  rm "$W/a"
  mkdir "$W/a"
  printf 'ab\n' >"$W/a/b"
  run -m m -- a/b
  eq "$RC" 3 exit
  has "unnamed paths: 'a'"
  eq "$(rtip)" "$(tip)" "remote"
}

case_no_match() {
  setup
  run -m m -- nosuchfile
  eq "$RC" 3 exit
}

case_nothing() {
  setup
  run -m m -- a
  eq "$RC" 4 exit
}

case_usage() {
  setup
  printf 'a2\n' >"$W/a"
  local m
  for m in $'two\nlines' 'with Claude Code' 'x Co-Authored-By: claude y' 'Generated with Claude' $'robot \xf0\x9f\xa4\x96'; do
    run -m "$m" -- a
    eq "$RC" 2 "exit for message '$m'"
  done
  run -- a
  eq "$RC" 2 "exit without -m"
  git -C "$W" checkout -q --detach
  run -m m -- a
  eq "$RC" 2 "exit on a detached HEAD"
}

case_hook_fails() {
  setup
  printf 'a2\n' >"$W/a"
  hook 'exit 1'
  local before
  before=$(tip)
  run -m m -- a
  eq "$RC" 5 exit
  eq "$(tip)" "$before" branch
}

case_hook_changes_tree() {
  setup
  printf 'a2\n' >"$W/a"
  hook 'git add c >/dev/null 2>&1; printf x >>c; git add c'
  local before
  before=$(tip)
  run -m m -- a
  eq "$RC" 5 exit
  has "changed the staged tree"
  eq "$(tip)" "$before" branch
}

sign_setup() {
  git -C "$W" config commit.gpgsign true
  git -C "$W" config gpg.format ssh
  git -C "$W" config user.signingkey "ssh-ed25519 AAAAtest"
  git -C "$W" config gpg.ssh.program "$T/signer"
  printf '#!/bin/bash\necho x >>"%s/signer.calls"\n%s\necho "error: 1Password: agent returned an error" >&2\nexit 1\n' "$T" "$1" >"$T/signer"
  chmod +x "$T/signer"
}

case_sign_retry() {
  setup
  printf 'a2\n' >"$W/a"
  sign_setup ':'
  run -m m -- a
  eq "$RC" 0 exit
  has "retrying once unsigned"
  eq "$(count "$T/signer.calls")" 1 "signer calls"
  eq "$(rtip)" "$(tip)" remote
}

case_sign_retry_fails() {
  setup
  printf 'a2\n' >"$W/a"
  sign_setup "chmod -R a-w '$W/.git/objects'"
  local before
  before=$(tip)
  run -m m -- a
  chmod -R u+w "$W/.git/objects"
  eq "$RC" 5 exit
  eq "$(printf '%s\n' "$OUT" | tail -n 1)" "commit-push: the unsigned retry failed too; this run did not move the branch" "last line"
  eq "$(count "$T/signer.calls")" 1 "signer calls"
  eq "$(tip)" "$before" branch
  eq "$(rtip)" "$before" remote
}

case_branch_moves() {
  setup
  printf 'a2\n' >"$W/a"
  hook 'unset GIT_INDEX_FILE
o=$("$REAL_GIT" commit-tree HEAD^{tree} -p HEAD -m other) && "$REAL_GIT" update-ref refs/heads/master "$o"'
  run -m m -- a
  eq "$RC" 6 exit
  eq "$(git -C "$W" log -1 --format=%s)" other "branch keeps the other commit"
  eq "$(count "$T/commit-tree.calls")" 0 "commit-tree calls"
  eq "$(rtip)" "$(git -C "$W" rev-parse HEAD^)" remote
}

case_moved_before_swap() {
  setup
  printf 'a2\n' >"$W/a"
  printf 'cd "%s" && o=$("$REAL_GIT" commit-tree HEAD^{tree} -p HEAD -m other) && "$REAL_GIT" update-ref refs/heads/master "$o"\n' "$W" >"$T/before-update-ref"
  run -m m -- a
  eq "$RC" 6 exit
  eq "$(git -C "$W" log -1 --format=%s)" other "branch keeps the other commit"
  eq "$(rtip)" "$(git -C "$W" rev-parse HEAD^)" remote
}

case_hook_missing() {
  setup
  printf 'a2\n' >"$W/a"
  rm "$T/hooks/pre-commit"
  local before
  before=$(tip)
  run -m m -- a
  eq "$RC" 5 exit
  eq "$(tip)" "$before" branch
}

case_merge_in_progress() {
  setup
  printf 'a2\n' >"$W/a"
  git -C "$W" rev-parse HEAD >"$W/.git/MERGE_HEAD"
  local before
  before=$(tip)
  run -m m -- a
  eq "$RC" 6 exit
  has "MERGE_HEAD"
  eq "$(tip)" "$before" branch
}

case_op_folders() {
  setup
  printf 'a2\n' >"$W/a"
  local before d
  before=$(tip)
  for d in rebase-apply sequencer; do
    mkdir "$W/.git/$d"
    run -m m -- a
    eq "$RC" 6 "exit with $d"
    has "($d)"
    rmdir "$W/.git/$d"
  done
  eq "$(tip)" "$before" branch
}

case_merge_during_signing() {
  setup
  printf 'a2\n' >"$W/a"
  sign_setup "\"\$REAL_GIT\" -C '$W' rev-parse HEAD >'$W/.git/MERGE_HEAD'"
  local before
  before=$(tip)
  run -m m -- a
  eq "$RC" 6 exit
  has "MERGE_HEAD"
  eq "$(tip)" "$before" branch
}

case_push_no_answer() {
  setup
  git -C "$W" remote set-url origin "$T/missing.git"
  printf 'a2\n' >"$W/a"
  run -m m -- a
  eq "$RC" 1 exit
  has "printed 0 results"
}

case_ref_locked() {
  setup
  printf 'a2\n' >"$W/a"
  printf 'touch "%s/.git/refs/heads/master.lock"\n' "$W" >"$T/before-update-ref"
  local before
  before=$(tip)
  run -m m -- a
  rm -f "$W/.git/refs/heads/master.lock"
  eq "$RC" 5 exit
  has "could not write"
  eq "$(tip)" "$before" branch
}

case_bad_gpgsign() {
  setup
  printf 'a2\n' >"$W/a"
  git -C "$W" config commit.gpgsign maybe
  local before
  before=$(tip)
  run -m m -- a
  eq "$RC" 5 exit
  eq "$(count "$T/commit-tree.calls")" 0 "commit-tree calls"
  eq "$(tip)" "$before" branch
}

case_two_push_urls() {
  setup
  git init -q --bare -b master "$T/remote2.git"
  git -C "$T/remote2.git" fetch -q "$T/remote.git" master:master
  git -C "$W" remote set-url --add --push origin "$T/remote.git"
  git -C "$W" remote set-url --add --push origin "$T/remote2.git"
  printf 'a2\n' >"$W/a"
  run -m m -- a
  eq "$RC" 1 exit
  has "2 results"
  eq "$(git -C "$T/remote2.git" rev-parse master)" "$(tip)" "second remote"
}

case_later_commit_not_pushed() {
  setup
  printf 'a2\n' >"$W/a"
  printf 'cd "%s" && printf c3 >c && git add c && git commit -qm later\n' "$W" >"$T/hint-action"
  run -m mine -- a
  eq "$RC" 0 exit
  eq "$(git -C "$W" log -1 --format=%s)" later "local tip"
  eq "$(git -C "$T/remote.git" log -1 --format=%s master)" mine "remote tip"
}

case_pushed_first() {
  setup
  printf 'a2\n' >"$W/a"
  printf 'cd "%s" && git push -q origin master 2>/dev/null\n' "$W" >"$T/hint-action"
  run -m m -- a
  eq "$RC" 0 exit
  has "the push sent no commits"
}

case_push_refused() {
  setup
  git clone -q "$T/remote.git" "$T/other" 2>/dev/null
  git -C "$T/other" config user.name o
  git -C "$T/other" config user.email o@example.invalid
  printf 'o\n' >"$T/other/o"
  git -C "$T/other" add o
  git -C "$T/other" commit -qm other
  git -C "$T/other" push -q origin master 2>/dev/null
  local remote_before
  remote_before=$(rtip)
  printf 'a2\n' >"$W/a"
  run -m m -- a
  eq "$RC" 1 exit
  has "$(tip)"
  has "Do not run this script again"
  eq "$(rtip)" "$remote_before" remote
}

case_foreign_below() {
  setup
  printf 'b2\n' >"$W/b"
  git -C "$W" commit -qm foreign -- b
  printf 'a2\n' >"$W/a"
  run -m mine -- a
  eq "$RC" 0 exit
  has "foreign [not this run]"
  case $OUT in *"mine [not this run]"*) bad "own commit marked" ;; *) ok ;; esac
}

case_expect_tip() {
  setup
  printf 'a2\n' >"$W/a"
  local before
  before=$(tip)
  run --expect-tip "$before" -m mine -- a
  eq "$RC" 0 exit
  eq "$(git -C "$W" rev-parse "$(tip)^")" "$before" parent
  eq "$(rtip)" "$(tip)" "remote tip"
}

case_expect_tip_local_moved() {
  setup
  local expected
  expected=$(tip)
  printf 'b2\n' >"$W/b"
  git -C "$W" commit -qm foreign -- b
  local foreign
  foreign=$(tip)
  printf 'a2\n' >"$W/a"
  run --expect-tip "$expected" -m mine -- a
  eq "$RC" 6 exit
  has "not at the expected tip"
  eq "$(tip)" "$foreign" branch
  eq "$(count "$T/commit-tree.calls")" 0 "commit-tree calls"
  eq "$(rtip)" "$expected" remote
}

# If the push omits the lease, it fast-forwards the remote branch and restores the removed
# commit. If another session fetches after the rewind, the tracking ref moves too, so the lease
# must name the expected commit to refuse this push.
case_expect_tip_remote_rewound() {
  setup
  printf 'b2\n' >"$W/b"
  git -C "$W" commit -qm second -- b
  git -C "$W" push -q origin master 2>/dev/null
  local second first
  second=$(tip)
  first=$(tip "$second^")
  git -C "$T/remote.git" update-ref refs/heads/master "$first"
  git -C "$W" update-ref refs/remotes/origin/master "$first"
  printf 'a2\n' >"$W/a"
  run --expect-tip "$second" -m mine -- a
  eq "$RC" 1 exit
  has "Do not run this script again"
  eq "$(rtip)" "$first" remote
}

case_expect_tip_usage() {
  setup
  printf 'a2\n' >"$W/a"
  local before
  before=$(tip)
  run --expect-tip nosuchcommit -m m -- a
  eq "$RC" 2 "exit for an unknown commit"
  has "names no commit"
  run --expect-tip
  eq "$RC" 2 "exit without a value"
  eq "$(tip)" "$before" branch
}

case_expect_branch() {
  setup
  printf 'a2\n' >"$W/a"
  local before
  before=$(tip)
  run --expect-branch master --expect-tip "$before" -m mine -- a
  eq "$RC" 0 exit
  eq "$(git -C "$W" rev-parse "$(tip)^")" "$before" parent
  eq "$(rtip)" "$(tip)" "remote tip"
}

# Another session switched to a branch at the same commit, on both sides, so only the name differs.
case_expect_branch_switched() {
  setup
  local before
  before=$(tip)
  git -C "$W" push -q origin master:refs/heads/other 2>/dev/null
  git -C "$W" checkout -q -b other
  git -C "$W" config branch.other.remote origin
  git -C "$W" config branch.other.merge refs/heads/other
  printf 'a2\n' >"$W/a"
  # mktemp makes the script's first write, its private folder in the git dir.
  printf '#!/bin/bash\necho x >>"$T/mktemp.calls"\nexec /usr/bin/mktemp "$@"\n' >"$T/stub/mktemp"
  chmod +x "$T/stub/mktemp"
  run --expect-branch master --expect-tip "$before" -m mine -- a
  eq "$RC" 6 exit
  has "not the expected branch master"
  eq "$(count "$T/mktemp.calls")" 0 "mktemp calls"
  eq "$(tip)" "$before" master
  eq "$(tip refs/heads/other)" "$before" other
  eq "$(count "$T/commit-tree.calls")" 0 "commit-tree calls"
  eq "$(rtip)" "$before" "remote master"
  eq "$(rtip refs/heads/other)" "$before" "remote other"
}

case_expect_branch_usage() {
  setup
  printf 'a2\n' >"$W/a"
  local before
  before=$(tip)
  run --expect-branch "" -m m -- a
  eq "$RC" 2 "exit for an empty name"
  has "--expect-branch needs a branch name"
  run --expect-branch
  eq "$RC" 2 "exit without a value"
  eq "$(tip)" "$before" branch
}

case_feature_first_push() {
  setup
  git -C "$W" checkout -q -b feature
  git -C "$W" config branch.feature.remote origin
  git -C "$W" config branch.feature.merge refs/heads/master
  printf 'b2\n' >"$W/b"
  git -C "$W" commit -qm foreign -- b
  printf 'a2\n' >"$W/a"
  local master_before
  master_before=$(rtip)
  run -m mine -- a
  eq "$RC" 0 exit
  eq "$(rtip refs/heads/feature)" "$(tip refs/heads/feature)" "remote feature"
  eq "$(rtip)" "$master_before" "remote master"
  local created estimate
  created=$(printf '%s\n' "$OUT" | grep -n '^commit-push: created feature' | cut -d: -f1)
  estimate=$(printf '%s\n' "$OUT" | grep -n 'estimated from local remote-tracking refs' | cut -d: -f1)
  if [ -n "$created" ] && [ -n "$estimate" ] && [ "$created" -lt "$estimate" ]; then ok; else bad "created line must come before the estimate label"; fi
  has "foreign [not this run]"
  has "  $(git -C "$W" rev-parse --short HEAD) mine"
}

case_shared_staging_kept() {
  setup
  printf 'a2\n' >"$W/a"
  hook "unset GIT_INDEX_FILE; printf 'a3\n' >a; git add a; printf 'a2\n' >a"
  run -m m -- a
  eq "$RC" 8 exit
  eq "$(git -C "$W" show :a)" a3 "staged version kept"
  eq "$(git -C "$T/remote.git" show master:a)" a2 "pushed version"
  has "index entry of a left as it was"
  has "inspect: git -C"
}

case_index_locked() {
  setup
  printf 'a2\n' >"$W/a"
  hook "touch '$W/.git/index.lock'"
  run -m m -- a
  rm -f "$W/.git/index.lock"
  eq "$RC" 8 exit
  eq "$(rtip)" "$(tip)" remote
  has "index entry of a left as it was"
}

case_revert_after_first_entry() {
  setup
  printf 'a2\n' >"$W/a"
  printf 'b2\n' >"$W/b"
  cat >"$T/after-update-index" <<EOF
cd "$W" && unset GIT_INDEX_FILE
t=\$("$REAL_GIT" rev-parse HEAD)
printf 'b\n' >"$T/b.orig"
blob=\$("$REAL_GIT" hash-object -w "$T/b.orig")
GIT_INDEX_FILE="$T/rev.idx" "$REAL_GIT" read-tree "\$t"
GIT_INDEX_FILE="$T/rev.idx" "$REAL_GIT" update-index --cacheinfo 100644 "\$blob" b
tree=\$(GIT_INDEX_FILE="$T/rev.idx" "$REAL_GIT" write-tree)
o=\$("$REAL_GIT" commit-tree "\$tree" -p "\$t" -m revert)
"$REAL_GIT" update-ref refs/heads/master "\$o" "\$t"
EOF
  run -m mine -- a b
  eq "$RC" 8 exit
  local mine
  mine=$(git -C "$T/remote.git" rev-parse master)
  eq "$(git -C "$T/remote.git" log -1 --format=%s master)" mine "remote tip"
  eq "$(git -C "$W" log -1 --format=%s)" revert "local tip"
  eq "$(git -C "$W" ls-files -s a | awk '{ print $2 }')" "$(git -C "$W" rev-parse "$mine:a")" "entry of a"
  eq "$(git -C "$W" show :b)" b "entry of b"
  has "index entry of b left as it was: master moved past"
}

# A clone whose tip holds validate.yaml, a stub git that names a GitHub push URL while the pushes go
# to $T/remote.git, and a stub gh. The stub gh answers from $T/runs.json as `gh run list` does: it keeps the runs of the
# commit and the branch, newest first, cuts the list at --limit and applies --jq.
setup_ci() {
  setup
  mkdir -p "$W/.github/workflows"
  printf 'name: validate\n' >"$W/.github/workflows/validate.yaml"
  git -C "$W" add .github
  git -C "$W" commit -qm ci
  git -C "$W" push -q origin master 2>/dev/null
  printf '%s\n' "${1:-https://github.com/o/r.git}" >"$T/push-url"
  echo origin >"$T/push-name"
  OLD=$(tip)
  printf '[]' >"$T/runs.json"
  cat >"$T/stub/gh" <<'EOF'
#!/bin/bash
printf '%s\n' "$*" >>"$T/gh.calls"
if [ -e "$T/gh.sleep" ]; then sleep 30; fi
if [ -e "$T/gh.fail" ]; then exit 1; fi
commit="" branch="" limit=20 filter=.
while [ $# -gt 0 ]; do
  case $1 in
  --commit) commit=$2 ;;
  --branch) branch=$2 ;;
  --limit) limit=$2 ;;
  --jq) filter=$2 ;;
  esac
  shift
done
jq -r --arg c "$commit" --arg b "$branch" --argjson n "$limit" \
  "[.[] | select(.headSha == \$c and .headBranch == \$b)] | .[:\$n] | $filter" "$T/runs.json"
EOF
  # Keep the check of the 15-second argument, but do not let a stalled case take that long.
  cat >"$T/stub/timeout" <<'EOF'
#!/bin/bash
[ "$1 $2 $3" = "-k 5 15" ] || exit 99
shift 3
exec "$REAL_TIMEOUT" -k 1 "$(if [ -e "$T/gh.sleep" ]; then echo 1; else echo 20; fi)" "$@"
EOF
  chmod +x "$T/stub/gh" "$T/stub/timeout"
  printf 'a2\n' >"$W/a"
}
# add_run <commit> <branch> <status> <conclusion> <id>: add a run that is newer than the others.
add_run() {
  jq --arg c "$1" --arg b "$2" --arg s "$3" --arg r "$4" --arg u "https://github.com/o/r/actions/runs/$5" \
    '[{conclusion: $r, headBranch: $b, headSha: $c, status: $s, url: $u}] + .' "$T/runs.json" >"$T/runs.new"
  mv "$T/runs.new" "$T/runs.json"
}
CI_LINE='CI before this push'
ci_pushed() {
  eq "$RC" 0 exit
  eq "$(rtip)" "$(tip)" "remote tip"
}

case_ci_failed() {
  setup_ci
  add_run "$OLD" master completed failure 1
  run -m m -- a
  ci_pushed
  has "$CI_LINE ($(git -C "$W" rev-parse --short "$OLD")): failure https://github.com/o/r/actions/runs/1"
  eq "$(cat "$T/gh.calls")" "run list -R o/r --workflow validate.yaml --branch master --commit $OLD --limit 1 --json status,conclusion,url --jq .[] | [.status, .conclusion, .url] | join(\" \")" "gh call"
}
case_ci_passed() {
  setup_ci git@github.com:o/r.git
  add_run "$OLD" master completed success 1
  run -m m -- a
  ci_pushed
  lacks "$CI_LINE"
  eq "$(count "$T/gh.calls")" 1 "gh calls"
  eq "$(grep -c -- '-R o/r ' "$T/gh.calls")" 1 "gh repository"
}
case_ci_cancelled() {
  setup_ci ssh://git@github.com/o/r
  add_run "$OLD" master completed cancelled 1
  run -m m -- a
  ci_pushed
  has "): cancelled https://github.com/o/r/actions/runs/1"
  eq "$(grep -c -- '-R o/r ' "$T/gh.calls")" 1 "gh repository"
}
case_ci_other_remote() {
  setup_ci git@github.com:o/r
  git -C "$W" remote rename origin hub 2>/dev/null
  echo hub >"$T/push-name"
  add_run "$OLD" master completed failure 1
  run -m m -- a
  ci_pushed
  has "failure https://github.com/o/r/actions/runs/1"
}
case_ci_newest_run() {
  setup_ci https://github.com/o/r
  add_run "$OLD" master completed success 1
  add_run "$OLD" master completed failure 2
  add_run "$OLD" other completed success 3
  run -m m -- a
  ci_pushed
  has "failure https://github.com/o/r/actions/runs/2"
  eq "$(grep -c -- '-R o/r ' "$T/gh.calls")" 1 "gh repository"
  setup_ci
  add_run "$OLD" master completed failure 1
  add_run "$OLD" master completed success 2
  add_run "$OLD" other completed failure 3
  run -m m -- a
  ci_pushed
  lacks "$CI_LINE"
}
case_ci_no_run() {
  setup_ci
  run -m m -- a
  ci_pushed
  has "): GitHub has no run for it"
}
case_ci_unfinished() {
  setup_ci
  add_run "$OLD" master completed failure 1
  add_run "$OLD" master in_progress "" 2
  run -m m -- a
  ci_pushed
  has "): not finished yet"
  # An unfinished run must not carry over to the next push.
  add_run "$(tip)" master completed failure 3
  printf 'a3\n' >"$W/a"
  run -m m -- a
  ci_pushed
  has "failure https://github.com/o/r/actions/runs/3"
}
case_ci_not_read() {
  setup_ci
  touch "$T/gh.fail"
  run -m m -- a
  ci_pushed
  has "): not read, because gh failed or did not answer in 15 seconds"
  setup_ci
  add_run "$OLD" master completed failure 1
  touch "$T/gh.sleep"
  run -m m -- a
  ci_pushed
  has "): not read, because gh failed or did not answer in 15 seconds"
}
case_ci_tool_missing() {
  local t
  for t in gh timeout; do
    setup_ci
    # macOS and Linux can ship either tool in a system folder, so run with links to all the others.
    mkdir "$T/sys"
    ln -s /bin/* "$T/sys/"
    ln -sf /usr/bin/* "$T/sys/"
    rm -f "$T/stub/$t" "$T/sys/$t"
    PATH=$T/sys run -m m -- a
    ci_pushed
    has "): not read, because gh or timeout is missing"
    eq "$(count "$T/gh.calls")" 0 "gh calls"
  done
}
case_ci_skipped() {
  local url
  for url in https://example.com/o/r.git https://notgithub.com/o/r.git https://example.com/github.com/o/r.git \
    https://example.com/team/@github.com/o/r.git ssh://git@notgithub.com/o/r.git \
    https://user@github.com/o/r.git git@notgithub.com:o/r.git; do
    setup_ci "$url"
    run -m m -- a
    ci_pushed
    lacks "$CI_LINE"
    eq "$(count "$T/gh.calls")" 0 "gh calls, $url"
  done
  # The report follows the push URL, not the fetch URL.
  setup_ci
  rm "$T/push-url"
  git -C "$W" config remote.origin.url https://github.com/o/r.git
  git -C "$W" config remote.origin.pushurl "$T/remote.git"
  run -m m -- a
  ci_pushed
  lacks "$CI_LINE"
  eq "$(count "$T/gh.calls")" 0 "gh calls, only the fetch URL on GitHub"
  setup_ci
  git -C "$W" checkout -q -b topic
  git -C "$W" push -q origin topic 2>/dev/null
  run -m m -- a
  eq "$RC" 0 "exit, another branch"
  lacks "$CI_LINE"
  eq "$(count "$T/gh.calls")" 0 "gh calls, another branch"
  setup_ci
  git -C "$W" rm -q .github/workflows/validate.yaml
  git -C "$W" commit -qm "no ci"
  git -C "$W" push -q origin master 2>/dev/null
  run -m m -- a
  ci_pushed
  lacks "$CI_LINE"
  eq "$(count "$T/gh.calls")" 0 "gh calls, no workflow"
}

all_cases=(only_named delete_and_add refused_paths file_to_folder no_match nothing usage
  hook_fails hook_changes_tree sign_retry sign_retry_fails branch_moves moved_before_swap
  later_commit_not_pushed pushed_first push_refused foreign_below feature_first_push
  shared_staging_kept index_locked revert_after_first_entry
  hook_missing merge_in_progress op_folders merge_during_signing ref_locked bad_gpgsign
  two_push_urls push_no_answer expect_tip expect_tip_local_moved expect_tip_remote_rewound
  expect_tip_usage expect_branch expect_branch_switched expect_branch_usage
  ci_failed ci_passed ci_cancelled ci_other_remote ci_newest_run ci_no_run ci_unfinished ci_not_read ci_tool_missing ci_skipped)
if [ $# -gt 0 ]; then
  selected=("$@")
else
  selected=("${all_cases[@]}")
fi

printf 'testing %s\n' "$SCRIPT"
for RUN_BASH in "${bashes[@]}"; do
  for CASE in "${selected[@]}"; do
    OUT=""
    RC=""
    before_fail=$fail
    "case_$CASE"
    if [ "$fail" = "$before_fail" ]; then
      printf 'ok   %s [%s]\n' "$CASE" "$RUN_BASH"
    fi
  done
done
printf '%s checks passed, %s failed\n' "$pass" "$fail"
[ "$fail" = 0 ]
