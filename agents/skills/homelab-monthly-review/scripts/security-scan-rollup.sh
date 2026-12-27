#!/usr/bin/env bash
# security-scan-rollup.sh — monthly-review rollup of node security-scan logs (lynis, rkhunter, arch-audit).
# The security_scan role runs on all hosts, so all 4 nodes have logs, immich-vm included
# since it joined on 2026-07-10.
# Read-only, no sudo (logs root:adm 640, scan users in adm).
#
# Usage: security-scan-rollup.sh            # current month + prior month (.log.1)
set -euo pipefail

# shellcheck source=../../_shared/ssh-alias-resolve.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")/../../_shared" && pwd)/ssh-alias-resolve.sh"

cur="$(date -u +%Y-%m)"
prev="$(date -u -v-1m +%Y-%m 2>/dev/null || date -u -d '1 month ago' +%Y-%m)" # BSD then GNU

for node in gmk-k3s-control-plane worker-node worker-node-2 immich-vm; do
  uh="$(resolve_alias "$node")"
  # shellcheck disable=SC2029  # $cur/$prev expand client-side by design; $h/$f remote
  ssh -p "$SSH_NODE_PORT" -o ConnectTimeout=5 "$uh" '
    h=$(hostname)
    for f in security-scan-'"$cur"'.log security-scan-'"$prev"'.log.1; do
      p="/var/log/node-maintenance/$f"
      if [ ! -r "$p" ]; then echo "$h $f | MISSING"; continue; fi
      echo "$h $f | $(grep -oE "Suspect files: [0-9]+" "$p" | head -1) | $(grep -oE "Possible rootkits: [0-9]+" "$p" | head -1) | warnings=$(grep -c "^Warning:" "$p")"
      # A second scan in the same month appends to the log, so print only the last arch-audit list.
      # The list is complete if a separator and a "Finished:" line follow it. The separator alone can
      # belong to the header of a later scan.
      awk "/ARCH-AUDIT/ { on = seen = 1; done = after = 0; out = \"\"; next }
        after { done = /^Finished:/; after = 0 }
        on && /^====/ { on = 0; after = 1 }
        on && NF && !/^#/ { out = out \"    \" \$0 \"\n\" }
        END {
          printf \"%s\", seen ? out : \"    no arch-audit list\n\"
          if (seen && !done) print \"    INCOMPLETE: the scan still runs, or it stopped early\"
        }" "$p"
    done' || echo "$node UNREACHABLE"
done
