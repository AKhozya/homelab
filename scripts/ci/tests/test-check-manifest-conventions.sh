#!/usr/bin/env bash
# The fixtures are stored copies of real repo files, some trimmed, so a valid change to a live
# file cannot break a test. Their .fixture suffix keeps the check run on the repo from reading them.
# If an edit matches zero or several places, the case fails, so a test cannot pass on an unedited file.
#
# Usage: test-check-manifest-conventions.sh [repo-root]
set -euo pipefail

root=$(cd "${1:-$(git rev-parse --show-toplevel)}" && pwd)
check=$root/scripts/ci/check-manifest-conventions.sh
fixtures=$root/scripts/ci/tests/fixtures/manifest-conventions
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
# If TMPDIR is inside a repo, a case without .git would otherwise find and stage that repo.
export GIT_CEILING_DIRECTORIES=$work

pass=0
fail=0
case_dir=""

# new_repo [path ...]: a git repo holding the named fixtures, by repo path (default: all of them).
new_repo() {
  case_dir=$(mktemp -d "$work/case.XXXXXX")
  git -C "$case_dir" init -q
  local paths=("$@") f
  if [ "${#paths[@]}" -eq 0 ]; then
    mapfile -t paths < <(cd "$fixtures" && find . -name '*.fixture' | sed -e 's|^\./||' -e 's|\.fixture$||')
    wait "$!" || exit
  fi
  for f in "${paths[@]}"; do
    mkdir -p "$case_dir/$(dirname "$f")"
    cp "$fixtures/$f.fixture" "$case_dir/$f"
  done
}

# edit <file> <old> <new>: replace a literal that occurs exactly once.
edit() {
  python3 -I -c '
import sys
p, old, new = sys.argv[1:4]
s = open(p).read()
n = s.count(old)
if n != 1:
    sys.exit(f"edit: {old!r} occurs {n} times in {p}")
open(p, "w").write(s.replace(old, new))
' "$case_dir/$1" "$2" "$3"
}

add() {
  mkdir -p "$case_dir/$(dirname "$1")"
  printf '%s' "$2" >"$case_dir/$1"
}

# expect <name> <exit> <substring or ""> <gate ...>
expect() {
  local name=$1 want=$2 needle=$3 got out
  shift 3
  if [ -d "$case_dir/.git" ]; then
    git -C "$case_dir" add -A
  fi
  set +e
  out=$("$check" "$case_dir" "$@" 2>&1)
  got=$?
  set -e
  if [ "$got" -eq "$want" ] && { [ -z "$needle" ] || grep -qF -- "$needle" <<<"$out"; }; then
    pass=$((pass + 1))
    echo "ok   $name"
  else
    fail=$((fail + 1))
    echo "FAIL $name: exit $got (want $want), output:"
    sed 's/^/     /' <<<"$out"
  fi
}

dash=monitoring/configs/grafana-dashboards/cnpg-dashboard.yaml
rules=monitoring/configs/victoria-metrics/vmrules.yaml
flux=clusters/flux-system/kustomization.yaml
up_kubelet='expr: up{job="kube-prometheus-stack-kubelet"} == 0'
target=$'      kind: Deployment\n      name: ".*-controller$"'
unpatched="source-controller renders from clusters/flux-system with revisionHistoryLimit none, needs the integer 2"

new_repo
expect "all gates pass on the unchanged fixtures" 0 "" \
  helmrelease_remediation deployment_revision_history job_ttl_and_force \
  ratelimit_period kustomization_fields vendored_selectors

# HelmRelease
new_repo
edit apps/immich/release.yaml "name: RetryOnFailure" "name: RemediateOnFailure"
expect "HelmRelease without retries or RetryOnFailure fails" 1 "immich needs a non-zero" helmrelease_remediation

new_repo
edit infrastructure/configs/databases/couchdb/release.yaml $'  upgrade:\n    remediation:\n      retries: 3' $'  upgrade:\n    remediation:\n      retries: 0'
expect "HelmRelease with upgrade retries 0 fails" 1 "couchdb needs a non-zero" helmrelease_remediation

new_repo
edit infrastructure/configs/databases/couchdb/release.yaml $'  upgrade:\n    remediation:\n      retries: 3' $'  upgrade:\n    remediation:\n      retries: -1'
expect "HelmRelease with unlimited retries (-1) passes" 0 "" helmrelease_remediation

# Deployment
new_repo
edit apps/mealie/deployment.yaml "revisionHistoryLimit: 2" "revisionHistoryLimit: 3"
expect "Deployment with revisionHistoryLimit 3 fails" 1 "has 3" deployment_revision_history

new_repo
edit apps/mealie/deployment.yaml "revisionHistoryLimit: 2" "revisionHistoryLimit: 1"
expect "Deployment with revisionHistoryLimit 1 fails" 1 "has 1" deployment_revision_history

new_repo
edit apps/mealie/deployment.yaml "revisionHistoryLimit: 2" 'revisionHistoryLimit: "2"'
expect "Deployment with the string \"2\" fails" 1 "has 2" deployment_revision_history

new_repo
edit apps/mealie/deployment.yaml "  revisionHistoryLimit: 2"$'\n' ""
expect "Deployment without revisionHistoryLimit fails" 1 "has none" deployment_revision_history

new_repo
expect "a Flux controller passes if the rendered kustomization sets 2" 0 "checked 3, failed 0" deployment_revision_history

new_repo
edit "$flux" "        value: 2" "        value: 3"
expect "a Flux controller fails if the patch sets another value" 1 "checked 3, failed 2" deployment_revision_history

new_repo
edit "$flux" "$target" $'      kind: Deployment\n      name: helm-controller'
expect "a Flux controller fails if the patch target misses it" 1 "$unpatched" deployment_revision_history

new_repo
edit "$flux" "$target" $'      kind: Deployment\n      name: helm-controller'
expect "only the controller the patch misses fails" 1 "checked 3, failed 1" deployment_revision_history

new_repo
edit "$flux" "$target" $'      kind: Deployment\n      name: controller'
expect "a Flux controller fails if the target matches only part of its name" 1 "$unpatched" deployment_revision_history

new_repo
edit "$flux" "$target" $'      kind: Deployment\n      namespace: monitoring\n      name: ".*-controller$"'
expect "a Flux controller fails if the target names another namespace" 1 "$unpatched" deployment_revision_history

new_repo
edit "$flux" "$target" $'      kind: Deployment\n      name: helm-controller\n    patch: |-\n      - op: add\n        path: /spec/revisionHistoryLimit\n        value: 2\n  - target:\n      kind: Deployment\n      name: source-controller'
expect "each Flux controller passes if a different patch covers it" 0 "checked 3, failed 0" deployment_revision_history

new_repo
edit "$flux" "        value: 2" '        value: "2"'
expect "a Flux controller fails if the patch sets the string \"2\"" 1 "checked 3, failed 2" deployment_revision_history

for alt in Kustomization kustomization.yml; do
  new_repo
  mv "$case_dir/$flux" "$case_dir/clusters/flux-system/$alt"
  expect "kustomize renders a Flux kustomization named $alt" 0 "checked 3, failed 0" deployment_revision_history
done

new_repo
edit "$flux" "  - gotk-sync.yaml" $'  - gotk-sync.yaml\n  - other-namespace.yaml'
add clusters/flux-system/other-namespace.yaml $'apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: source-controller\n  namespace: other\nspec:\n  revisionHistoryLimit: 2\n  template:\n    spec: {}\n'
expect "a same-named Deployment in another namespace does not confuse the lookup" 0 "checked 4, failed 0" deployment_revision_history

new_repo apps/mealie/deployment.yaml clusters/flux-system/gotk-components.yaml
expect "a Flux controller fails if the kustomization is missing" 1 "$unpatched" deployment_revision_history

new_repo
edit "$flux" "      - op: add"$'\n'"        path: /spec/revisionHistoryLimit" "      - op: bogus"$'\n'"        path: /spec/revisionHistoryLimit"
expect "a kustomization that kustomize cannot build is a setup error" 2 "setup: kustomize build clusters/flux-system failed" deployment_revision_history

new_repo
add clusters/flux-system/extra-deployment.yaml $'apiVersion: apps/v1\nkind: Deployment\nmetadata:\n  name: extra\nspec: {}\n'
expect "a hand-written Deployment in clusters/flux-system is checked" 1 "extra needs revisionHistoryLimit: 2, has none" deployment_revision_history

# Job
new_repo
edit apps/mealie/user-provision-job.yaml "  ttlSecondsAfterFinished: 86400"$'\n' ""
expect "Job without a TTL fails" 1 "mealie-user-provision needs ttlSecondsAfterFinished" job_ttl_and_force

new_repo
edit apps/mealie/user-provision-job.yaml "kustomize.toolkit.fluxcd.io/force: enabled" "kustomize.toolkit.fluxcd.io/force: disabled"
expect "Job without force: enabled fails" 1 "mealie-user-provision needs" job_ttl_and_force

# Middleware
new_repo
edit infrastructure/configs/traefik-middlewares/rate-limit-standard-middleware.yaml "    period: 1m"$'\n' ""
expect "rate-limit Middleware without period fails" 1 "without period" ratelimit_period

# Kustomization
new_repo
edit apps/mealie/kustomization.yaml $'\nresources:' $'\ncommonLabels:\n  team: x\nresources:'
expect "kustomization with commonLabels fails" 1 "commonLabels, namePrefix or nameSuffix" kustomization_fields

new_repo
edit apps/mealie/kustomization.yaml $'\nresources:' $'\nnameSuffix: -x\nresources:'
expect "kustomization with nameSuffix fails" 1 "commonLabels, namePrefix or nameSuffix" kustomization_fields

new_repo
add apps/other/Kustomization $'namePrefix: x-\nresources: []\n'
expect "an extensionless Kustomization file is checked" 1 "apps/other/Kustomization::kustomization-fields" kustomization_fields

# Vendored selectors
new_repo
edit "$rules" "$up_kubelet" 'expr: up{job="kubelet"} == 0'
expect "VMRule with job=\"kubelet\" fails" 1 "matches an upstream job or metrics_path label" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" "expr: up{job='kube-state-metrics'} == 0"
expect "VMRule with a single-quoted job fails" 1 "matches an upstream job or metrics_path label" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" 'expr: up{job=~"kubelet|node-exporter"} == 0'
expect "VMRule with the job first in a regex alternation fails" 1 "matches an upstream job or metrics_path label" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" 'expr: up{job=~"node-exporter|kubelet"} == 0'
expect "VMRule with the job last in a regex alternation fails" 1 "matches an upstream job or metrics_path label" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" 'expr: up{job=~"(node-exporter|kubelet)"} == 0'
expect "VMRule with the job inside a regex group fails" 1 "matches an upstream job or metrics_path label" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" 'expr: up{job = `kubelet`} == 0'
expect "VMRule with a backtick-quoted job fails" 1 "matches an upstream job or metrics_path label" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" 'expr: up{job=~"kube-state-metrics"} == 0'
expect "VMRule with kube-state-metrics in a regex matcher fails" 1 "matches an upstream job or metrics_path label" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" 'expr: up{job=~"kubelet-extra|kube"} == 0'
expect "VMRule whose regex matches only part of the job name passes" 0 "" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" 'expr: up{job=~"kubelet\\b"} == 0'
expect "VMRule with an escaped backslash in a quoted regex fails" 1 "matches an upstream job or metrics_path label" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" 'expr: up{job=~`kubelet\\b`} == 0'
expect "VMRule with two backslashes in a backtick regex passes" 0 "" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" "expr: up{note='job=~\"(node-exporter|kubelet)\"'} == 0"
expect "VMRule with a job matcher inside another label's value passes" 0 "" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" 'expr: up{job=~"node[|kubelet|]"} == 0'
expect "VMRule with pipes inside a character class passes" 0 "" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" 'expr: up{job=~".*"} == 0'
expect "VMRule with a wildcard job matcher passes" 0 "" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" 'expr: up{job="kubelet|node-exporter"} == 0'
expect "VMRule with a pipe in an equality matcher passes" 0 "" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" "expr: up{job=\"kube-prometheus-stack-kubelet\", metrics_path='/metrics/cadvisor'} == 0"
expect "VMRule with a metrics_path matcher fails" 1 "matches an upstream job or metrics_path label" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" "expr: up{note='a,job=\"',job=\"kubelet\"} == 0"
expect "VMRule with a comma inside another label's value still finds the job matcher" 1 "matches an upstream job" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" $'expr: |\n            up{ # scrape target\n              job="kubelet"} == 0'
expect "VMRule with a comment before the job matcher fails" 1 "matches an upstream job" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" $'expr: |\n            up{ # scrape target\n              metrics_path="/metrics/cadvisor"} == 0'
expect "VMRule with a comment before a metrics_path matcher fails" 1 "matches an upstream job" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" $'expr: |\n            up{ # job="kubelet"\n              instance="api"} == 0'
expect "VMRule with a job matcher inside a comment in the selector passes" 0 "" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" $'expr: |\n            up{metrics_path= # scrape endpoint\n              "/metrics/cadvisor"} == 0'
expect "VMRule with a comment between the operator and the value fails" 1 "matches an upstream job" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" $'expr: |\n            up{job # scrape job\n              ="kubelet"} == 0'
expect "VMRule with a comment between the label and the operator fails" 1 "matches an upstream job" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" $'expr: |\n            up{job="kube-prometheus-stack-kubelet"} == 0 # ,job="kubelet"'
expect "VMRule with a job matcher inside a comment passes" 0 "" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" "expr: 'up{job=\"kub\\x65let\"} == 0'"
expect "VMRule with a hex escape in a job value fails" 1 "uses an escape the check does not decode" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" 'expr: up{job=~"node-exporter\\d"} == 0'
expect "VMRule with an escaped backslash in a quoted regex for another job passes" 0 "" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" 'expr: up{job=~`node-exporter\d`} == 0'
expect "VMRule with a backslash in a backtick regex passes" 0 "" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" 'expr: up{job!="kubelet"} == 0'
expect "VMRule with a negative job matcher passes" 0 "" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" 'expr: up{note="metrics_path=x"} == 0'
expect "VMRule with metrics_path= inside another label's value passes" 0 "" vendored_selectors

new_repo
edit "$rules" "$up_kubelet" 'expr: up{exported_job="kubelet"} == 0'
expect "VMRule with exported_job=\"kubelet\" passes" 0 "" vendored_selectors

new_repo
edit "$dash" 'container_resource_requests{job=\"kube-prometheus-stack-kube-state-metrics\",  namespace' 'container_resource_requests{job=\"kube-state-metrics\",  namespace'
expect "dashboard panel query with job=\"kube-state-metrics\" fails" 1 "dashboard cnpg-dashboard.json query" vendored_selectors

new_repo
edit "$dash" '"definition":"label_values(controller_runtime_webhook_requests_total{webhook=\"/mutate-postgresql-cnpg-io-v1-cluster\"},namespace)"' '"definition":"label_values(kube_pod_info{job=\"kube-state-metrics\"},namespace)"'
expect "dashboard variable definition with job=\"kube-state-metrics\" fails" 1 "label_values(kube_pod_info" vendored_selectors

new_repo
edit "$dash" '{"title":"CloudNativePG",' '{"title":"CloudNativePG","description":"job=\"kubelet\" returns no series here",'
expect "dashboard description that names job=\"kubelet\" passes" 0 "" vendored_selectors

new_repo
add apps/other/config.yaml $'apiVersion: v1\nkind: ConfigMap\nmetadata:\n  name: app-config\ndata:\n  config.json: \'{"query": "up{job=\\"kubelet\\"}"}\'\n'
expect "a ConfigMap without the grafana_dashboard label is not a dashboard" 0 "" vendored_selectors

# Guards
new_repo apps/mealie/deployment.yaml
expect "a gate that checks zero objects fails" 1 "checked 0 objects" helmrelease_remediation

new_repo apps/mealie/user-provision-job.yaml
edit apps/mealie/user-provision-job.yaml $'\nkind: Job\n' $'\nkind: "Job" # quoted\n'
expect "a quoted kind with a comment still counts" 0 "checked 1, failed 0" job_ttl_and_force

new_repo apps/mealie/user-provision-job.yaml
add apps/extra/flow-job.yaml '{"apiVersion": "batch/v1", "kind": "Job", "metadata": {"name": "flow"}, "spec": {"ttlSecondsAfterFinished": 60}}'
expect "a count that differs from the kind: lines fails" 1 "but grep finds" job_ttl_and_force

new_repo apps/mealie/user-provision-job.yaml
add apps/extra/broken.yaml $'kind: Job\nmetadata: [unclosed\n'
expect "an unparseable YAML file is a setup error" 2 "::error file=apps/extra/broken.yaml::yq could not parse" job_ttl_and_force

new_repo apps/mealie/user-provision-job.yaml node-maintenance/ansible/phase1.yml
expect "a YAML list document (an Ansible playbook) is skipped" 0 "checked 1, failed 0" job_ttl_and_force

new_repo apps/mealie/user-provision-job.yaml
rm -rf "$case_dir/.git"
expect "a failed git ls-files is a setup error" 2 "setup: git ls-files failed" job_ttl_and_force

shim=$work/bin
mkdir -p "$shim"
printf '#!/usr/bin/env bash\nif [ "$1" = grep ]; then echo "fatal: forced by the test" >&2; exit 128; fi\nexec %q "$@"\n' "$(command -v git)" >"$shim/git"
chmod +x "$shim/git"
new_repo apps/mealie/user-provision-job.yaml
PATH="$shim:$PATH" expect "a failed git grep is a setup error" 2 "setup: git grep failed with exit 128" job_ttl_and_force

echo "passed $pass, failed $fail"
[ "$fail" -eq 0 ]
