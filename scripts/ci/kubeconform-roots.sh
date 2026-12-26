#!/usr/bin/env bash
# Validate each Kustomize root against the Kubernetes and CRD schemas.
#
# kubeconform can fetch schemas itself, with many requests to raw.githubusercontent.com. That host
# refuses some of them on GitHub's runners, so this script fetches each schema repository once, with
# git, and validates from disk.
#
# Usage: kubeconform-roots.sh <root>...
# Env: KUBERNETES_VERSION, DATREE_CATALOG_SHA; K8S_SCHEMA_REPO and CRD_SCHEMA_REPO for the tests.
set -euo pipefail

: "${KUBERNETES_VERSION:?}" "${DATREE_CATALOG_SHA:?}"
[ "$#" -gt 0 ] || {
  echo "usage: kubeconform-roots.sh <root>..." >&2
  exit 2
}
# shellcheck source=scripts/ci/retry.sh
. "$(dirname "${BASH_SOURCE[0]}")/retry.sh"

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Without a limit, a stalled transfer hangs until the job times out and is never retried.
fetch() { git -C "$1" -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 fetch -q --depth 1 "${@:2}"; }
# With blob:none, checkout downloads the files, so it needs a retry too.
checkout() { git -C "$1" -c http.lowSpeedLimit=1000 -c http.lowSpeedTime=30 checkout -q FETCH_HEAD; }

k8s_dir=v${KUBERNETES_VERSION}-standalone-strict
git init -q "$tmp/k8s"
git -C "$tmp/k8s" remote add origin "${K8S_SCHEMA_REPO:-https://github.com/yannh/kubernetes-json-schema}"
# The repository holds every Kubernetes version, so take the files of one.
git -C "$tmp/k8s" sparse-checkout set --cone "$k8s_dir"
retry fetch "$tmp/k8s" --filter=blob:none origin master
retry checkout "$tmp/k8s"

git init -q "$tmp/crds"
git -C "$tmp/crds" remote add origin "${CRD_SCHEMA_REPO:-https://github.com/datreeio/CRDs-catalog}"
retry fetch "$tmp/crds" origin "$DATREE_CATALOG_SHA"
retry checkout "$tmp/crds"

check() {
  kubeconform -strict -ignore-missing-schemas -summary \
    -kubernetes-version "$KUBERNETES_VERSION" \
    -schema-location "$tmp/k8s/{{.NormalizedKubernetesVersion}}-standalone{{.StrictSuffix}}/{{.ResourceKind}}{{.KindSuffix}}.json" \
    -schema-location "$tmp/crds/{{.Group}}/{{.ResourceKind}}_{{.ResourceAPIVersion}}.json"
}

# -ignore-missing-schemas tolerates a CRD without a schema. It would also skip every object, and
# pass, if a repository lacked this Kubernetes version or if either path above stopped matching the
# repository's layout. So a wrong object of each repository must be rejected first.
# It does not notice one missing schema among many.
# must_reject <apiVersion> <kind> <schema repository>
must_reject() {
  local out
  out=$(check <<<"{apiVersion: $1, kind: $2, metadata: {name: probe}, spec: 3}" 2>&1) || true
  grep -q 'Invalid: 1,' <<<"$out" || {
    echo "ERROR: no usable $2 schema from $3 (Kubernetes $KUBERNETES_VERSION, catalog $DATREE_CATALOG_SHA): $out"
    exit 1
  }
}
must_reject apps/v1 Deployment yannh/kubernetes-json-schema
must_reject cert-manager.io/v1 Certificate datreeio/CRDs-catalog

# SOPS-encrypted Secrets carry a top-level sops: field that the schemas reject, so remove it.
validate() {
  kustomize build --enable-helm "$1" >"$tmp/built.yaml" || return 1
  yq eval 'del(.sops)' "$tmp/built.yaml" >"$tmp/plain.yaml" || return 1
  check <"$tmp/plain.yaml"
}

failed=()
for root in "$@"; do
  echo "--- $root"
  validate "$root" || failed+=("$root")
done
[ "${#failed[@]}" -eq 0 ] || {
  echo "FAILED: ${failed[*]}"
  exit 1
}
