#!/usr/bin/env bash
# Fails if a Secret holds a value that SOPS did not encrypt, or if a file whose name marks it as a
# credential holds no SOPS value at all. Prints the key, never the value.
# Used by .github/workflows/validate.yaml + .pre-commit-config.yaml.

set -euo pipefail

cd "$(git rev-parse --show-toplevel)"

# -z: without it Git quotes a non-ASCII path, and the -f test below would skip that file.
mapfile -d '' -t listed < <(git ls-files -z --cached --others --exclude-standard -- '*.yaml' '*.yml')
wait "$!" # mapfile hides a failed git
files=()
for f in "${listed[@]}"; do
  # ls-files still names a file deleted from the work tree.
  if [ -f "$f" ]; then files+=("$f"); fi
done
if [ "${#files[@]}" -eq 0 ]; then
  echo "sops-check: found no YAML file to check" >&2
  exit 2
fi

findings=0
by_name=0
for f in "${files[@]}"; do
  case ${f##*/} in
    .sops.yaml) continue ;;
    *secret*.yaml | *credentials*.yaml | *-db-user.yaml | postgres-admin-user.yaml | tunnel-mgmt-token.yaml | *.sops.yaml) ;;
    *) continue ;;
  esac
  by_name=$((by_name + 1))
  if ! grep -q 'ENC\[AES256_GCM' -- "$f"; then
    echo "::error file=$f::expected SOPS marker ENC[AES256_GCM but file is plaintext"
    findings=$((findings + 1))
  fi
done

# A YAML parser, not a text match on `kind: Secret`: quoted keys, one-line maps and the items of a
# List are Secrets too. SOPS leaves an empty string as it is.
plain=$(yq -rN '.. | select(tag == "!!map" and .kind == "Secret") | (.data, .stringData) | .. |
  select(tag != "!!map" and tag != "!!seq" and tag != "!!null" and . != "") |
  select(tostring | test("^ENC\[AES256_GCM,") | not) |
  filename + "::plaintext value at " + (path | join(".")) + " in document " + (document_index + 1 | tostring)' -- "${files[@]}")
while IFS= read -r line; do
  if [ -z "$line" ]; then continue; fi
  echo "::error file=$line"
  findings=$((findings + 1))
done <<<"$plain"

printf 'sops-check: %d YAML files, %d by name, %d findings\n' "${#files[@]}" "$by_name" "$findings"
# Not `exit $findings`: an exit status wraps mod 256.
exit $((findings > 0))
