#!/usr/bin/env bash
# worktree-cleanup-gh-selfcheck.sh — check that worktree-cleanup.sh --gh only adds PR notes.
# build() makes the fixture again before every run, at the same absolute path and with fixed
# commit dates: each linked worktree records an absolute path, so a copy would point back at
# the template. A gh stub answers from per-branch files and logs each call with its arguments
# quoted one by one. The cases make these comparisons:
#   differential  a run with --gh against a run without it on the same fixture: stdout must
#                 match apart from the notes section at its end, stderr apart from one expected
#                 note; exit status, refs, worktrees and a kept untracked file must match
#   call log      the gh stub's log against the expected calls (S4, S7, S9, S13, S16)
#   environment   S4: the GH_REPO value the gh stub sees must be the caller's; S17: without
#                 --gh, git must see the caller's PR_PROJECT and _wtc_* values, apart from the
#                 flag _wtc_gh, and the run must match the --apply baseline
#   order         S6: the stub records whether the first lookup started after the orphan
#                 removals and the prune
#   timeout       S6: the timeout wrapper's log, and the run time with a lookup that ignores TERM
#   stdin         S12: what the gh stub reads from stdin
#   tip           S15: the notes section must name the tip the scan recorded, and wt-pr must
#                 end at the commit the prune wrapper wrote
#
# usage: worktree-cleanup-gh-selfcheck.sh    exit 0 = all cases pass, 1 = a case failed
#   ONLY="S3 S5"   run only these cases (S1, S2, S4 and S9 share one group of runs)
#   S8_PRE=<path>  also compare the script without --gh against this pre-change copy
set -euo pipefail

here=$(cd "$(dirname "$0")" && pwd)
cleanup="$here/worktree-cleanup.sh"
T=$(mktemp -d)
trap '[[ -n ${KEEP:-} ]] || rm -rf "$T"' EXIT
T=$(cd "$T" && pwd -P)
FX="$T/fx" REPO="$T/fx/repo" WTS="$T/fx/wts" GHFX="$T/ghfx" RUNS="$T/runs"
STUBLOG="$T/gh.log" TLOG="$T/timeout.log" ENVLOG="$T/env.log" GITENVLOG="$T/gitenv.log"
mkdir -p "$RUNS"

export GIT_CONFIG_NOSYSTEM=1 GIT_CONFIG_GLOBAL="$T/gitconfig"
export GIT_AUTHOR_DATE="2026-01-01T00:00:00Z" GIT_COMMITTER_DATE="2026-01-01T00:00:00Z"
git config --global user.name selfcheck
git config --global user.email selfcheck@localhost
git config --global init.defaultBranch trunk
git config --global commit.gpgsign false
# remote.origin.url stays a github.com URL while fetch and push reach the local bare repo.
git config --global url."$FX/remote".insteadOf https://github.com/test/repo

fail=0
check() { # check <description> <command...>
  if "${@:2}"; then echo "ok    $1"; else
    echo "FAIL  $1"
    fail=1
  fi
}
want() { [[ -z ${ONLY:-} || " $ONLY " == *" $1 "* ]]; }

# --- tools: PATH directories that each hold only the tools a case allows ---
real_timeout=$(command -v timeout || true)
real_git=$(command -v git)
mkdir -p "$T/stub"
cat >"$T/stub/gh" <<'EOF'
#!/usr/bin/env bash
# gh stub: logs the call, then answers from $GHFX/<head>.{json,exit,delay,stderr,stdin,...}.
printf '%q ' "$@" >>"$STUBLOG"
printf '\n' >>"$STUBLOG"
printf '%s\n' "${GH_REPO-unset}" >>"$ENVLOG"
head="" prev=""
for a in "$@"; do
  [[ $prev == --head ]] && head=$a
  prev=$a
done
f="$GHFX/$head"
if [[ -f $GHFX/ORDERCHECK && ! -f $GHFX/order.log ]]; then
  # show-ref fails both for a missing ref and for an unreadable repo or refs folder; only the
  # first means ok. wt-pr is UNMERGED, so the cleanup keeps it: if git cannot see it, the
  # lookup failed.
  if ! git -C "$SC_REPO" show-ref --verify --quiet refs/heads/wt-pr; then
    echo "order: unreadable" >"$GHFX/order.log"
  elif ! git -C "$SC_REPO" show-ref --verify --quiet refs/heads/wt-osq &&
    ! git -C "$SC_REPO" show-ref --verify --quiet refs/heads/wt-oanc &&
    [[ ! -e $SC_REPO/.git/worktrees/wt-prune ]]; then
    echo "order: ok" >"$GHFX/order.log"
  else
    echo "order: early" >"$GHFX/order.log"
  fi
fi
[[ -f $f.ignoreterm ]] && trap '' TERM
if [[ -f $f.stdin ]]; then
  if IFS= read -r -t 2 line; then echo "stdin: $line" >"$GHFX/stdin.log"; else echo "stdin: EOF" >"$GHFX/stdin.log"; fi
fi
[[ -f $f.delay ]] && sleep "$(cat "$f.delay")"
[[ -f $f.stderr ]] && cat "$f.stderr" >&2
if [[ -f $f.json ]]; then cat "$f.json"; else echo '[]'; fi
exit "$(cat "$f.exit" 2>/dev/null || echo 0)"
EOF
# shellcheck disable=SC2016 # the stubs expand $* and $@ when they run
printf '#!/usr/bin/env bash\nprintf "%%q " "$@" >>"$TLOG"\nprintf "\\n" >>"$TLOG"\nexec %q "$@"\n' "$real_timeout" >"$T/stub/timeout"
printf '#!/usr/bin/env bash\n[[ "$*" == *"worktree prune"* ]] && exit 1\nexec %q "$@"\n' "$real_git" >"$T/stub/git-prunefail"
# git-advance moves wt-pr one commit during the prune: after the scan records the tip, before
# any lookup starts.
cat >"$T/stub/git-advance" <<EOF
#!/usr/bin/env bash
if [[ "\$*" == *"worktree prune"* ]]; then
  tip=\$($(printf %q "$real_git") -C "\$SC_REPO" rev-parse refs/heads/wt-pr)
  new=\$($(printf %q "$real_git") -C "\$SC_REPO" commit-tree "\$tip^{tree}" -p "\$tip" -m advance)
  $(printf %q "$real_git") -C "\$SC_REPO" update-ref refs/heads/wt-pr "\$new" "\$tip"
  echo "\$new" >"\$GHFX/advance.oid"
fi
exec $(printf %q "$real_git") "\$@"
EOF
cat >"$T/stub/git-envlog" <<EOF
#!/usr/bin/env bash
printf '%s %s %s %s %s\n' "\${PR_PROJECT-unset}" "\${_wtc_pr_project-unset}" "\${_wtc_base_name-unset}" \
  "\${_wtc_branches-unset}" "\${_wtc_oids-unset}" >>"\$GITENVLOG"
exec $(printf %q "$real_git") "\$@"
EOF
# git-cfgfail fails only after a complete NUL-terminated URL, so `read` alone would accept it.
cat >"$T/stub/git-cfgfail" <<EOF
#!/usr/bin/env bash
if [[ "\$*" == *"config -z --get-all remote.origin.url" ]]; then
  printf 'https://github.com/test/repo.git\\0'
  exit 1
fi
exec $(printf %q "$real_git") "\$@"
EOF
chmod +x "$T/stub/"*

BASE_TOOLS=(bash env awk sed grep sort cut wc xargs ps pgrep lsof tr seq sleep cat mkdir rm head tail dirname)
mkpath() { # mkpath <dir> <tool>... ; a tool named stub:<name> links the stub of that name
  local d="$T/path-$1" tool
  shift
  mkdir -p "$d"
  for tool in "$@"; do
    case "$tool" in
    stub:git-*) ln -s "$T/stub/${tool#stub:}" "$d/git" ;;
    stub:*) ln -s "$T/stub/${tool#stub:}" "$d/${tool#stub:}" ;;
    *) ln -s "$(command -v "$tool")" "$d/$tool" ;;
    esac
  done
}
# The timeout stub execs the real timeout, so it joins a PATH only if the host has one.
TOUT=()
[[ -n $real_timeout ]] && TOUT=(stub:timeout)
mkpath full "${BASE_TOOLS[@]}" git jq stub:gh ${TOUT[@]+"${TOUT[@]}"}
mkpath notimeout "${BASE_TOOLS[@]}" git jq stub:gh
mkpath nogh "${BASE_TOOLS[@]}" git jq ${TOUT[@]+"${TOUT[@]}"}
mkpath nojq "${BASE_TOOLS[@]}" git stub:gh ${TOUT[@]+"${TOUT[@]}"}
mkpath prunefail "${BASE_TOOLS[@]}" stub:git-prunefail jq stub:gh ${TOUT[@]+"${TOUT[@]}"}
mkpath advance "${BASE_TOOLS[@]}" stub:git-advance jq stub:gh ${TOUT[@]+"${TOUT[@]}"}
mkpath envlog "${BASE_TOOLS[@]}" stub:git-envlog jq stub:gh ${TOUT[@]+"${TOUT[@]}"}
mkpath cfgfail "${BASE_TOOLS[@]}" stub:git-cfgfail jq stub:gh ${TOUT[@]+"${TOUT[@]}"}

# --- fixture ---
g() { git -C "$REPO" "$@"; }
commit_in() { # commit_in <dir> <file> <content>
  echo "$3" >"$1/$2" && git -C "$1" add "$2" && git -C "$1" commit -qm "$2 $3"
}
wt() { # wt <name> <file>: a worktree on a new branch off trunk with one commit
  g worktree add -q -b "$1" "$WTS/$1" trunk
  commit_in "$WTS/$1" "$2" "$1"
}
orphan() { # orphan <name> <file>
  g branch "$1" trunk && g switch -q "$1" && commit_in "$REPO" "$2" "$1" && g switch -q trunk
}
squash() { g merge -q --squash "$1" >/dev/null 2>&1 && g commit -qm "squash $1"; }

build() {
  rm -rf "$FX" "$GHFX"
  mkdir -p "$FX" "$WTS" "$GHFX"
  git init -q --bare "$FX/remote.git"
  git clone -q https://github.com/test/repo.git "$REPO" 2>/dev/null
  commit_in "$REPO" f base
  g push -q origin trunk
  g remote set-head origin trunk >/dev/null 2>&1 || g remote set-head -q origin trunk
  wt wt-anc anc.txt       # MERGED-CLEAN
  wt wt-sq sq.txt         # SQUASH-MERGED
  wt wt-pr pr.txt         # UNMERGED; a merged PR has its tip
  wt wt-un un.txt         # UNMERGED; only a fork PR has its tip
  wt wt-dirty dirty.txt   # DIRTY
  wt wt-locked locked.txt # LOCKED
  wt wt-prune prune.txt   # PRUNABLE once its directory is gone
  g worktree add -q --detach "$WTS/det" trunk
  commit_in "$WTS/det" det.txt det # UNMERGED, detached
  orphan wt-oanc oanc.txt          # merged orphan
  orphan wt-osq osq.txt            # squash-merged orphan
  orphan wt-opr opr.txt            # UNMERGED orphan; a merged PR has its tip
  g merge -q --no-edit wt-anc wt-oanc >/dev/null
  squash wt-sq
  squash wt-osq
  squash wt-pr
  squash wt-opr
  commit_in "$REPO" pr.txt "trunk edits pr.txt"
  commit_in "$REPO" opr.txt "trunk edits opr.txt"
  g push -q origin trunk
  g worktree add -q -b wt-fresh "$WTS/wt-fresh" trunk # FRESH
  printf 'kept\0bytes\n' >"$WTS/wt-dirty/dirty.bin"
  g worktree lock "$WTS/wt-locked"
  rm -rf "$WTS/wt-prune"
  contained || {
    echo "fixture escapes $FX; stopping" >&2
    exit 2
  }
  records
}
# Before --apply, every registered worktree must sit inside this run's fixture.
contained() {
  local f p
  [[ $(cd "$REPO" && pwd -P) == "$FX"/* && $(g rev-parse --absolute-git-dir) == "$FX"/* ]] || return 1
  for f in "$REPO"/.git/worktrees/*/gitdir; do
    p=$(cat "$f")
    [[ $p == "$FX"/* ]] || return 1
    [[ -d $(dirname "$(dirname "$p")") ]] || return 1
  done
}
rec() { printf '{"headRefOid":"%s","isCrossRepository":%s,"number":%s}' "$1" "$2" "$3"; }
records() { # the default answers; the record shape copies `gh pr list --json` output
  local other pr opr un
  other=$(g rev-parse trunk) pr=$(g rev-parse wt-pr) opr=$(g rev-parse wt-opr) un=$(g rev-parse wt-un)
  echo "[$(rec "$other" false 10),$(rec "$pr" false 11),$(rec "$pr" false 12)]" >"$GHFX/wt-pr.json"
  echo "[$(rec "$other" false 20),$(rec "$opr" false 21),$(rec "$opr" false 22)]" >"$GHFX/wt-opr.json"
  echo "[$(rec "$un" true 30),$(rec "$other" false 31)]" >"$GHFX/wt-un.json"
}

# run <label> <path-name> <args...>: run the script once and save what the checks compare.
run() {
  local out="$RUNS/$1" pathdir="$T/path-$2" rc
  shift 2
  mkdir -p "$out"
  : >"$STUBLOG"
  : >"$TLOG"
  : >"$ENVLOG"
  : >"$GITENVLOG"
  g for-each-ref --format='%(refname) %(objectname)' >"$out/refs.before"
  set +e
  (cd "${RUN_CWD:-$REPO}" && PATH="$pathdir" STUBLOG="$STUBLOG" TLOG="$TLOG" ENVLOG="$ENVLOG" GHFX="$GHFX" SC_REPO="$REPO" \
    GITENVLOG="$GITENVLOG" GH_REPO=caller/sentinel \
    PR_PROJECT=s-pr _wtc_gh=1 _wtc_pr_project=s-proj _wtc_base_name=s-base _wtc_branches=s-branches _wtc_oids=s-oids \
    "${SCRIPT:-$cleanup}" --repo "$REPO" "$@" <"${RUN_STDIN:-/dev/null}" >"$out/stdout" 2>"$out/stderr")
  rc=$?
  set -e
  echo "$rc" >"$out/status"
  cp "$STUBLOG" "$out/calls"
  cp "$TLOG" "$out/tcalls"
  cp "$ENVLOG" "$out/env"
  cp "$GITENVLOG" "$out/gitenv"
  g for-each-ref --format='%(refname) %(objectname)' >"$out/refs"
  g worktree list --porcelain >"$out/wts"
  if [[ -f $WTS/wt-dirty/dirty.bin ]]; then shasum <"$WTS/wt-dirty/dirty.bin" >"$out/kept"; else echo missing >"$out/kept"; fi
}
# Named UNMERGED candidates in the order the script printed them.
candidates() {
  sed -nE 's/^UNMERGED +.*  \(branch: ([^ ]+)\)$/\1/p; s/^UNMERGED +orphan branch ([^ ]+) \(kept\)$/\1/p' "$RUNS/$1/stdout" |
    grep -vx detached | awk '!seen[$0]++' || true
}
# suffix <label> <branch=number>...: the notes section expected after the run <label>.
suffix() {
  local label=$1 b n pair printed=0
  shift
  for b in $(candidates "$label"); do
    for pair in "$@"; do
      [[ ${pair%%=*} == "$b" ]] || continue
      n=${pair#*=}
      ((printed)) || echo "PR notes (--gh): each branch below is kept"
      printed=1
      printf '  %s  PR #%s merged %s, the branch tip at scan time\n' "$b" "$n" \
        "$(awk -v r="refs/heads/$b" '$1 == r {print $2}' "$RUNS/$label/refs.before")"
    done
  done
}
expected_calls() { # expected_calls <label>: one full argument list per candidate, quoted as the stub logs it
  local b
  for b in $(candidates "$1"); do
    printf '%q ' pr list -R github.com/test/repo --head "$b" --base trunk --state merged --limit 200 \
      --json number,headRefOid,isCrossRepository
    printf '\n'
  done
}
# same <base> <gh> <note-or-empty> <branch=number>...: the differential rule.
# shellcheck disable=SC2329 # called through check()
same() {
  local base=$RUNS/$1 gh=$RUNS/$2 label=$2 note=$3
  shift 3
  cmp -s "$base/status" "$gh/status" || return 1
  cmp -s "$base/refs" "$gh/refs" || return 1
  cmp -s "$base/wts" "$gh/wts" || return 1
  cmp -s "$base/kept" "$gh/kept" || return 1
  cmp -s <(cat "$base/stdout" && suffix "$label" "$@") "$gh/stdout" || return 1
  if [[ -n $note ]]; then
    [[ $(grep -cxF -- "$note" "$gh/stderr") == 1 ]] || return 1
    cmp -s "$base/stderr" <(grep -vxF -- "$note" "$gh/stderr") || return 1
  else
    cmp -s "$base/stderr" "$gh/stderr" || return 1
  fi
}
# shellcheck disable=SC2329 # called through check()
empty() { [[ ! -s $1 ]]; }

# --- baselines, shared by the cases that keep the default fixture ---
build
run base-scan full
build
run base-apply full --apply
build
run base-scan2 full
# Every run exports _wtc_gh=1, and a distinct value for PR_PROJECT and each _wtc_* name, as a
# caller might, so a value copied from one name to another fails too. S17 runs
# before the fixture guards below, because they stop the run if the --apply baseline is broken.
if want S17; then
  build
  run base-envlog envlog --apply
  check "S17: without --gh, every git call sees the caller's PR_PROJECT and _wtc_* values (the flag aside)" \
    bash -c '[[ -s $1 ]] && ! grep -qvx "s-pr s-proj s-base s-branches s-oids" "$1"' _ "$RUNS/base-envlog/gitenv"
  check "S17: the run removes the merged and squash-merged branches" \
    bash -c '! grep -q "^refs/heads/wt-\(anc\|sq\|oanc\|osq\) " "$1"' _ "$RUNS/base-envlog/refs"
  check "S17: status, output, refs and worktrees match the --apply baseline" same base-apply base-envlog ""
  check "S17: a caller's _wtc_gh=1 does not switch --gh on" empty "$RUNS/base-envlog/calls"
fi

check "fixture: two builds give the same scan" cmp -s "$RUNS/base-scan/stdout" "$RUNS/base-scan2/stdout"
for v in MAIN MERGED-CLEAN SQUASH-MERGED FRESH DIRTY LOCKED PRUNABLE; do
  grep -q "^$v " "$RUNS/base-scan/stdout" || {
    echo "fixture lacks a $v worktree; stopping" >&2
    exit 2
  }
done
grep -q '^UNMERGED .*(branch: detached)$' "$RUNS/base-scan/stdout" || {
  echo "fixture lacks a detached UNMERGED worktree; stopping" >&2
  exit 2
}
check "fixture: the baseline apply removes the ordinary candidates" \
  bash -c '! grep -q "refs/heads/wt-osq\|refs/heads/wt-sq " "$1"' _ "$RUNS/base-apply/refs"

if want S1 || want S2 || want S4 || want S9; then
  build
  run gh-scan full --gh
  build
  run gh-apply full --gh --apply
  check "S1/S2 scan: --gh adds only the notes for wt-pr (#11) and wt-opr (#21)" \
    same base-scan gh-scan "" wt-pr=11 wt-opr=21
  check "S1/S2 apply: --gh adds only the notes; removals, refs, worktrees, kept file and status match" \
    same base-apply gh-apply "" wt-pr=11 wt-opr=21
  check "S4: one lookup per named UNMERGED candidate, with the full argument list, and no other call" \
    cmp -s <(expected_calls gh-apply) "$RUNS/gh-apply/calls"
  check "S4: gh sees the caller's GH_REPO unchanged" \
    bash -c '[[ -s $1 ]] && ! grep -vx caller/sentinel "$1"' _ "$RUNS/gh-apply/env"
  check "S9: the detached worktree is not looked up (3 calls for 3 named candidates)" \
    test "$(wc -l <"$RUNS/gh-apply/calls" | tr -d ' ')" -eq 3
  build
  run base-one full "$WTS/wt-pr"
  build
  run gh-one full --gh "$WTS/wt-pr"
  check "S4: a run with a WORKTREE_PATH looks up only that worktree's branch" \
    cmp -s <(expected_calls gh-apply | grep -F -- '--head wt-pr ') "$RUNS/gh-one/calls"
  check "S4: a run with a WORKTREE_PATH adds only the note for wt-pr (#11)" \
    same base-one gh-one "" wt-pr=11
  build
  run base-fresh full --apply "$WTS/wt-fresh"
  build
  run gh-fresh full --gh --apply "$WTS/wt-fresh"
  check "S1: targeted --apply on a FRESH worktree removes it, with and without --gh" \
    bash -c '! grep -q "refs/heads/wt-fresh " "$1/base-fresh/refs" && ! grep -q "refs/heads/wt-fresh " "$1/gh-fresh/refs" && ! grep -q "wts/wt-fresh$" "$1/gh-fresh/wts"' _ "$RUNS"
  check "S1: targeted FRESH runs match apart from notes" same base-fresh gh-fresh ""
  build
  run base-prune prunefail --apply
  build
  run gh-prune prunefail --gh --apply
  check "S1: a failing worktree prune fails both runs with the same status" \
    bash -c '[[ $(cat "$1/base-prune/status") != 0 ]] && cmp -s "$1/base-prune/status" "$1/gh-prune/status"' _ "$RUNS"
  check "S1: after a failing prune no lookup runs" empty "$RUNS/gh-prune/calls"
fi

if want S3; then
  build
  echo '[]' >"$GHFX/wt-pr.json"
  echo '[]' >"$GHFX/wt-opr.json"
  run gh-nomatch full --gh
  check "S3: a fork PR at the tip and a non-fork PR at another head give no note, and no header" \
    same base-scan gh-nomatch ""
  check "S3: the fork and other-head records were looked up" grep -qF -- '--head wt-un ' "$RUNS/gh-nomatch/calls"
  build
  printf '[{"headRefOid":"%s","number":13},{"headRefOid":"%s","isCrossRepository":null,"number":14}]\n' \
    "$(g rev-parse wt-pr)" "$(g rev-parse wt-pr)" >"$GHFX/wt-pr.json"
  echo '[]' >"$GHFX/wt-opr.json"
  run gh-nullfork full --gh
  check "S3: records at the tip with isCrossRepository missing or null give no note" \
    same base-scan gh-nullfork ""
fi

if want S5; then
  build
  echo 1 >"$GHFX/wt-pr.exit"
  run gh-exit1 full --gh --apply
  check "S5: gh prints a match, then exits 1: no note for that branch" same base-apply gh-exit1 "" wt-opr=21
  build
  echo "gh: some warning" >"$GHFX/wt-pr.stderr"
  run gh-stderr full --gh --apply
  check "S5: gh writes to stderr and exits 0: the note prints, the diagnostic does not" \
    same base-apply gh-stderr "" wt-pr=11 wt-opr=21
  build
  printf '%s {bad\n' "$(cat "$GHFX/wt-pr.json")" >"$GHFX/wt-pr.json.new"
  mv "$GHFX/wt-pr.json.new" "$GHFX/wt-pr.json"
  run gh-badjson full --gh --apply
  check "S5: a matching array followed by malformed JSON gives no note" same base-apply gh-badjson "" wt-opr=21
  build
  echo '[]' >"$GHFX/wt-pr.json"
  run gh-emptyjson full --gh --apply
  check "S5: an empty answer gives no note" same base-apply gh-emptyjson "" wt-opr=21
fi

if want S6; then
  if [[ -n $real_timeout ]]; then
    build
    echo 60 >"$GHFX/wt-pr.delay"
    : >"$GHFX/wt-pr.ignoreterm"
    echo 2 >"$GHFX/wt-opr.delay"
    : >"$GHFX/ORDERCHECK"
    start=$(date +%s)
    run gh-slow full --gh --apply
    took=$(($(date +%s) - start))
    check "S6: the first lookup starts after the orphan removals and the prune" \
      grep -qx "order: ok" "$GHFX/order.log"
    check "S6: a lookup that ignores TERM ends the run within 45 s (took ${took}s)" test "$took" -lt 45
    check "S6: every lookup runs under timeout -k 5 30" \
      bash -c '[[ -s $1 ]] && [[ $(wc -l <"$1") == $(wc -l <"$2") ]] && ! grep -v "^-k 5 30 gh pr list " "$1"' _ \
      "$RUNS/gh-slow/tcalls" "$RUNS/gh-slow/calls"
    check "S6: the timed-out branch gets no note, the later 2 s branch does, local actions match" \
      same base-apply gh-slow "" wt-opr=21
  else
    echo "SKIP  S6 timeout cases: no timeout command on this host; their mutants are unverified"
  fi
  build
  echo 2 >"$GHFX/wt-opr.delay"
  run gh-notimeout notimeout --gh --apply
  check "S6: without timeout on PATH, a 2 s lookup still gives its note" \
    same base-apply gh-notimeout "" wt-pr=11 wt-opr=21
fi

if want S7; then
  for url in git@github.com:test/repo git@github.com:test/repo.git https://github.com/test/repo \
    https://github.com/test/repo.git ssh://git@github.com/test/repo ssh://git@github.com/test/repo.git; do
    build
    g config remote.origin.url "$url"
    run "gh-url" full --gh
    check "S7: $url queries -R github.com/test/repo" cmp -s <(expected_calls base-scan) "$RUNS/gh-url/calls"
  done
  for url in https://gitlab.com/test/repo.git git://github.com/test/repo.git; do
    build
    g config remote.origin.url "$url"
    run gh-badurl full --gh
    check "S7: $url is not queried" empty "$RUNS/gh-badurl/calls"
    check "S7: $url prints one note and changes nothing else" \
      same base-scan gh-badurl "NOTE --gh: origin is not a github.com URL; no PR lookup"
  done
  build
  g config remote.origin.url https://gitlab.com/test/repo.git
  run gh-badurl-apply full --gh --apply
  check "S7: a non-GitHub origin under --apply changes nothing but the note" \
    same base-apply gh-badurl-apply "NOTE --gh: origin is not a github.com URL; no PR lookup"
  # Fetch uses the first of several remote.origin.url values; `config --get` returns the last.
  build
  g config --add remote.origin.url https://github.com/other/repo.git
  run gh-twourls full --gh
  check "S7: two origin URLs: the first one names the project" \
    cmp -s <(expected_calls base-scan) "$RUNS/gh-twourls/calls"
  build
  g config remote.origin.url "$(printf 'https://github.com/test/repo.git\nx')"
  run gh-nlurl full --gh
  check "S7: a first origin URL with a newline after a github.com URL: no lookup" empty "$RUNS/gh-nlurl/calls"
  check "S7: a first origin URL with a newline: one note, nothing else changes" \
    same base-scan gh-nlurl "NOTE --gh: origin is not a github.com URL; no PR lookup"
  build
  g config remote.origin.url https://gitlab.com/test/repo.git
  g config --add remote.origin.url https://github.com/test/repo.git
  run gh-twourls2 full --gh
  check "S7: two origin URLs, the first not on github.com: no lookup" empty "$RUNS/gh-twourls2/calls"
  check "S7: two origin URLs, the first not on github.com: one note, nothing else changes" \
    same base-scan gh-twourls2 "NOTE --gh: origin is not a github.com URL; no PR lookup"
fi

if [[ -n ${S8_PRE:-} ]]; then
  build
  SCRIPT="$S8_PRE" run pre-scan full
  check "S8: scan without --gh matches the pre-change script" same pre-scan base-scan ""
  build
  SCRIPT="$S8_PRE" run pre-apply full --apply
  check "S8: --apply without --gh matches the pre-change script" same pre-apply base-apply ""
  check "S8: no lookup without --gh" empty "$RUNS/base-apply/calls"
fi
if want S8; then
  check "S8: the default runs call no gh" bash -c '! [[ -s $1/base-scan/calls || -s $1/base-apply/calls ]]' _ "$RUNS"
fi

if want S10; then
  build
  g symbolic-ref -d refs/remotes/origin/HEAD
  run base-nohead full --apply
  build
  g symbolic-ref -d refs/remotes/origin/HEAD
  run gh-nohead full --gh --apply
  check "S10: unset origin/HEAD: no lookup" empty "$RUNS/gh-nohead/calls"
  check "S10: unset origin/HEAD: one note, nothing else changes" \
    same base-nohead gh-nohead "NOTE --gh: origin/HEAD is unset or points at a missing ref; no PR lookup"
  # A dangling origin/HEAD names a base that no longer exists: no lookup against it.
  build
  g symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/gone
  run base-dangling full --apply
  build
  g symbolic-ref refs/remotes/origin/HEAD refs/remotes/origin/gone
  run gh-dangling full --gh --apply
  check "S10: dangling origin/HEAD: no lookup" empty "$RUNS/gh-dangling/calls"
  check "S10: dangling origin/HEAD: one --gh note, nothing else changes" \
    same base-dangling gh-dangling "NOTE --gh: origin/HEAD is unset or points at a missing ref; no PR lookup"
  check "S10: dangling origin/HEAD: the cleanup's own note, once" \
    bash -c '[[ $(grep -c "^NOTE: origin/HEAD is unset or points at a missing ref" "$1") == 1 ]]' _ "$RUNS/gh-dangling/stderr"
fi

if want S11; then
  build
  run gh-nogh nogh --gh --apply
  check "S11: no gh: one note naming gh, nothing else changes" \
    same base-apply gh-nogh "NOTE --gh: gh is not installed; no PR lookup"
  build
  run gh-nojq nojq --gh --apply
  check "S11: no jq: gh is not called" empty "$RUNS/gh-nojq/calls"
  check "S11: no jq: one note naming jq, nothing else changes" \
    same base-apply gh-nojq "NOTE --gh: jq is not installed; no PR lookup"
fi

if want S12; then
  echo KNOWN >"$T/stdin"
  build
  : >"$GHFX/wt-pr.stdin"
  RUN_STDIN="$T/stdin" run gh-stdin full --gh --apply
  check "S12: a lookup reads EOF, not the caller's stdin" grep -qx "stdin: EOF" "$GHFX/stdin.log"
  check "S12: the note still prints and nothing else changes" same base-apply gh-stdin "" wt-pr=11 wt-opr=21
fi

if want S13; then
  git init -q "$T/other"
  git -C "$T/other" remote add origin https://github.com/other/repo.git
  build
  RUN_CWD="$T/other" run gh-other full --gh
  check "S13: run from another repo, --repo names the project: -R github.com/test/repo" \
    cmp -s <(expected_calls base-scan) "$RUNS/gh-other/calls"
  build
  run gh-cfgfail cfgfail --gh
  check "S13: git config prints a github.com URL, then exits 1: no lookup" empty "$RUNS/gh-cfgfail/calls"
  check "S13: git config prints a github.com URL, then exits 1: one note, nothing else changes" \
    same base-scan gh-cfgfail "NOTE --gh: origin is not a github.com URL; no PR lookup"
  build
  g config --unset remote.origin.url
  run gh-nourl full --gh --apply
  check "S13: origin URL unset: no lookup" empty "$RUNS/gh-nourl/calls"
  check "S13: origin URL unset: one note, nothing else changes" \
    same base-apply gh-nourl "NOTE --gh: origin is not a github.com URL; no PR lookup"
fi

if want S14; then
  build
  run base-main full --apply "$REPO"
  build
  run gh-main full --gh --apply "$REPO"
  check "S14: --gh on the MAIN worktree: no lookup" empty "$RUNS/gh-main/calls"
  check "S14: --gh on the MAIN worktree: same output and status, no notes section" same base-main gh-main ""
fi

if want S15; then
  build
  run gh-advance advance --gh --apply
  adv=$(cat "$GHFX/advance.oid" 2>/dev/null || true)
  before=$(awk '$1 == "refs/heads/wt-pr" {print $2}' "$RUNS/gh-advance/refs.before")
  check "S15: wt-pr ends at the commit the prune wrapper wrote, not at its scan-time tip" \
    bash -c '[[ -n $1 && -n $2 && $1 != "$2" ]] && grep -qx "refs/heads/wt-pr $1" "$3"' _ "$adv" "$before" "$RUNS/gh-advance/refs"
  check "S15: the note names the tip recorded at scan time" \
    cmp -s <(suffix gh-advance wt-pr=11 wt-opr=21) <(sed -n '/^PR notes (--gh)/,$p' "$RUNS/gh-advance/stdout")
fi

# A second worktree on wt-pr, made with --force, sorts after wt-un in the scan.
if want S16; then
  build
  g worktree add -q --force "$WTS/wt-zz-pr" wt-pr
  run base-dup full --apply
  build
  g worktree add -q --force "$WTS/wt-zz-pr" wt-pr
  run gh-dup full --gh --apply
  check "S16: fixture: the scan lists wt-pr twice as UNMERGED" \
    test "$(grep -c '^UNMERGED .*(branch: wt-pr)$' "$RUNS/gh-dup/stdout")" -eq 2
  check "S16: a branch in two worktrees is looked up once, in scan order" \
    cmp -s <(expected_calls gh-dup) "$RUNS/gh-dup/calls"
  check "S16: a branch in two worktrees gets one note" same base-dup gh-dup "" wt-pr=11 wt-opr=21
fi

exit "$fail"
