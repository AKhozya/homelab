#!/usr/bin/env bash
# The tunnel Secret holds its routes twice. cloudflared's init container sends the list in config.yaml to
# Cloudflare, and the hourly route check compares Cloudflare with the list in tunnel-config.json. If a
# hostname appears only in tunnel-config.json, the tunnel does not serve it. If it appears only in config.yaml,
# the hourly job fails.
#
# CI has no key for the Secret, so only a pre-commit hook runs this script. It prints the hostnames that
# differ and nothing else from the Secret, so it hides the parsers' own messages. It does not look for a
# duplicate JSON key, which the hourly job refuses.
# Exit: 0 equal, or this machine has no key | 1 the lists differ | 2 the check could not run
set -euo pipefail

cd "$(git rev-parse --show-toplevel)"
file=infrastructure/configs/cloudflare/cloudflared-config-secret.yaml

die() {
  echo "tunnel-hosts: $1" >&2
  exit 2
}
command -v sops >/dev/null || die "sops is not installed"

rc=0
secret=$(sops -d --output-type json "$file" 2>/dev/null) || rc=$?
# 128 is sops' code for "no key could decrypt the file".
if [ "$rc" -eq 128 ]; then
  echo "tunnel-hosts: skipped, this machine has no key for $file"
  exit 0
fi
[ "$rc" -eq 0 ] || die "sops could not decrypt the Secret (exit $rc). Run sops -d on $file to see why"

sent=$(jq -r '.stringData["config.yaml"] // ""' <<<"$secret" | yq -o=json -I=0 '.ingress' 2>/dev/null) ||
  die "config.yaml in the Secret is not valid YAML"
checked=$(jq -c '.stringData["tunnel-config.json"] // "" | fromjson | .ingress' <<<"$secret" 2>/dev/null) ||
  die "tunnel-config.json in the Secret is not valid JSON"
for list in "$sent" "$checked"; do
  jq -e 'type == "array" and length > 0' >/dev/null 2>&1 <<<"$list" || die "one of the two route lists is missing or empty"
done

if jq -ne --argjson a "$sent" --argjson b "$checked" '$a == $b' >/dev/null; then
  echo "tunnel-hosts: both lists hold the same $(jq length <<<"$sent") routes"
  exit 0
fi
echo "tunnel-hosts: the route lists in $file differ"
jq -nr --argjson a "$sent" --argjson b "$checked" '
  [$a[].hostname // empty] as $x | [$b[].hostname // empty] as $y
  | ($x - $y | map("  only in config.yaml: " + .))
    + ($y - $x | map("  only in tunnel-config.json: " + .))
  | if . == [] then ["  the hostnames are the same, but a service, another field or the order differs"] else . end
  | .[]'
exit 1
