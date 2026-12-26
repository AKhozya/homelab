#!/usr/bin/env bash
# Offline tests for how helm-render-check.sh treats disableSchemaValidation and postRenderers. A
# chart repository on a loopback port serves one small chart to the real helm. The chart's schema
# wants a number for .size, so a string fails the render if, and only if, helm checks the schema.
#
# Usage: test-helm-render-check.sh [repo-root]
set -euo pipefail

root=$(cd "${1:-$(git rev-parse --show-toplevel)}" && pwd)
check=$root/scripts/ci/helm-render-check.sh
work=$(mktemp -d)
server_pid=""
cleanup() {
  [ -z "$server_pid" ] || kill "$server_pid" 2>/dev/null || true
  rm -rf "$work"
}
trap cleanup EXIT

# One retry, without a wait.
export RETRY_DELAYS=0

# A proxy would receive the loopback requests and fail them.
export NO_PROXY=127.0.0.1 no_proxy=127.0.0.1

mkdir -p "$work/src/demo/templates" "$work/repo"
printf 'apiVersion: v2\nname: demo\nversion: 1.0.0\n' >"$work/src/demo/Chart.yaml"
printf '{"type":"object","properties":{"size":{"type":"integer"}}}\n' >"$work/src/demo/values.schema.json"
cat >"$work/src/demo/templates/configmap.yaml" <<'TPL'
apiVersion: v1
kind: ConfigMap
metadata:
  name: {{ .Release.Name }}-config
  namespace: {{ .Release.Namespace }}
  annotations:
    ci-probe: matched
data:
  size: {{ required "size is required" .Values.size | quote }}
TPL
cat >"$work/src/demo/templates/pod.yaml" <<'TPL'
apiVersion: v1
kind: Pod
metadata:
  name: {{ .Release.Name }}-pod
spec:
  containers:
    - name: main
      image: example.com/demo:1.0.0
  volumes:
    - name: cache
      emptyDir: {}
    - name: data
      emptyDir: {}
TPL
helm package "$work/src/demo" -d "$work/repo" >/dev/null
helm repo index "$work/repo"

# Port 0 lets the kernel pick a free port. The server writes the port after it has bound it.
python3 -I -c '
import functools, http.server, os, sys
handler = functools.partial(http.server.SimpleHTTPRequestHandler, directory=sys.argv[1])
server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), handler)
with open(sys.argv[2] + ".new", "w") as f:
    f.write(str(server.server_address[1]))
os.rename(sys.argv[2] + ".new", sys.argv[2])
server.serve_forever()
' "$work/repo" "$work/port" 2>/dev/null &
server_pid=$!
for _ in $(seq 1 100); do
  [ ! -s "$work/port" ] || break
  sleep 0.1
done
[ -s "$work/port" ] || {
  echo "ERROR: the chart server did not start"
  exit 1
}
url="http://127.0.0.1:$(cat "$work/port")"

pass=0
fail=0
case_dir=""

new_case() {
  case_dir=$(mktemp -d "$work/case.XXXXXX")
  mkdir -p "$case_dir/apps" "$case_dir/infrastructure" "$case_dir/monitoring"
  cat >"$case_dir/apps/repository.yaml" <<YAML
apiVersion: source.toolkit.fluxcd.io/v1
kind: HelmRepository
metadata:
  name: demo
spec:
  url: $url
YAML
}

# release <install flag> <upgrade flag> <values> [postRenderers] [spec line]: append a HelmRelease.
# "-" leaves the flag out.
release() {
  local install="{}" upgrade="{}" post=${4:-[]} extra=${5:-}
  [ "$1" = - ] || install="{disableSchemaValidation: $1}"
  [ "$2" = - ] || upgrade="{disableSchemaValidation: $2}"
  cat >>"$case_dir/apps/release.yaml" <<YAML
---
apiVersion: helm.toolkit.fluxcd.io/v2
kind: HelmRelease
metadata:
  name: demo
spec:
  chart:
    spec:
      chart: demo
      version: 1.0.0
      sourceRef:
        kind: HelmRepository
        name: demo
  install: $install
  upgrade: $upgrade
  values: $3
  postRenderers: $post
  $extra
YAML
}

# Helm's error text can change with the runner's Helm. The cases therefore compare the output
# without it, and look for one word or phrase of the reason after the arrow.
expect() {
  local name=$1 want=$2 want_out=$3 reason=${4:-} got=0 out
  out=$("$check" "$case_dir" 2>&1) || got=$?
  if [ "$got" -eq "$want" ] && [ "$(sed '/^FAIL /s/ -> .*//' <<<"$out")" = "$want_out" ] &&
    { [ -z "$reason" ] || grep -q -- "^FAIL .* -> .*$reason" <<<"$out"; }; then
    pass=$((pass + 1))
    echo "ok   $name"
  else
    fail=$((fail + 1))
    echo "FAIL $name: exit $got (want $want), output:"
    sed 's/^/     /' <<<"$out"
  fi
}

ok='OK   demo@1.0.0'
ok_off='OK   demo@1.0.0 (values schema not checked: disableSchemaValidation is set)'
bad='FAIL demo@1.0.0'
good_values='{size: 3}'
bad_values='{size: large}'

new_case
release - - "$good_values"
expect "valid values pass with the schema checked" 0 "$ok"$'\n--- rendered 1 chart(s), exit 0'

new_case
release - - "$bad_values"
expect "no flag: the schema is checked" 1 "$bad"$'\n--- rendered 1 chart(s), exit 1' "schema.*size"

new_case
release false false "$bad_values"
expect "both flags false: the schema is checked" 1 "$bad"$'\n--- rendered 1 chart(s), exit 1' "schema.*size"

new_case
release true - "$bad_values"
expect "only install set: the schema is checked" 1 "$bad"$'\n--- rendered 1 chart(s), exit 1' "schema.*size"

new_case
release - true "$bad_values"
expect "only upgrade set: the schema is checked" 1 "$bad"$'\n--- rendered 1 chart(s), exit 1' "schema.*size"

new_case
release true true "$bad_values"
expect "both flags set: the schema is skipped, and the output says so" 0 "$ok_off"$'\n--- rendered 1 chart(s), exit 0'

new_case
release true true "$bad_values"
release - - "$bad_values"
expect "one release's flags do not reach the next release in the file" 1 \
  "$ok_off"$'\n'"$bad"$'\n--- rendered 2 chart(s), exit 1' "schema.*size"

new_case
release true true "$bad_values"
release - - "$good_values"
expect "the note covers only the release that sets the flags" 0 \
  "$ok_off"$'\n'"$ok"$'\n--- rendered 2 chart(s), exit 0'

new_case
release true true '{}'
expect "both flags set: a template error still fails" 1 \
  "$bad"$'\n--- rendered 1 chart(s), exit 1' "size is required"

# The inner quotes keep the JSON patch a YAML string. Without them, YAML reads it as a list.
renderer() { printf '{kustomize: {patches: [{target: %s, patch: %s}]}}' "$1" "'$2'"; }
pod='{kind: Pod, name: demo-pod}'
data_is_second='[{"op":"test","path":"/spec/volumes/1/name","value":"data"}]'
data_is_first='[{"op":"test","path":"/spec/volumes/0/name","value":"data"}]'
failed=$bad$'\n--- rendered 1 chart(s), exit 1'
applied() { printf '%s (%s postRenderer patch(es) applied)\n--- rendered 1 chart(s), exit 0' "$ok" "$1"; }

new_case
release - - "$good_values" "[$(renderer "$pod" "$data_is_second")]"
expect "a postRenderer patch that applies passes" 0 "$(applied 1)"

new_case
release - - "$good_values" "[$(renderer "$pod" "$data_is_first")]"
expect "a failed test op in a postRenderer fails" 1 "$failed" "testing value /spec/volumes/0/name failed"

new_case
release - - "$good_values" "[$(renderer '{kind: Pod, name: demo-gone}' "$data_is_second")]"
expect "a patch target that matches no object fails" 1 "$failed" "no rendered object matches.*demo-gone"

new_case
release - - "$good_values" "[{kustomize: {patches: [{target: $pod, patch: '$data_is_second'}, {target: {kind: Job}, patch: '$data_is_second'}]}}]"
expect "one matched target does not hide an unmatched one" 1 "$failed" 'no rendered object matches patch target {"kind":"Job"}$'

add_label='[{"op":"add","path":"/metadata/labels","value":{"tier":"demo"}}]'
drop_label='[{"op":"remove","path":"/metadata/labels"}]'
by_label='{kind: Pod, labelSelector: tier=demo}'

new_case
release - - "$good_values" "[{kustomize: {patches: [{target: $pod, patch: '$add_label'}, {target: $by_label, patch: '$data_is_second'}]}}]"
expect "a target can select what an earlier patch added" 0 "$(applied 2)"

new_case
release - - "$good_values" "[{kustomize: {patches: [{target: $pod, patch: '$add_label'}, {target: $pod, patch: '$drop_label'}, {target: $by_label, patch: '$data_is_second'}]}}]"
expect "a target that an earlier patch stopped matching fails" 1 "$failed" "no rendered object matches.*tier=demo"

new_case
release - - "$good_values" "[{kustomize: {patches: [{patch: '{\"apiVersion\":\"v1\",\"kind\":\"Pod\",\"metadata\":{\"name\":\"demo-gone\"}}'}]}}]"
expect "a patch without a target fails if its object is missing" 1 "$failed" "demo-gone"

new_case
release - - "$good_values" "[{kustomize: {images: [{name: example.com/demo, newTag: 2.0.0}]}}, $(renderer "$pod" '[{"op":"test","path":"/spec/containers/0/image","value":"example.com/demo:2.0.0"}]')]"
expect "images apply, and a renderer sees the output of the one before" 0 "$(applied 1)"

new_case
release - - "$good_values" "[$(renderer "$pod" "$data_is_second"), $(renderer "$pod" "$data_is_first")]"
expect "a failure in the second renderer fails" 1 "$failed" "testing value /spec/volumes/0/name failed"

new_case
release - - "$good_values" "[$(renderer '{kind: Pod, name: other-pod}' "$data_is_second")]" "releaseName: other"
expect "releaseName sets the release name" 0 "$(applied 1)"

new_case
release - - "$good_values" "[$(renderer '{kind: ConfigMap, name: far-demo-config, namespace: far}' '[{"op":"test","path":"/data/size","value":"3"}]')]" "targetNamespace: far"
expect "targetNamespace prefixes the release name and sets the namespace" 0 "$(applied 1)"

new_case
release - - "$good_values" "[$(renderer '{kind: Pod, name: demo-gone}' "$data_is_second")]"
release - - "$good_values"
expect "one release's postRenderers do not reach the next release in the file" 1 \
  "$bad"$'\n'"$ok"$'\n--- rendered 2 chart(s), exit 1'

# These cases put a stand-in helm first in PATH, because a real OCI chart needs a registry. It
# prints, for a pull, the lines that helm 4.3.1 printed for ghcr.io/immich-app/immich-charts/immich, then runs
# the real helm.
real_helm=$(command -v helm)
mkdir "$work/oci" "$work/panic" "$work/refuse"
cat >"$work/oci/helm" <<STUB
#!/usr/bin/env bash
if [ "\$1" = pull ]; then
  printf '%s\\n' "Pulled: ghcr.io/immich-app/immich-charts/immich:0.13.4" \\
    "Digest: sha256:9957cfe69ed64f4d4550f39b369c6cf3b2b040bb4d9a5abdced9a60c1153093f" |
    tee "$work/oci/sent" >&2
fi
exec "$real_helm" "\$@"
STUB
cat >"$work/panic/helm" <<STUB
#!/usr/bin/env bash
if [ "\$1" = template ]; then
  echo "panic: stand-in failure" >&2
  exit 2
fi
exec "$real_helm" "\$@"
STUB
# Logs each call's subcommand. Refuses the first \$REFUSE calls of \$REFUSE_CMD with the line that a CI
# run printed on 2026-12-25.
cat >"$work/refuse/helm" <<STUB
#!/usr/bin/env bash
echo "\$1" >>"$work/refuse/calls"
if [ "\$1" = "\$REFUSE_CMD" ] && [ "\$(grep -cx "\$1" "$work/refuse/calls")" -le "\$REFUSE" ]; then
  echo 'Error: failed to perform "FetchReference" on source: GET "https://ghcr.io/v2/immich-app/immich-charts/immich/manifests/0.14.0": response status code 429: toomanyrequests' >&2
  exit 1
fi
exec "$real_helm" "\$@"
STUB
chmod +x "$work/oci/helm" "$work/panic/helm" "$work/refuse/helm"

# expect_line <name> <regex for the whole result line>: an OK line needs exit 0, any other exit 1.
expect_line() {
  local name=$1 regex=$2 want=1 got=0 out
  [[ $regex != OK* ]] || want=0
  out=$("$check" "$case_dir" 2>&1) || got=$?
  if [ "$got" -eq "$want" ] && grep -qx -- "$regex" <<<"$out"; then
    pass=$((pass + 1))
    echo "ok   $name"
  else
    fail=$((fail + 1))
    echo "FAIL $name: exit $got (want $want), or no line matches $regex, output:"
    sed 's/^/     /' <<<"$out"
  fi
}

new_case
release - - "$good_values"
sed 's/version: 1.0.0/version: 9.9.9/' "$case_dir/apps/release.yaml" >"$work/release.new"
mv "$work/release.new" "$case_dir/apps/release.yaml"
PATH="$work/oci:$PATH" expect_line "an OCI pull does not hide the error" "FAIL demo@9.9.9 -> Error: .*9\.9\.9.*"
# If the stand-in prints no pull lines, the case above can pass without testing them.
for prefix in Pulled Digest; do
  if ! grep -qs "^$prefix: " "$work/oci/sent"; then
    fail=$((fail + 1))
    echo "FAIL the stand-in helm did not print its $prefix: line"
  fi
done
new_case
release - - "$good_values"
PATH="$work/panic:$PATH" expect_line "a failure without an Error: line is shown" "FAIL demo@1.0.0 -> panic: stand-in failure"

# expect_calls <name> <subcommand to refuse> <times> <values> <output line> <repo adds> <pulls> <templates>
expect_calls() {
  local name=$1 got
  : >"$work/refuse/calls"
  new_case
  release - - "$4"
  REFUSE_CMD=$2 REFUSE=$3 PATH="$work/refuse:$PATH" expect_line "$name" "$5"
  got=$(sort "$work/refuse/calls" | uniq -c | awk '{n[$2] = $1} END {print n["repo"] + 0, n["pull"] + 0, n["template"] + 0}')
  if [ "$got" != "$6 $7 $8" ]; then
    fail=$((fail + 1))
    echo "FAIL $name: want $6 $7 $8 repo, pull and template calls, got $got"
  fi
}
expect_calls "the script retries a refused pull" pull 1 "$good_values" "OK   demo@1.0.0" 1 2 1
expect_calls "the script retries a refused repo add" repo 1 "$good_values" "OK   demo@1.0.0" 2 1 1
expect_calls "a pull that stays refused fails with its error" pull 9 "$good_values" "FAIL demo@1.0.0 -> Error: .*429: toomanyrequests" 1 2 0
expect_calls "a repo add that stays refused fails with its error" repo 9 "$good_values" "REPOADD demo@1.0.0 -> Error: .*429: toomanyrequests" 2 0 0
expect_calls "the script does not retry a render error" none 0 "$bad_values" "FAIL demo@1.0.0 -> Error: .*size.*" 1 1 1

echo "--- $pass passed, $fail failed"
[ "$fail" -eq 0 ]
