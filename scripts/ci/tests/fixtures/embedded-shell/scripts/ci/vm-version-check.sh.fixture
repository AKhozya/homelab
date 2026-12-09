#!/usr/bin/env bash
# Fails if a VictoriaMetrics CR image tag differs from VMUTILS_VERSION, the vmalert-tool version
# that the alert rule tests run. Renovate groups the four, but Docker Hub can publish one image's
# tag before another's, and the grouped PR then moves only part of the set.
#
# Usage: VMUTILS_VERSION=vX.Y.Z vm-version-check.sh [repo root]
# Exit 0 if all match; 1 if any differs or lacks spec.image.tag.
set -euo pipefail

want="${VMUTILS_VERSION:?VMUTILS_VERSION is not set}"
root="${1:-.}"
rc=0
for name in vmsingle vmalert vmagent; do
  file="$root/monitoring/configs/victoria-metrics/$name.yaml"
  if ! tag="$(yq -e '.spec.image.tag' "$file")"; then
    echo "FAIL: $file has no spec.image.tag"
    rc=1
    continue
  fi
  if [[ "$tag" != "$want" ]]; then
    echo "FAIL: $file spec.image.tag is $tag, VMUTILS_VERSION is $want"
    rc=1
  fi
done
exit "$rc"
