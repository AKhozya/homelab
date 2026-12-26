#!/usr/bin/env bash
# A stand-in sops prints a made-up Secret in the shape of the real one; jq and yq are real.
#
# Usage: test-check-tunnel-hosts.sh [repo-root]
set -euo pipefail

root=$(cd "${1:-$(git rev-parse --show-toplevel)}" && pwd)
check=$root/scripts/ci/check-tunnel-hosts.sh
work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
mkdir "$work/bin"
cat >"$work/bin/sops" <<'STUB'
#!/usr/bin/env bash
if [ "$(printf '<%s>' "$@")" != "<-d><--output-type><json><infrastructure/configs/cloudflare/cloudflared-config-secret.yaml>" ]; then
  echo "unexpected arguments: $*" >&2
  exit 64
fi
if [ "${SOPS_RC:-0}" -ne 0 ]; then
  echo "stand-in failure" >&2
  exit "$SOPS_RC"
fi
jq -n --arg yaml "$YAML" --arg json "$JSON" '{kind: "Secret", stringData: {"config.yaml": $yaml, "tunnel-config.json": $json}}'
STUB
chmod +x "$work/bin/sops"

pass=0
fail=0
expect() {
  local name=$1 want=$2 phrase=$3 absent=${4:-} got=0 out
  out=$(PATH="$work/bin:$PATH" "$check" 2>&1) || got=$?
  if [ "$got" -eq "$want" ] && [[ $out == *"$phrase"* ]] && { [ -z "$absent" ] || [[ $out != *"$absent"* ]]; }; then
    pass=$((pass + 1))
    echo "ok   $name"
  else
    fail=$((fail + 1))
    echo "FAIL $name: exit $got (want $want), output:"
    printf '%s\n' "$out"
  fi
}
# yaml <host> <service> ...: config.yaml with these routes and the catch-all, in the live file's layout
yaml() {
  printf 'tunnel: demo\n# a comment\ningress:\n'
  while [ "$#" -gt 0 ]; do
    printf '  - hostname: %s\n    service: %s\n' "$1" "$2"
    shift 2
  done
  printf '  - service: http_status:404\n'
}
json() {
  jq -n '{ingress: ([range(0; $ARGS.positional | length; 2) as $i
      | {hostname: $ARGS.positional[$i], service: $ARGS.positional[$i + 1]}]
    + [{service: "http_status:404"}]), "warp-routing": {enabled: true}}' --args "$@"
}
a=(a.example.com http://a:80)
b=(b.example.com http://b:80)
export YAML JSON SOPS_RC=0

YAML=$(yaml "${a[@]}" "${b[@]}")
JSON=$(json "${a[@]}" "${b[@]}")
expect "equal lists pass" 0 "the same 3 routes"

JSON=$(json "${a[@]}")
expect "a hostname only in config.yaml fails" 1 "only in config.yaml: b.example.com" "a.example.com"

YAML=$(yaml "${a[@]}")
JSON=$(json "${a[@]}" "${b[@]}")
expect "a hostname only in tunnel-config.json fails" 1 "only in tunnel-config.json: b.example.com" "only in config.yaml"

YAML=$(yaml a.example.com http://a:81)
JSON=$(json "${a[@]}")
expect "another service fails" 1 "a service, another field or the order differs" "only in"

YAML=$(yaml "${b[@]}" "${a[@]}")
JSON=$(json "${a[@]}" "${b[@]}")
expect "another order fails" 1 "the order differs"

YAML=$(yaml "${a[@]}" "${b[@]}")
JSON='{"ingress": [{"service": "http_status:404"}]}'
expect "every hostname on one side is named (first)" 1 "only in config.yaml: a.example.com"
expect "every hostname on one side is named (second)" 1 "only in config.yaml: b.example.com"

YAML=$(yaml "${a[@]}")
JSON=$(json "${a[@]}" | jq '.ingress[0].path = "/api"')
expect "another field fails" 1 "another field"

YAML='tunnel: demo'
JSON=$(json "${a[@]}")
expect "no list in config.yaml is not a pass" 2 "missing or empty"
YAML=$(yaml "${a[@]}")
JSON='{}'
expect "no list in tunnel-config.json is not a pass" 2 "missing or empty"
YAML='ingress: []'
JSON='{"ingress": []}'
expect "two empty lists are not a pass" 2 "missing or empty"

YAML='ingress: [private-value'
expect "broken YAML is not a pass, and the output does not show it" 2 "not valid YAML" "private-value"
expect "the hook hides the message of yq" 2 "not valid YAML" "Error:"

YAML=$(yaml "${a[@]}")
JSON='{"ingress": [private-value'
expect "broken JSON is not a pass, and the output does not show it" 2 "not valid JSON" "private-value"

JSON=$(json "${a[@]}")
SOPS_RC=128
expect "no key: skipped, and the output says so" 0 "skipped"

SOPS_RC=51
expect "the hook refuses another sops failure and hides its message" 2 "exit 51" "stand-in failure"

echo "--- $pass passed, $fail failed"
[ "$fail" -eq 0 ]
