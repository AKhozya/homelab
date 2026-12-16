#!/usr/bin/env bash
# Offline tests for how helm-render-check.sh treats disableSchemaValidation. A chart repository on
# a loopback port serves one small chart to the real helm. The chart's schema wants a number for
# .size, so a string fails the render if, and only if, helm checks the schema.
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

# A proxy would receive the loopback requests and fail them.
export NO_PROXY=127.0.0.1 no_proxy=127.0.0.1

mkdir -p "$work/src/demo/templates" "$work/repo"
printf 'apiVersion: v2\nname: demo\nversion: 1.0.0\n' >"$work/src/demo/Chart.yaml"
printf '{"type":"object","properties":{"size":{"type":"integer"}}}\n' >"$work/src/demo/values.schema.json"
cat >"$work/src/demo/templates/configmap.yaml" <<'TPL'
apiVersion: v1
kind: ConfigMap
metadata:
  name: demo
data:
  size: {{ required "size is required" .Values.size | quote }}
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

# release <install flag> <upgrade flag> <values>: append a HelmRelease. "-" leaves the flag out.
release() {
  local install="{}" upgrade="{}"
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
expect "no flag: the schema is checked" 1 "$bad"$'\n--- rendered 1 chart(s), exit 1' schema

new_case
release false false "$bad_values"
expect "both flags false: the schema is checked" 1 "$bad"$'\n--- rendered 1 chart(s), exit 1' schema

new_case
release true - "$bad_values"
expect "only install set: the schema is checked" 1 "$bad"$'\n--- rendered 1 chart(s), exit 1' schema

new_case
release - true "$bad_values"
expect "only upgrade set: the schema is checked" 1 "$bad"$'\n--- rendered 1 chart(s), exit 1' schema

new_case
release true true "$bad_values"
expect "both flags set: the schema is skipped, and the output says so" 0 "$ok_off"$'\n--- rendered 1 chart(s), exit 0'

new_case
release true true "$bad_values"
release - - "$bad_values"
expect "one release's flags do not reach the next release in the file" 1 \
  "$ok_off"$'\n'"$bad"$'\n--- rendered 2 chart(s), exit 1' schema

new_case
release true true "$bad_values"
release - - "$good_values"
expect "the note covers only the release that sets the flags" 0 \
  "$ok_off"$'\n'"$ok"$'\n--- rendered 2 chart(s), exit 0'

new_case
release true true '{}'
expect "both flags set: a template error still fails" 1 \
  "$bad"$'\n--- rendered 1 chart(s), exit 1' "size is required"

echo "--- $pass passed, $fail failed"
[ "$fail" -eq 0 ]
