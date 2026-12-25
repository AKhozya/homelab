#!/usr/bin/env bash
# Validate one or more K8s YAML files through the ladder:
#   yamllint -> kubeconform -> kubectl client dry-run -> kubectl server dry-run
#
# Stops at first failure. Emit pass/fail per step.
#
# Usage:
#   validate.sh <file.yaml> [<file2.yaml> ...]
#   validate.sh --kustomize <path>         # build + grep workflow
#   validate.sh --flux <name> <path>       # flux build kustomization

set -euo pipefail

mode="${1:-}"
if [ -z "$mode" ]; then
  cat >&2 <<EOF
usage: $0 <file.yaml> [<file2.yaml> ...]
       $0 --kustomize <path>
       $0 --flux <name> <path>
EOF
  exit 2
fi

case "$mode" in
--kustomize)
  shift
  KPATH="${1:?--kustomize requires <path>}"
  TMP_DIR="$(mktemp -d)"
  trap 'rm -rf "$TMP_DIR"' EXIT
  # kubeconform skips a file without a YAML or JSON suffix and still exits 0.
  OUT="$TMP_DIR/built.yaml"
  if kubectl kustomize "$KPATH" >"$OUT" 2>"$TMP_DIR/err"; then
    cat "$TMP_DIR/err" >&2
    echo "[PASS] kustomize build ($KPATH)"
    echo "       output: $OUT"
    echo "       hint: grep for stale refs, then re-run script on $OUT as file"
    printf '       it can hold Secret data; delete it when done: rm -r %q\n' "$TMP_DIR"
    trap - EXIT
  else
    echo "[FAIL] kustomize build ($KPATH):"
    cat "$TMP_DIR/err"
    exit 1
  fi
  ;;
--flux)
  shift
  NAME="${1:?--flux requires <name>}"
  KPATH="${2:?--flux requires <name> <path>}"
  # Kustomization name != filename for some (infrastructure-controllers →
  # infrastructure.yaml; monitoring-{controllers,configs} → monitoring.yaml, multi-doc).
  # flux build selects by NAME within the file, so locate the file by grep.
  CLUSTER_FILE="${CLUSTER:+clusters/${CLUSTER}.yaml}"
  if [ -z "$CLUSTER_FILE" ]; then
    # `|| true` — no-match grep rc=1 would set -e die before the friendly exit-3 below
    CLUSTER_FILE=$(grep -l "^  name: ${NAME}\$" clusters/*.yaml 2>/dev/null | head -1 || true)
  fi
  if [ -z "$CLUSTER_FILE" ] || [ ! -f "$CLUSTER_FILE" ]; then
    echo "(cd to homelab repo first; no clusters/*.yaml declares Kustomization '$NAME')" >&2
    exit 3
  fi
  flux build kustomization "$NAME" --path "$KPATH" --kustomization-file "$CLUSTER_FILE"
  ;;
*)
  encrypted='(.kind == "Secret" and has("sops"))'
  WORK="$(mktemp -d)"
  trap 'rm -rf "$WORK"' EXIT
  for f in "$@"; do
    [ -f "$f" ] || {
      echo "[FAIL] $f: no such file"
      exit 1
    }
    echo "=== $f ==="

    if yamllint -d '{extends: relaxed, rules: {line-length: disable}}' "$f" >/dev/null 2>&1; then
      echo "[PASS] yamllint"
    else
      echo "[FAIL] yamllint"
      yamllint -d '{extends: relaxed, rules: {line-length: disable}}' "$f" || true
      exit 1
    fi

    # The schemas reject the `sops:` field of an encrypted Secret, so drop it first, as CI does.
    # On any other kind the field is a mistake and stays.
    yq "with(select($encrypted); del(.sops))" "$f" >"$WORK/schema.yaml"
    if out="$(kubeconform -strict -summary -ignore-missing-schemas "$WORK/schema.yaml" 2>&1)"; then
      echo "[PASS] kubeconform (schema)"
    else
      echo "[FAIL] kubeconform:"
      echo "$out"
      exit 1
    fi

    # The API server rejects `sops:` too, so kubectl gets only the other objects in the file.
    target="$f"
    # Plain assignments: if yq fails, `set -e` stops here instead of skipping the kubectl steps.
    secrets="$(yq -N "select($encrypted) | .metadata.name" "$f")"
    if [ -n "$secrets" ]; then
      target="$WORK/plain.yaml"
      yq "select($encrypted | not)" "$f" >"$target"
      echo "[SKIP] kubectl dry-runs of $(grep -c . <<<"$secrets") encrypted Secret(s)"
      kinds="$(yq -N '.kind // ""' "$target")"
      [ -n "$kinds" ] || continue
    fi

    if out="$(kubectl apply -f "$target" --dry-run=client 2>&1)"; then
      echo "[PASS] kubectl dry-run=client"
    else
      echo "[FAIL] kubectl dry-run=client:"
      echo "$out"
      exit 1
    fi

    if out="$(kubectl apply -f "$target" --dry-run=server 2>&1)"; then
      echo "[PASS] kubectl dry-run=server (incl. Kyverno admission)"
    else
      # An immutable field (a Job's spec.template) fails the dry run's UPDATE, but Flux deletes and
      # recreates a resource that has the force annotation. Every error line must be that error:
      # another object in the file can fail for a reason of its own.
      other="$(grep -vE 'field is immutable|\(server dry run\)$|^Warning:|^The [A-Za-z]+ "[^"]+" is invalid: *$|^ *$' <<<"$out" || true)"
      # Each object that the error names must have the annotation itself.
      forced=0
      while read -r kind name; do
        forced=1
        [ "$(K="$kind" N="$name" yq -N 'select(.kind == strenv(K) and .metadata.name == strenv(N)) | .metadata.annotations["kustomize.toolkit.fluxcd.io/force"]' "$target")" = enabled ] || {
          forced=0
          break
        }
      done < <(sed -n 's/^The \([A-Za-z]*\) "\([^"]*\)" is invalid.*/\1 \2/p' <<<"$out")
      if [ -z "$other" ] && grep -q 'field is immutable' <<<"$out" && [ "$forced" = 1 ]; then
        echo "[PASS] kubectl dry-run=server (immutable field on force-managed resource — Flux recreates):"
        echo "$out"
      else
        echo "[FAIL] kubectl dry-run=server:"
        echo "$out"
        exit 1
      fi
    fi
  done
  ;;
esac
