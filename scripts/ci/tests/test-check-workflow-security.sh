#!/usr/bin/env bash
# Offline tests for scripts/ci/check-workflow-security.sh. Needs zizmor and yq on PATH.
set -euo pipefail

root=$(cd "$(dirname "${BASH_SOURCE[0]}")/../../.." && pwd)
check=$root/scripts/ci/check-workflow-security.sh
tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT
fails=0

pass() { printf 'ok    %s\n' "$1"; }
fail() {
  printf 'FAIL  %s\n' "$1"
  fails=$((fails + 1))
}

# expect <label> <exit status> <text in the output> [root]
# zizmor exits 13 if its worst finding is medium and 14 if it is high.
expect() {
  local out rc=0
  out=$("$check" "${@:4}" 2>&1) || rc=$?
  if [[ $rc -eq $2 && $out == *"$3"* ]]; then
    pass "$1"
  else
    fail "$1: exit $rc, expected $2 and '$3'"
    printf '%s\n' "$out"
  fi
}

# plant <case> <file under .github> <yq expression>: prints the root of the changed copy.
# Bash turns errexit off inside $(...), so each step returns its own failure.
plant() {
  local dir=$tmp/$1 rc=0
  mkdir "$dir" || return 1
  cp -R "$root/.github" "$dir/.github" || return 1
  yq -i "$3" "$dir/.github/$2" || return 1
  cmp -s "$root/.github/$2" "$dir/.github/$2" || rc=$?
  if [[ $rc -ne 1 ]]; then
    echo "the fault for $1 changed nothing, or cmp failed (exit $rc)" >&2
    return 1
  fi
  printf '%s\n' "$dir"
}

expect "this repo is clean" 0 "No findings to report" "$root"
# If the check went online, GitHub would refuse this token and zizmor would fail.
GH_TOKEN=invalid expect "the check stays offline" 0 "No findings to report" "$root"

dir=$(plant medium workflows/flux-update.yaml \
  'del(.jobs.update-flux.steps[0].with)')
expect "a medium finding in a workflow fails" 13 "warning[artipacked]" "$dir"
(cd "$dir" && "$check" >/dev/null 2>&1) && rc=0 || rc=$?
if [[ $rc -eq 13 ]]; then
  pass "without an argument, the check reads the current folder"
else
  fail "without an argument: exit $rc, expected 13"
fi

# shellcheck disable=SC2016 # GitHub expands ${{ }}, not this shell
dir=$(plant high workflows/validate.yaml \
  '.jobs.yamllint.steps[-1].run = "echo ${{ github.event.pull_request.title }}"')
expect "a PR title inside a script fails" 14 "error[template-injection]" "$dir"

dir=$(plant action actions/install-yq/action.yml \
  '.runs.steps[0].run line_comment = ""')
expect "a finding in a composite action fails" 14 "error[github-env]" "$dir"

mkdir -p "$tmp/empty/.github"
expect "a tree without workflows fails" 3 "no inputs collected" "$tmp/empty"

# zizmor reports neither of these two.
build=$root/.github/workflows/claude-telegram-build.yml
if [[ $(yq '.jobs.build.steps[0].with.persist-credentials' "$build") == true ]]; then
  pass "the image build keeps the token that pushes its tag"
else
  fail "the image build must keep the token of its first checkout: the last step pushes a tag"
fi
flux=$root/.github/workflows/flux-update.yaml
if [[ $(yq -o=json -I=0 '.jobs.update-flux.permissions' "$flux") == '{"contents":"read"}' ]]; then
  pass "the Flux update job has a read-only token"
else
  fail "the Flux update job must keep a read-only token: it runs a downloaded CLI"
fi

if [[ $fails -gt 0 ]]; then
  echo "$fails failed"
  exit 1
fi
echo "all passed"
