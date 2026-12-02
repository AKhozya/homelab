#!/usr/bin/env bash
# Audit authored manifests for images NOT pinned to major.minor.patch[-variant].
#
# Kyverno's disallow-latest-tag policy rejects only `:latest` or a
# missing tag. A major-only (`:8`) or major.minor (`:1.0`, `:1.22`) tag drifts silently:
# `repo:1.0` follows every 1.0.x rebuild. This script enforces the repo rule "pin all
# images major.minor.patch-variant" offline, repo-wide.
# Surfaced 2026-05-29: `seleniumbase-scrapper:v1.0` + `claude-telegram:1.22`.
#
# Scope: container/init/ephemeral `image:` refs in authored workloads, plus image tags
# mirrored into HelmRelease `spec.values`. The values pass exists because of two escapes
# the container pass could not see: the loki gateway tag drifted a patch behind the same
# image elsewhere in the repo, and redis-operator's `imageTag` froze the operator on v0.24.0
# while its chart moved to 0.25.0. Chart-default images (no tag in values) are pinned by the
# pinned chart version and are correctly invisible here. An operator CR can give `image` as a
# map (`repository`, `tag`, `digest`), as the VictoriaMetrics CRs do. The audit checks a
# Kubernetes image volume's `image.reference` as an image string.
# SOPS-encrypted files are skipped (no image fields, and decryption is out of band).
#
# A ref PASSES if: tag matches ^v?MAJOR.MINOR.PATCH(-variant)? (e.g. 1.2.3, v1.0.46,
# 3.23.4, 1.2.3-alpine), OR it is digest-pinned (`@sha256:...`, which is stricter than a tag).
# A ref FAILS if: untagged, `:latest`, major-only, or major.minor-only.
#
# Output (one per line):  FAIL: <file>  <image>  (<reason>)
# Exit 0 if all pinned; 1 if any unpinned; 2 on misuse.

set -euo pipefail

command -v yq >/dev/null || {
  echo "yq not found" >&2
  exit 2
}

# Repo root: arg 1, else cwd.
root="${1:-.}"
[[ -d "$root" ]] || {
  echo "not a directory: $root" >&2
  exit 2
}

# major.minor.patch with optional leading v and optional -variant / .build suffix.
semver_re='^v?[0-9]+\.[0-9]+\.[0-9]+([-.+].*)?$'
# Upstreams that publish two-part versions with no patch component, so a major.minor tag is
# pinned: postgres and cloudnative-pg postgresql (`18.4`, `18.4-standard-trixie`).
twocomp_ok_re='(^|/)(postgres|postgresql)$'
twocomp_re='^v?[0-9]+\.[0-9]+(\.[0-9]+)?([-.+].*)?$'

found=0

# Validate one tag against the pin rules.
# Args: <file> <ref-for-display> <repo-without-tag> <tag>
check_tag() {
  local file="$1" ref="$2" repo="${3,,}" tag="$4"

  if [[ "$tag" == "latest" ]]; then
    echo "FAIL: $file  $ref  (:latest)"
    found=1
  elif [[ "$repo" =~ $twocomp_ok_re ]]; then
    if [[ ! "$tag" =~ $twocomp_re ]]; then
      echo "FAIL: $file  $ref  (not a pinned version)"
      found=1
    fi
  elif [[ ! "$tag" =~ $semver_re ]]; then
    echo "FAIL: $file  $ref  (not major.minor.patch)"
    found=1
  fi
}

# Every YAML file under $root. The per-doc kind filters below split HelmRelease values
# from workloads.
while IFS= read -r -d '' file; do
  if grep -q 'ENC\[AES256_GCM' "$file" 2>/dev/null; then
    continue
  fi

  # `..` recurses every node, so the first pass covers containers[], initContainers[],
  # ephemeralContainers[], CronJob jobTemplate nesting and bare Pods. Excluding HelmRelease
  # docs drops values.image false positives; the second pass checks those.
  # A yq error fails the file. Ignoring a yq error would let an unchecked file pass.
  # `|` separates the CR map fields: unlike tab, it is not IFS whitespace, so an empty field
  # keeps its column.
  # The string queries emit only `!!str` values and no document separators (`-N`), so a
  # quoted "null" or "---" reaches the tag check as an image name. `explode` resolves YAML
  # aliases first: an `image: *anchor` is an alias node, which the type filter would drop.
  if ! imgs=$(yq ea -N 'explode(.) | select(tag == "!!map") | select(.kind != "HelmRelease") | .. | select(tag == "!!map" and has("image")) | .image | select(tag == "!!str")' "$file") ||
    ! refs=$(yq ea -N 'explode(.) | select(tag == "!!map") | select(.kind != "HelmRelease") | .. | select(tag == "!!map" and has("image")) | .image | select(tag == "!!map") | select(has("reference")) | .reference | select(tag == "!!str")' "$file") ||
    ! crmaps=$(yq ea 'explode(.) | select(tag == "!!map") | select(.kind != "HelmRelease") | .. | select(tag == "!!map" and has("image")) | .image | select(tag == "!!map") | [(.repository // "" | tostring), (.tag // "" | tostring), (.digest // "" | tostring)] | join("|")' "$file") ||
    ! vals=$(yq ea 'select(tag == "!!map") | select(.kind == "HelmRelease") | .spec.values | .. | select(tag == "!!map") | select((has("tag") and (((path[-1] | tostring | downcase) | test("image$")) or has("repository"))) or has("imageTag")) | [(.repository // "NONE"), (.tag // .imageTag), (.digest // "NONE")] | @tsv' "$file"); then
    echo "FAIL: $file  (yq could not parse the file)"
    found=1
    continue
  fi

  while IFS= read -r img; do
    [[ -z "$img" ]] && continue

    if [[ "$img" == *"@sha256:"* ]]; then
      continue
    fi

    # Determine the tag: substring after the last ':' that follows the last '/'
    # (avoids mistaking a registry port `host:5000/repo` for a tag).
    name_no_tag="${img%:*}"
    if [[ "$img" == "$name_no_tag" ]]; then
      echo "FAIL: $file  $img  (untagged)"
      found=1
      continue
    fi
    tag="${img##*:}"
    # If the '...:...' colon was actually the registry port (no slash after it), there is no tag.
    if [[ "$tag" == *"/"* ]]; then
      echo "FAIL: $file  $img  (untagged)"
      found=1
      continue
    fi

    check_tag "$file" "$img" "$name_no_tag" "$tag"
  done < <(printf '%s\n%s\n' "$imgs" "$refs")

  # If an operator map gives a digest, the audit requires sha256 and ignores the tag. If it gives
  # neither, the operator supplies its default image, which the pinned operator chart fixes.
  while IFS='|' read -r crepo ctag cdigest; do
    if [[ -n "$cdigest" ]]; then
      if [[ "$cdigest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
        continue
      fi
      echo "FAIL: $file  image digest '$cdigest'  (not a sha256 digest)"
      found=1
      continue
    fi
    [[ -z "$ctag" ]] && continue
    if [[ -z "$crepo" ]]; then
      echo "FAIL: $file  image tag '$ctag'  (no repository — Renovate cannot resolve a bare tag)"
      found=1
      continue
    fi
    check_tag "$file" "$crepo:$ctag" "$crepo" "$ctag"
  done <<<"$crmaps"

  # HelmRelease values pass. An image override is a map carrying `tag` that either sits
  # under a key ending in `image` (`image`, `initImage`) or carries `repository`, or any
  # map carrying `imageTag`. Both halves are needed: the parent-name test catches a bare
  # tag with no repository (the renovate-blind case this pass exists for), and the
  # repository test catches image maps parked under some other key. Together they leave
  # unrelated keys such as `podLabels.tag` alone.
  while IFS= read -r line; do
    [[ -z "$line" || "$line" == "---" ]] && continue
    # NONE sentinels, not empty fields: tab is IFS *whitespace*, so a leading empty
    # column collapses and shifts every value one position left.
    IFS=$'\t' read -r vrepo vtag vdigest <<<"$line"
    [[ -z "$vtag" || "$vtag" == "null" ]] && continue

    # A digest outranks the tag — but only a well-formed one. `digest: latest` would
    # otherwise wave the ref through unchecked.
    if [[ "$vdigest" != "NONE" && -n "$vdigest" && "$vdigest" != "null" ]]; then
      if [[ "$vdigest" =~ ^sha256:[0-9a-f]{64}$ ]]; then
        continue
      fi
      echo "FAIL: $file  values digest '$vdigest'  (not a sha256 digest)"
      found=1
      continue
    fi

    if [[ "$vrepo" == "NONE" || -z "$vrepo" || "$vrepo" == "null" ]]; then
      echo "FAIL: $file  values tag '$vtag'  (no repository — Renovate cannot resolve a bare tag)"
      found=1
      continue
    fi

    check_tag "$file" "$vrepo:$vtag" "$vrepo" "$vtag"
  done <<<"$vals"
# Prune agent worktrees: a pre-commit run in the main checkout would otherwise scan
# every other session's uncommitted tree.
done < <(find "$root" -path '*/.claude/worktrees' -prune -o \( -name '*.yaml' -o -name '*.yml' \) -type f -print0)

exit "$found"
