#!/bin/bash
# ufw-preheal.sh — the firewall role runs this before it reads or changes any UFW rule.
#
# Exits 0 if the repair fails too, so the serial firewall play goes on with the other nodes. The
# report play in node-config.yml fails this node if stdout holds REPAIR_FAILED.
# A failure also deletes the drift fingerprint, so the role's rules block runs. If the lock is busy,
# the role skips that block until the next run.
set -uo pipefail

# The functions in node-script-lib.sh read these four.
# shellcheck disable=SC2034
UFW_BIN=/usr/sbin/ufw UFW_CONF=/etc/ufw/ufw.conf IPTABLES=/usr/sbin/iptables IP6TABLES=/usr/sbin/ip6tables
FINGERPRINT=/var/lib/ufw-state/ufw-fingerprint

# NODE_SCRIPT_LIB lets the offline tests point at the repo copy.
NODE_SCRIPT_LIB="${NODE_SCRIPT_LIB:-/usr/local/lib/node-maintenance/node-script-lib.sh}"
# shellcheck source=../../base_config/files/node-script-lib.sh
if ! . "$NODE_SCRIPT_LIB" || ! declare -F ufw_create_missing_chains ufw_drop_created_chains ufw_repair_lock ufw_reload >/dev/null; then
    echo "cannot load $NODE_SCRIPT_LIB" >&2
    exit 1
fi

# The boot healer, the longest holder of the lock, ends within 5 min.
if ! ufw_repair_lock 300; then
    rm -f "$FINGERPRINT"
    echo "REPAIR_FAILED: LOCK_BUSY, another firewall repair still holds $UFW_REPAIR_LOCK, or it cannot be opened"
    exit 0
fi

# A new node has no rules yet, so this must not turn UFW on: the rules block adds the SSH rule first.
if grep -qi '^Status: inactive' <<<"$("$UFW_BIN" status 2>&1)"; then
    echo "UFW_INACTIVE"
    exit 0
fi

if ! created=$(ufw_create_missing_chains); then
    rm -f "$FINGERPRINT"
    ufw_drop_created_chains <<<"$created"
    echo "REPAIR_FAILED: cannot write $UFW_RELOAD_DUE"
    exit 0
fi
# Reload only if a repair needs it. On 2026-07-10 a reload on a healthy W2 cut the k3s agent's tunnel
# to the CP: the node went NotReady and refused SSH for about 90 min, until a power cycle.
if [ -z "$created" ] && [ ! -e "$UFW_RELOAD_DUE" ]; then
    echo "NOHEAL_NEEDED (no missing chains — ufw reload skipped)"
    exit 0
fi

if ufw_reload; then
    echo "RELOAD_OK, was missing: ${created:-nothing, an earlier reload failed}"
    exit 0
fi

# UFW can still report active with part of its rules loaded, so the fingerprint can still match.
ufw_drop_created_chains <<<"$created"
rm -f "$FINGERPRINT"
echo "REPAIR_FAILED: ufw reload, was missing: ${created:-nothing} — $UFW_RELOAD_OUT"
exit 0
