#!/usr/bin/env bash
# kubeconform validates the HelmRelease custom resource, never the chart's own
# templates, so a chart whose templates reject our values passes every other job and
# fails only in-cluster after Flux applies it. kube-prometheus-stack 90.0.0 rejects this
# repo's values that way (2026-09-07, fixed in commit b46d0803).
#
# A release's postRenderers can also fail after its chart renders. immich 0.14.0 listed a new volume
# first, so a JSON patch `test` op on volume 0 failed in the cluster while this check passed
# (2026-12-19, fixed in commit 1e3be691). So this check applies them too.
#
# Every path that renders nothing must fail. A check that silently skips a chart and
# exits 0 is worse than no check, because it reads as proof the chart is fine.
set -euo pipefail

# shellcheck source=scripts/ci/retry.sh
. "$(dirname "${BASH_SOURCE[0]}")/retry.sh"

repo_root="${1:-.}"
cd "$repo_root" || exit 1

# Charts gate templates on the API versions and Kubernetes version the target cluster
# reports. If --api-versions omits monitoring.coreos.com/v1, traefik's servicemonitor.yaml
# aborts with "You have to deploy monitoring.coreos.com/v1 first" against a CRD the
# cluster does have.
KUBE_VERSION="${KUBERNETES_VERSION:-1.37.4}"
API_VERSIONS=(
  --api-versions monitoring.coreos.com/v1
  --api-versions monitoring.coreos.com/v1alpha1
)

tmp=$(mktemp -d)
trap 'rm -rf "$tmp"' EXIT

# Keep the repo list out of the caller's helm config: a run must not depend on, or
# mutate, whatever repos the operator happens to have registered locally.
export HELM_REPOSITORY_CONFIG="$tmp/repositories.yaml"
export HELM_REPOSITORY_CACHE="$tmp/cache"

# grep on the bare kind name, not "kind: HelmRelease", so a quoted or oddly spaced
# manifest still reaches yq. yq decides what is actually a HelmRelease.
candidates="$tmp/candidates"
grep -rl --include="*.yaml" --include="*.yml" -E "HelmRe(lease|pository)" \
  apps/ infrastructure/ monitoring/ > "$candidates" || {
  echo "ERROR: manifest discovery found nothing — the check proved nothing"
  exit 1
}

# A producer inside a process substitution cannot fail the script: set -e never sees
# its status. Every yq pass therefore writes to a file whose exit status is checked,
# so a malformed manifest fails the run instead of dropping out of the loop unseen.
# Keep the loop in the parent shell so its explicit failure terminates the script
# directly, rather than relying on pipefail to carry the status out of a subshell.
: > "$tmp/repos.raw"
while read -r f; do
  yq -N 'select(.kind == "HelmRepository") | .metadata.name + "|" + .spec.url' "$f" \
    >> "$tmp/repos.raw" || { echo "MALFORMED $f (yq could not parse it)"; exit 1; }
done < "$candidates"
sort -u "$tmp/repos.raw" > "$tmp/repos"

# For an OCI chart, helm writes "Pulled:" and "Digest:" lines to stderr before the error. A schema
# error names the bad value only on a later line. If no line starts with "Error:", for example
# after a panic, print everything.
helm_error() {
  awk '
    NF { line[++n] = $0 }
    /^Error:/ && !start { start = n }
    END {
      for (i = start ? start : 1; i <= n; i++) out = out (out == "" ? "" : " ") line[i]
      print out
    }' "$1"
}

# Each attempt truncates the error file, so it holds only the last attempt's error.
add_repo() { helm repo add --force-update "$1" "$2" >/dev/null 2>"$tmp/err"; }
pull_chart() {
  rm -rf "$tmp/chart"
  mkdir "$tmp/chart" || return 1
  helm pull "$1" --version "$2" --destination "$tmp/chart" >"$tmp/err" 2>&1
}

# post_render <manifest> <postRenderers JSON>: run each renderer on the output of the one before, as
# helm-controller does. Its default strategy, "combined", includes hooks, and so does `helm template`.
#
# Kustomize skips a patch whose target matches no object and still exits 0. A chart that renames a
# Deployment would then lose the patch without an error. So each patch with a target gets a probe
# build first: the patches before it, which can change what it selects, then an annotation in its
# place. A patch without a target needs no probe: kustomize fails if its object is missing.
post_render() {
  local in=$1 spec=$2 dir="$tmp/post" renderers patches i k target
  renderers=$(jq length "$spec") || return 1
  for ((i = 0; i < renderers; i++)); do
    rm -rf "$dir"
    mkdir -p "$dir" || return 1
    cp "$in" "$dir/in.yaml" || return 1
    patches=$(jq --argjson i "$i" '.[$i].kustomize.patches // [] | length' "$spec") || return 1
    for ((k = 0; k < patches; k++)); do
      target=$(jq -c --argjson i "$i" --argjson k "$k" '.[$i].kustomize.patches[$k].target' "$spec") || return 1
      [ "$target" != null ] || continue
      # $tmp is new in each run, so no annotation of the chart's own can equal it.
      jq --argjson i "$i" --argjson k "$k" --arg mark "$tmp" '.[$i].kustomize.patches | {resources: ["in.yaml"],
        patches: (.[:$k] + [{target: .[$k].target, patch: ({apiVersion: "v1", kind: "Probe",
          metadata: {name: "probe", annotations: {"ci-probe": $mark}}} | tojson)}])}' \
        "$spec" > "$dir/kustomization.yaml" || return 1
      kustomize build "$dir" > "$dir/probe.out" || return 1
      mark=$tmp yq -N 'select(.metadata.annotations.ci-probe == strenv(mark)) | .kind' \
        "$dir/probe.out" > "$dir/matched" || return 1
      if [ ! -s "$dir/matched" ]; then
        echo "Error: no rendered object matches patch target $target" >&2
        return 1
      fi
    done
    jq --argjson i "$i" '.[$i].kustomize | {resources: ["in.yaml"], patches: (.patches // []),
      images: (.images // [])}' "$spec" > "$dir/kustomization.yaml" || return 1
    kustomize build "$dir" > "$dir/final.out" || return 1
    cp "$dir/final.out" "$in" || return 1
  done
}

declare -A repo_url
while IFS='|' read -r name url; do
  [ -n "$name" ] || continue
  if [ -n "${repo_url[$name]:-}" ] && [ "${repo_url[$name]}" != "$url" ]; then
    # Two HelmRepositories share a name. Rendering would pick one arbitrarily and
    # report success against the wrong chart source.
    echo "COLLISION HelmRepository '$name' maps to both ${repo_url[$name]} and $url"
    exit 1
  fi
  repo_url["$name"]="$url"
done < "$tmp/repos"


rc=0
rendered=0
while read -r hr; do
  if ! yq -N 'select(.kind == "HelmRelease") | document_index' "$hr" > "$tmp/idx"; then
    echo "MALFORMED $hr (yq could not parse it)"
    rc=1
    continue
  fi
  # Pair each release with its own values by document index. A file holding two
  # HelmReleases would otherwise render both against the concatenation of both values.
  while read -r idx; do
    [ -n "$idx" ] || continue
    meta=$(yq -N "select(document_index == $idx) | .spec.chart.spec.chart + \"|\" + .spec.chart.spec.version + \"|\" + .spec.chart.spec.sourceRef.name" "$hr")
    IFS='|' read -r chart ver src <<< "$meta"
    if [ -z "$chart" ] || [ -z "$ver" ] || [ -z "$src" ]; then
      echo "INCOMPLETE $hr doc $idx (chart/version/sourceRef missing)"
      rc=1
      continue
    fi
    url="${repo_url[$src]:-}"
    if [ -z "$url" ]; then
      echo "UNRESOLVED $hr doc $idx (HelmRepository '$src' not found)"
      rc=1
      continue
    fi
    # Patch targets name objects, and charts build those names from the release name. These are
    # Flux's defaults.
    release=$(yq -N "select(document_index == $idx) | .spec.releaseName // ([.spec.targetNamespace, .metadata.name] | map(select(. != null)) | join(\"-\"))" "$hr")
    namespace=$(yq -N "select(document_index == $idx) | .spec.targetNamespace // .metadata.namespace // \"default\"" "$hr")
    yq -N "select(document_index == $idx) | .spec.values" "$hr" > "$tmp/values.yaml"
    yq -N -o=json "select(document_index == $idx) | .spec.postRenderers // []" "$hr" > "$tmp/post.json"
    if [ "${url#oci://}" != "$url" ]; then
      target="$url/$chart"
    elif retry add_repo "chk-$src" "$url"; then
      target="chk-$src/$chart"
    else
      echo "REPOADD $chart@$ver -> $(grep -m1 . "$tmp/err")"
      rc=1
      continue
    fi
    # If only one action disables schema validation, keep checking. A cluster rebuild runs install,
    # and an existing release runs upgrade.
    schema_args=()
    note=""
    # Compare the fields in bash: yq's "and" also prints a result for each document the select drops.
    schema_off=$(yq -N "select(document_index == $idx) | (.spec.install, .spec.upgrade) | .disableSchemaValidation" "$hr")
    if [ "$schema_off" = $'true\ntrue' ]; then
      schema_args=(--skip-schema-validation)
      note=" (values schema not checked: disableSchemaValidation is set)"
    fi
    # Pull first, so that the retries cover only the download: a render error is final.
    if retry pull_chart "$target" "$ver" &&
      helm template "$release" "$tmp/chart"/*.tgz --namespace "$namespace" \
      --kube-version "$KUBE_VERSION" "${API_VERSIONS[@]}" "${schema_args[@]}" \
      -f "$tmp/values.yaml" >"$tmp/out.yaml" 2>"$tmp/err" &&
      post_render "$tmp/out.yaml" "$tmp/post.json" 2>>"$tmp/err"; then
      patches=$(jq '[.[].kustomize.patches // [] | length] | add // 0' "$tmp/post.json")
      [ "$patches" -eq 0 ] || note+=" ($patches postRenderer patch(es) applied)"
      echo "OK   $chart@$ver$note"
    else
      echo "FAIL $chart@$ver -> $(helm_error "$tmp/err")"
      rc=1
    fi
    rendered=$((rendered + 1))
  done < "$tmp/idx"
done < "$candidates"

if [ "$rendered" -eq 0 ]; then
  echo "ERROR: no HelmRelease rendered — the check proved nothing"
  exit 1
fi

echo "--- rendered $rendered chart(s), exit $rc"
exit $rc
