#!/usr/bin/env bash
# Checks six conventions in the YAML files in git, outside agents/:
#
# | Gate | Rule |
# |---|---|
# | helmrelease-remediation | a HelmRelease sets a non-zero upgrade.remediation.retries (negative means unlimited), or upgrade.strategy.name RetryOnFailure |
# | deployment-revision-history | a Deployment sets revisionHistoryLimit: 2. `flux install --export` regenerates clusters/flux-system/gotk-components.yaml, so its controllers get the field from a patch: the check renders clusters/flux-system with kustomize and reads the result |
# | job-ttl-and-force | a Job sets ttlSecondsAfterFinished and the kustomize.toolkit.fluxcd.io/force: enabled annotation |
# | ratelimit-period | a Traefik Middleware with rateLimit sets period; without it, average counts per second |
# | kustomization-fields | a kustomization.yaml, kustomization.yml or Kustomization file has no commonLabels, namePrefix or nameSuffix |
# | vendored-selectors | no VMRule or PrometheusRule expr, and no expr, query or definition string in a dashboard (a ConfigMap labelled grafana_dashboard: "1", the label the Grafana sidecar loads), matches the label job="kubelet", job="kube-state-metrics" or any metrics_path matcher; this cluster renames both jobs, and the VictoriaMetrics operator never sets metrics_path |
#
# The check skips objects that a Helm chart renders. It needs yq, and kustomize for the Flux controllers.
#
# yq exits 1 on an error in the first, a middle or the last document (probed on v4.54.3); jq
# would hide an error on any input but the last (.claude/review-invariants.md, Shell). A gate that
# checks zero objects fails, and each kind-based count must equal the number of `kind:` lines that
# git grep finds in the same files. Every yq output line starts from a field:
# `select(...) | "literal"` prints the literal even for a document the select drops.
#
# Usage: check-manifest-conventions.sh [repo-root] [gate ...]
# Exit 0 if every selected gate passes, 1 if one fails, 2 on a setup error.
set -euo pipefail

root=${1:-$(git rev-parse --show-toplevel)}
shift || true
cd "$root"

command -v yq >/dev/null || {
  echo "yq required" >&2
  exit 2
}

listing=$(mktemp)
trap 'rm -f "$listing"' EXIT
# A file, not process substitution, so a failed listing stops the run instead of yielding a short list.
if ! git ls-files -z -- '*.yaml' '*.yml' 'Kustomization' '*/Kustomization' ':!agents' >"$listing"; then
  echo "setup: git ls-files failed" >&2
  exit 2
fi
mapfile -d '' files <"$listing"
[ "${#files[@]}" -gt 0 ] || {
  echo "setup: git ls-files found no YAML" >&2
  exit 2
}

# One parse error would fail every gate with a generic message, so name the file first.
if ! yq e 'true' "${files[@]}" >/dev/null 2>&1; then
  bad_parse=0
  for f in "${files[@]}"; do
    if ! err=$(yq e 'true' "$f" 2>&1 >/dev/null); then
      echo "::error file=$f::yq could not parse the file: ${err%%$'\n'*}"
      bad_parse=1
    fi
  done
  [ "$bad_parse" -eq 1 ] || echo "setup: yq failed on the file set but on no single file" >&2
  exit 2
fi

# Rows are `file | id | bad`, one per checked object; bad is true or false.
# Each call runs inside "$(...)" as an argument, where set -e does not fire, so a yq failure
# prints a line that report rejects as malformed, which exits 2.
rows() {
  yq e -N "$1" "${files[@]}" || echo "yq failed with exit $?"
}

# kind_lines <kind> [pathspec ...]: independent count of top-level `kind:` lines, quoted or not,
# with or without a trailing comment. Call it in an assignment, so its exit 2 stops the run.
kind_lines() {
  local kind=$1 out rc=0
  shift
  out=$(git grep -h -E "^kind:[[:space:]]*[\"']?${kind}[\"']?[[:space:]]*(#.*)?\$" -- "${files[@]}" "$@") || rc=$?
  case $rc in
    0) ;;
    1) out="" ;;
    *)
      echo "setup: git grep failed with exit $rc" >&2
      exit 2
      ;;
  esac
  grep -c . <<<"$out" || true
}

rc=0
# report <gate> <rows> [expected-count]
report() {
  local gate=$1 rowtext=$2 want=${3:-} checked bad lines
  lines=$(grep . <<<"$rowtext" || true)
  checked=$(grep -c . <<<"$lines" || true)
  # A here-string of an empty value is one blank line, so test only non-empty output.
  if [ -n "$lines" ] && grep -v -q -E '^[^|]+ \| .* \| (true|false)$' <<<"$lines"; then
    echo "setup: $gate produced a row that is not 'file | id | bool':" >&2
    grep -v -E '^[^|]+ \| .* \| (true|false)$' <<<"$lines" | head -3 >&2
    exit 2
  fi
  if [ "$checked" -eq 0 ]; then
    echo "::error::$gate checked 0 objects; its selector matches nothing"
    rc=1
    return
  fi
  if [ -n "$want" ] && [ "$checked" -ne "$want" ]; then
    echo "::error::$gate checked $checked objects, but grep finds $want"
    rc=1
    return
  fi
  bad=$(grep -E ' \| true$' <<<"$lines" || true)
  if [ -n "$bad" ]; then
    while IFS= read -r line; do
      local f=${line%% | *} rest=${line#* | }
      echo "::error file=$f::$gate: ${rest% | true}"
    done <<<"$bad"
    rc=1
  fi
  echo "$gate: checked $checked, failed $(grep -c . <<<"$bad" || true)"
}

gate_helmrelease_remediation() {
  local want
  want=$(kind_lines HelmRelease)
  report helmrelease-remediation "$(rows 'select(tag == "!!map" and .kind == "HelmRelease")
    | filename + " | " + (.metadata.name // "") + " needs a non-zero upgrade.remediation.retries or upgrade.strategy.name RetryOnFailure | "
      + ((((.spec.upgrade.remediation.retries // 0) != 0) or .spec.upgrade.strategy.name == "RetryOnFailure") | not | tostring)')" \
    "$want"
}

gate_deployment_revision_history() {
  local want gen=clusters/flux-system/gotk-components.yaml dir=clusters/flux-system
  local file_rows gen_rows="" ids="" rendered="" name ns line ok has bad
  want=$(kind_lines Deployment)
  # yq compares "2" == 2 as true.
  file_rows=$(rows 'select(tag == "!!map" and .kind == "Deployment" and filename != "'"$gen"'")
    | filename + " | " + (.metadata.name // "") + " needs revisionHistoryLimit: 2, has " + (.spec.revisionHistoryLimit // "none" | tostring) + " | "
      + (((.spec.revisionHistoryLimit | tag) != "!!int" or .spec.revisionHistoryLimit != 2) | tostring)')
  if grep -qxF "$gen" <<<"$(printf '%s\n' "${files[@]}")"; then
    ids=$(yq e -N 'select(tag == "!!map" and .kind == "Deployment") | .metadata.name + " " + (.metadata.namespace // "-")' "$gen") || exit 2
    if [ -f "$dir/kustomization.yaml" ] || [ -f "$dir/kustomization.yml" ] || [ -f "$dir/Kustomization" ]; then
      command -v kustomize >/dev/null || {
        echo "kustomize required" >&2
        exit 2
      }
      rendered=$(kustomize build "$dir" | yq e -N 'select(.kind == "Deployment")
        | .metadata.name + " " + (.metadata.namespace // "-") + " "
          + (((.spec.revisionHistoryLimit | tag) == "!!int" and .spec.revisionHistoryLimit == 2) | tostring) + " "
          + (.spec.revisionHistoryLimit // "none" | tostring)') || {
        echo "setup: kustomize build $dir failed" >&2
        exit 2
      }
    fi
    while read -r name ns; do
      [ -n "$name" ] || continue
      line=$(awk -v n="$name" -v s="$ns" '$1 == n && $2 == s { print $3 " " $4 }' <<<"$rendered")
      ok=${line%% *}
      has=${line#* }
      bad=true
      if [ "$ok" = true ]; then bad=false; fi
      gen_rows+="$gen | $name renders from $dir with revisionHistoryLimit ${has:-none}, needs the integer 2 | $bad"$'\n'
    done <<<"$ids"
  fi
  report deployment-revision-history "$file_rows"$'\n'"$gen_rows" "$want"
}

gate_job_ttl_and_force() {
  local want
  want=$(kind_lines Job)
  report job-ttl-and-force "$(rows 'select(tag == "!!map" and .kind == "Job")
    | filename + " | " + (.metadata.name // "") + " needs ttlSecondsAfterFinished and kustomize.toolkit.fluxcd.io/force: enabled | "
      + ((.spec.ttlSecondsAfterFinished == null or .metadata.annotations["kustomize.toolkit.fluxcd.io/force"] != "enabled") | tostring)')" \
    "$want"
}

gate_ratelimit_period() {
  report ratelimit-period "$(rows 'select(tag == "!!map" and .kind == "Middleware" and .spec.rateLimit != null)
    | filename + " | " + (.metadata.name // "") + " sets rateLimit without period, so average counts per second | "
      + (.spec.rateLimit.period == null | tostring)')"
}

gate_kustomization_fields() {
  report kustomization-fields "$(rows 'select(tag == "!!map" and (filename | test("(^|/)(kustomization\.ya?ml|Kustomization)$")))
    | filename + " | sets commonLabels, namePrefix or nameSuffix; commonLabels rewrites immutable selectors (use the labels transformer with includeSelectors: false), and the name transformers miss custom-resource refs | "
      + ((has("commonLabels") or has("namePrefix") or has("nameSuffix")) | tostring)')"
}

gate_vendored_selectors() {
  # One global scan reads #-comments and string literals as whole tokens, so a matcher starts
  # only at a real { or ,. Whitespace and whole comments, newline included, may sit before the
  # label, the operator and the value.
  # PromQL anchors a regex matcher and uses RE2, the engine behind yq's test; the check adds ^ and $.
  # A regex value fails if it matches the whole job name and also contains it, so .* passes.
  # PromQL decodes Go escapes in a quoted value. If a quoted job value with = or =~ holds an
  # escape other than \\, \" or \', the matcher fails.
  local str='"(?:[^"\\]|\\.)*"|'"'"'(?:[^'"'"'\\]|\\.)*'"'"'|`[^`]*`'
  local gap='(?:\s|#[^\n]*\n)*'
  local -x TOKEN='#[^\n]*|'"$str"'|[{,]'"$gap"'(?P<label>job|metrics_path)'"$gap"'(?P<op>=~|!~|!=|=)'"$gap"'(?P<lit>'"$str"')'
  local -x UNESC='\\([\\"'"'"'])' SAFE_ESC='\\[\\"'"'"']' BACKSLASH='\\'
  # No output may follow the select: yq prints a literal or variable after a select that drops.
  local upstream='([capture(strenv(TOKEN); "g") | select(.label != null)
      | .label as $label | .op as $op | .lit as $l | ($l | sub("^.(.*).$"; "${1}")) as $raw
      | (if ($l | test("^`")) then $raw else ($raw | sub(strenv(UNESC); "${1}")) end) as $v
      | select($label == "metrics_path"
        or (($op == "=" or $op == "=~") and ($l | test("^`") | not) and ($raw | sub(strenv(SAFE_ESC); "") | test(strenv(BACKSLASH))))
        or ($op == "=" and ($v == "kubelet" or $v == "kube-state-metrics"))
        or ($op == "=~" and ((($v | contains("kubelet")) and ("kubelet" | test("^(?:" + $v + ")$")))
          or (($v | contains("kube-state-metrics")) and ("kube-state-metrics" | test("^(?:" + $v + ")$"))))))]
      | length > 0)'
  local msg="matches an upstream job or metrics_path label, or uses an escape the check does not decode"
  report vendored-selectors "$(rows '
    (select(tag == "!!map" and (.kind == "VMRule" or .kind == "PrometheusRule"))
      | .spec.groups[].rules[] | select(has("expr"))
      | filename + " | rule " + (.alert // .record // "") + " '"$msg"' | "
        + (.expr | tostring | '"$upstream"' | tostring)),
    (select(tag == "!!map" and .kind == "ConfigMap" and .metadata.labels.grafana_dashboard == "1" and has("data"))
      | filename as $f | .data | to_entries | .[] | select(.key | test("\.json$"))
      | .key as $k | .value | from_json | .. | select(tag == "!!map")
      | ((select(has("expr")) | .expr), (select(has("query")) | .query), (select(has("definition")) | .definition))
      | select(tag == "!!str")
      | $f + " | dashboard " + $k + " query '"$msg"': " + sub("\s+"; " ") + " | "
        + ('"$upstream"' | tostring))')"
}

all=(helmrelease_remediation deployment_revision_history job_ttl_and_force ratelimit_period kustomization_fields vendored_selectors)
sel=("$@")
[ "${#sel[@]}" -gt 0 ] || sel=("${all[@]}")
for g in "${sel[@]}"; do
  "gate_$g"
done
exit "$rc"
