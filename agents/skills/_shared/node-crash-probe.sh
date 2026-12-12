#!/usr/bin/env bash
# Host-side crash forensics on a homelab node.
# Checks: pstore (kernel log dumps, in NVRAM and archived), the kernel log (journalctl -k) for OOM/panic/kill,
# and the previous boot's error log.
#
# Usage: node-crash-probe.sh <node>
# Node: an ~/.ssh/config Host, a shorthand, or the ssh_* alias name of cp, w1 or w2 (_shared/ssh-alias-resolve.sh)
#
# Read-only — no sudo needed: kernel log comes from journalctl -k (works via the
# systemd-journal group); raw dmesg is BLOCKED for unprivileged users on these nodes
# (kernel.dmesg_restrict=1 — a bare `dmesg | grep` silently prints nothing and reads
# as "no crashes", verified 2026-07-04).

set -euo pipefail
# shellcheck source=./ssh-alias-resolve.sh
. "$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)/ssh-alias-resolve.sh"
ALIAS="${1:-}"
if [ -z "$ALIAS" ]; then
  echo "usage: $0 <gmk-k3s-control-plane|worker-node|worker-node-2>" >&2
  exit 2
fi
UH="$(resolve_alias "$ALIAS")" || exit 2

ssh -p "$SSH_NODE_PORT" "$UH" 'bash -s' <<'EOF'
set -u
echo "=== pstore (kernel log dumps; an orderly shutdown can also write one, so a dump alone is not a crash) ==="
if [ ! -x /sys/fs ]; then
  echo "(cannot check /sys/fs/pstore: /sys/fs is not searchable)"
elif [ ! -e /sys/fs/pstore ]; then
  echo "(/sys/fs/pstore absent)"
elif [ ! -r /sys/fs/pstore ] || [ ! -x /sys/fs/pstore ]; then
  echo "(/sys/fs/pstore exists; listing it needs root)"
else
  ls -la /sys/fs/pstore/ || echo "(listing /sys/fs/pstore failed)"
fi
# systemd-pstore moves the dumps here at boot. Each directory name is the dump time in epoch
# seconds; the files are root-only, so this lists times and part counts, not the reason.
A=/var/lib/systemd/pstore
echo "--- archived by systemd-pstore ($A): newest 5 dump times ---"
P=${A%/*}
P=${P:-/}
# Test the parent first: if it is not searchable, -e reports a present directory as absent.
if [ ! -x "$P" ]; then
  echo "(cannot check $A: $P is not searchable)"
elif [ ! -e "$A" ]; then
  echo "(no archive directory)"
elif ! names=$(ls -1 "$A/" 2>&1); then
  echo "(listing $A failed: $names)"
else
  dirs=$(printf '%s\n' "$names" | grep -E '^[0-9]+$' | sort -n | tail -5)
  if [ -z "$dirs" ]; then
    echo "(no archived dumps)"
  fi
  for d in $dirs; do
    if files=$(find "$A/$d" -mindepth 2 -maxdepth 2 -type f -name 'dmesg-*' 2>&1); then
      parts=$(printf '%s' "$files" | grep -c .)
    else
      parts="unknown (find failed: $files)"
    fi
    printf '%s  dir=%s  parts=%s\n' "$(date -u -d "@$d" '+%F %T UTC')" "$d" "$parts"
  done
fi

echo
echo "=== kernel log (journalctl -k): OOM / panic / kill (last 50 lines) ==="
out="$(journalctl -k --no-pager 2>/dev/null | grep -iE 'oom|panic|kill|hung|tainted' | tail -50)"
if [ -n "$out" ]; then
  printf '%s\n' "$out"
else
  echo "(none in current boot — note: raw dmesg is restricted here, journalctl -k is the source)"
fi

echo
echo "=== previous boot's error log ==="
journalctl --boot=-1 -p err --no-pager 2>/dev/null | tail -30 || echo "(no previous boot log)"

echo
echo "=== current boot uptime / load ==="
uptime
EOF
