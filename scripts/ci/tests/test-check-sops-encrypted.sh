#!/usr/bin/env bash
# Each case is a throwaway Git repo, so the live manifests cannot change a result.
set -euo pipefail

check=$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)/check-sops-encrypted.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export GIT_CEILING_DIRECTORIES=$work
enc='ENC[AES256_GCM,data:eA==,iv:eQ==,tag:eg==,type:str]'
bad=0

# expect <case> <exit code> <text the output must hold> [<file> <content>]...
# The first file is staged, as in CI; the others are untracked.
expect() {
  local name=$1 want=$2 text=$3 dir=$work/$1 out rc=0
  shift 3
  git init -q "$dir"
  while [ $# -gt 0 ]; do
    printf '%s\n' "$2" >"$dir/$1"
    if [ -z "$(git -C "$dir" ls-files)" ]; then git -C "$dir" add -- "$1"; fi
    shift 2
  done
  out=$(cd "$dir" && "$check" 2>&1) || rc=$?
  if [ "$rc" -ne "$want" ] || [[ $out != *"$text"* ]] || [[ $out == *hunter2* ]]; then
    printf 'FAIL %s: exit %s, want %s and "%s"\n%s\n' "$name" "$rc" "$want" "$text" "$out" >&2
    bad=1
  fi
}

good="kind: Secret
data: {a: '$enc', empty: ''}"
expect encrypted 0 '1 YAML files, 0 by name, 0 findings' app.yaml "$good"
expect mixed 1 'app.yaml::plaintext value at data.b in document 1' app.yaml "kind: Secret
data: {a: '$enc', b: hunter2}"
expect both-maps 1 'value at stringData.b' app.yaml "kind: 'Secret'
data: {a: '$enc'}
stringData: {b: 'hunter2 $enc'}"
expect other-marker 1 'value at data.b' app.yaml "kind: Secret
data: {b: 'ENC[hunter2]'}"
expect number 1 'value at data.b' app.yaml "kind: Secret
data: {b: 12345}"
expect two-findings 1 ', 2 findings' app.yaml "kind: Secret
data: {b: hunter2, c: hunter2}"
expect second-document 1 'value at data.b in document 2' app.yml "$good
---
kind: Secret # note
data: {b: hunter2}"
expect one-line 1 'value at data.b' app.yaml '{"kind": "Secret", "data": {"b": "hunter2"}}'
expect list 1 'value at items.0.data.b' app.yaml '{kind: List, items: [{kind: Secret, data: {b: hunter2}}]}'
expect other-kind 0 ', 0 findings' app.yaml "kind: ConfigMap
data: {b: plain}
---
$good"
expect untracked 1 'z.yaml::plaintext' app.yaml "$good" z.yaml "kind: Secret
data: {b: hunter2}"
expect non-ascii 1 'plaintext value at data.b' naïve.yaml "kind: Secret
data: {b: hunter2}" app.yaml "$good"
expect leading-dash 1 'plaintext value at data.b' -secret.yaml "kind: Secret
data: {a: '$enc', b: hunter2}"
expect by-name 1 'expected SOPS marker' db-credentials.yaml 'password: hunter2'
expect broken 1 'app.yaml' app.yaml 'kind: Secret
data: ['
expect no-yaml 2 'found no YAML' README.md 'text'
keys=$(printf 'k%s: hunter2, ' {1..256})
expect wraps-to-zero 1 ', 256 findings' app.yaml "{kind: Secret, data: {$keys}}"

# An empty list also returns 2, so git must print a file name before it fails.
mkdir "$work/bin"
printf '#!/bin/sh\ncase $1 in ls-files) %s "$@" | tee "%s"; exit 1 ;; esac\nexec %s "$@"\n' \
  "$(command -v git)" "$work/listed" "$(command -v git)" >"$work/bin/git"
chmod +x "$work/bin/git"
rc=0
out=$(cd "$work/encrypted" && PATH=$work/bin:$PATH "$check" 2>&1) || rc=$?
if [ "$rc" -ne 2 ] || [ ! -s "$work/listed" ]; then
  printf 'FAIL half-a-list: exit %s, want 2\n%s\n' "$rc" "$out" >&2
  bad=1
fi

if [ "$bad" -ne 0 ]; then exit 1; fi
echo "check-sops-encrypted tests: all passed"
