#!/usr/bin/env bash
# Each case is a throwaway Git repo, so the live manifests cannot change a result.
set -euo pipefail

check=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/check-init-resources.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export GIT_CEILING_DIRECTORIES=$work
bad=0
full='{requests: {cpu: 1m, memory: 1Mi}, limits: {cpu: 1m, memory: 1Mi}}'

# new_repo [resources]: a repo whose one manifest has an initContainer with these resources. If the
# caller omits them, the repo has no manifest.
new_repo() {
  rm -rf "$work/repo"
  mkdir -p "$work/repo"/{apps,infrastructure,monitoring}
  git init -q "$work/repo"
  [ $# -eq 0 ] || cat >"$work/repo/apps/a.yaml" <<YAML
kind: Deployment
spec:
  template:
    spec:
      initContainers:
        - {name: setup, resources: $1}
YAML
}

# expect <case> <exit code> <text the output must hold> [<PATH>]
expect() {
  local out rc=0
  out=$(cd "$work/repo" && PATH=${4:-$PATH} "$check" 2>&1) || rc=$?
  if [ "$rc" -ne "$2" ] || [[ $out != *"$3"* ]]; then
    printf 'FAIL %s: exit %s, want %s and "%s"\n%s\n' "$1" "$rc" "$2" "$3" "$out" >&2
    bad=1
  fi
}

new_repo "$full"
expect complete 0 'all initContainers carry resource limits'
new_repo '{limits: {cpu: 1m, memory: 1Mi}}'
expect no-requests 1 "initContainer 'setup' missing"
new_repo
expect no-manifest 2 'grep failed, or found no manifest'

# Like a directory that grep cannot read: it prints what it found, then exits 2.
new_repo "$full"
mkdir "$work/bin"
printf '#!/bin/sh\necho apps/a.yaml\nexit 2\n' >"$work/bin/grep"
chmod +x "$work/bin/grep"
expect half-a-list 2 'grep failed, or found no manifest' "$work/bin:$PATH"

[ "$bad" -eq 0 ] && echo 'check-init-resources: all cases pass'
exit "$bad"
