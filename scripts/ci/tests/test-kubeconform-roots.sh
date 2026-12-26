#!/usr/bin/env bash
# Offline tests for kubeconform-roots.sh and retry.sh. Two local git repositories stand in for the
# schema repositories; kustomize, yq and kubeconform are the real ones.
#
# Usage: test-kubeconform-roots.sh [repo-root]
set -euo pipefail

root=$(cd "${1:-$(git rev-parse --show-toplevel)}" && pwd)
check=$root/scripts/ci/kubeconform-roots.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT

export KUBERNETES_VERSION=1.2.3 RETRY_DELAYS="0 0"
schemas=v1.2.3-standalone-strict

commit_all() {
  git -C "$1" add -A
  git -C "$1" -c user.name=test -c user.email=test@example.com -c commit.gpgsign=false commit -qm test
}

# object <properties JSON>: a strict object schema, like the published ones.
object() { printf '{"type":"object","additionalProperties":false,"properties":%s}' "$1"; }
meta='"apiVersion":{},"kind":{},"metadata":{}'

git init -q -b master "$work/k8s"
mkdir "$work/k8s/$schemas" "$work/k8s/v9.9.9-standalone-strict"
object "{$meta,\"spec\":{\"type\":\"object\"}}" >"$work/k8s/$schemas/deployment-apps-v1.json"
object "{$meta,\"data\":{\"type\":\"object\"}}" >"$work/k8s/$schemas/configmap-v1.json"
object "{$meta,\"stringData\":{}}" >"$work/k8s/$schemas/secret-v1.json"
echo '{}' >"$work/k8s/v9.9.9-standalone-strict/other.json"
commit_all "$work/k8s"
git -C "$work/k8s" config uploadpack.allowFilter true

git init -q -b main "$work/crds"
mkdir "$work/crds/example.com" "$work/crds/cert-manager.io"
object "{$meta,\"spec\":{\"type\":\"object\"}}" >"$work/crds/cert-manager.io/certificate_v1.json"
object "{$meta,\"spec\":{\"type\":\"integer\"}}" >"$work/crds/example.com/widget_v1.json"
commit_all "$work/crds"
DATREE_CATALOG_SHA=$(git -C "$work/crds" rev-parse HEAD)
export DATREE_CATALOG_SHA
# A later commit that accepts any spec: the check must use the pinned one.
object "{$meta,\"spec\":{}}" >"$work/crds/example.com/widget_v1.json"
commit_all "$work/crds"
git -C "$work/crds" config uploadpack.allowAnySHA1InWant true

export K8S_SCHEMA_REPO=file://$work/k8s CRD_SCHEMA_REPO=file://$work/crds

# manifest <root> <YAML>
manifest() {
  mkdir -p "$work/roots/$1"
  printf 'resources: [object.yaml]\n' >"$work/roots/$1/kustomization.yaml"
  printf '%s\n' "$2" >"$work/roots/$1/object.yaml"
}
manifest good '{apiVersion: v1, kind: ConfigMap, metadata: {name: a}, data: {k: v}}'
manifest bad '{apiVersion: v1, kind: ConfigMap, metadata: {name: a}, dada: {k: v}}'
manifest sops '{apiVersion: v1, kind: Secret, metadata: {name: a}, stringData: {k: v}, sops: {mac: x}}'
manifest widget '{apiVersion: example.com/v1, kind: Widget, metadata: {name: a}, spec: 3}'
manifest badwidget '{apiVersion: example.com/v1, kind: Widget, metadata: {name: a}, spec: three}'
manifest unknown '{apiVersion: example.org/v1, kind: Gadget, metadata: {name: a}}'
mkdir "$work/roots/broken"

pass=0
fail=0
# expect <name> <exit> <text the output must hold> <command...>
expect() {
  local name=$1 want=$2 text=$3 got=0 out
  shift 3
  out=$(cd "$work/roots" && "$@" 2>&1) || got=$?
  if [ "$got" -eq "$want" ] && grep -qF -- "$text" <<<"$out"; then
    pass=$((pass + 1))
    echo "ok   $name"
  else
    fail=$((fail + 1))
    echo "FAIL $name: exit $got (want $want), no \"$text\" in:"
    sed 's/^/     /' <<<"$out"
  fi
}

expect "a valid object passes" 0 "Valid: 1, Invalid: 0, Errors: 0, Skipped: 0" "$check" good
expect "a wrong field fails" 1 "'dada' not allowed" "$check" bad
expect "the sops field is removed first" 0 "Valid: 1," "$check" sops
expect "a custom resource is checked" 0 "Valid: 1," "$check" widget
expect "the CRD schemas come from the pinned commit" 1 "FAILED: badwidget" "$check" badwidget
expect "a kind without a schema is skipped" 0 "Skipped: 1" "$check" unknown
expect "a root after a failed one is still checked" 1 "--- good" "$check" bad good
expect "a failed root before a good one fails the run" 1 "FAILED: bad" "$check" bad good
expect "a root that does not build fails" 1 "FAILED: broken" "$check" good broken
expect "the summary names every failed root" 1 "FAILED: bad broken" "$check" bad good broken
expect "no root is an error" 2 "usage:" "$check"
expect "a Kubernetes version without schemas fails" 1 "no usable Deployment schema" \
  env KUBERNETES_VERSION=1.2.4 "$check" good
expect "a CRD catalog with another layout fails" 1 "no usable Certificate schema" \
  env "CRD_SCHEMA_REPO=file://$work/k8s" "DATREE_CATALOG_SHA=$(git -C "$work/k8s" rev-parse HEAD)" "$check" good
expect "a schema repository that stays unreachable fails" 128 "retry: attempt 2 failed" \
  env "K8S_SCHEMA_REPO=file://$work/gone" "$check" good
expect "an unreachable CRD repository fails" 128 "retry: attempt 2 failed" \
  env "CRD_SCHEMA_REPO=file://$work/gone" "$check" good

# Stand-ins for failures that the real tools do not produce on demand. The git one fails the first
# checkout, which is where a blob download would fail.
mkdir "$work/yq" "$work/git"
printf '#!/bin/sh\nexit 1\n' >"$work/yq/yq"
cat >"$work/git/git" <<STUB
#!/usr/bin/env bash
if [[ " \$* " == *" checkout "* ]] && [ ! -e "$work/git/refused" ]; then
  : >"$work/git/refused"
  exit 1
fi
exec "$(command -v git)" "\$@"
STUB
chmod +x "$work/yq/yq" "$work/git/git"
expect "a root whose sops field cannot be removed fails" 1 "FAILED: good" env "PATH=$work/yq:$PATH" "$check" good
expect "the script retries a refused checkout" 0 "retry: attempt 1 failed with exit 1" env "PATH=$work/git:$PATH" "$check" good

# flaky <failures>: fail that many times with status 7, then succeed. Prints the number of calls.
cat >"$work/flaky.sh" <<'STUB'
set -euo pipefail
. "$1/scripts/ci/retry.sh"
calls=0
slept=
sleep() { slept="$slept $1"; }
flaky() { calls=$((calls + 1)); [ "$calls" -gt "$1" ] || return 7; }
rc=0
retry flaky "$2" 2>/dev/null || rc=$?
echo "calls=$calls rc=$rc slept=$slept end"
STUB
expect "retry: no second call after a success" 0 "calls=1 rc=0" bash "$work/flaky.sh" "$root" 0
expect "retry: the last attempt can succeed" 0 "calls=3 rc=0" bash "$work/flaky.sh" "$root" 2
expect "retry: an empty delay list means one attempt" 0 "calls=1 rc=7" env RETRY_DELAYS= bash "$work/flaky.sh" "$root" 1
expect "retry: gives up with the command's status" 0 "calls=3 rc=7" bash "$work/flaky.sh" "$root" 3

expect "retry: three attempts, 5 and 15 seconds apart, by default" 0 "calls=3 rc=7 slept= 5 15 end" \
  env -u RETRY_DELAYS bash "$work/flaky.sh" "$root" 9

echo "--- $pass passed, $fail failed"
[ "$fail" -eq 0 ]
