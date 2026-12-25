#!/bin/bash
# ufw-preheal.sh — the firewall role runs this before it reads or changes any UFW rule. It creates
# each missing UFW chain, then reloads UFW to fill it.
#
# Exits 0 if the reload fails too: the serial firewall play would stop at this node. It deletes the
# drift fingerprint instead, so the role's rules block runs, and its rescue and the report play in
# node-config.yml handle a UFW that stays broken.
set -uo pipefail

UFW_BIN=/usr/sbin/ufw
# ufw_create_missing_chains in node-script-lib.sh reads these two.
# shellcheck disable=SC2034
IPTABLES=/usr/sbin/iptables
# shellcheck disable=SC2034
IP6TABLES=/usr/sbin/ip6tables
FINGERPRINT=/var/lib/ufw-state/ufw-fingerprint

# NODE_SCRIPT_LIB lets the offline tests point at the repo copy.
NODE_SCRIPT_LIB="${NODE_SCRIPT_LIB:-/usr/local/lib/node-maintenance/node-script-lib.sh}"
# shellcheck source=../../base_config/files/node-script-lib.sh
if ! . "$NODE_SCRIPT_LIB" || ! declare -F ufw_create_missing_chains ufw_drop_created_chains >/dev/null; then
    echo "cannot load $NODE_SCRIPT_LIB" >&2
    exit 1
fi

# A new node has no rules yet, so this must not turn UFW on: the rules block adds the SSH rule first.
if grep -qi '^Status: inactive' <<<"$("$UFW_BIN" status 2>&1)"; then
    echo "UFW_INACTIVE"
    exit 0
fi

created=$(ufw_create_missing_chains)
# Reload ONLY when a chain was actually missing. The reload
# exists to restore UFW rules over freshly-recreated chains; with nothing
# missing there is nothing to restore. An unconditional `ufw reload` on a
# healthy node is a full iptables flush+rebuild that races the k3s agent↔CP
# websocket tunnel (127.0.0.1:6444 client LB) — the reload dropped the
# tunnel on W2 2026-07-10, wedging the node NotReady and blackholing host
# SSH (65300) for ~90min until a manual power-cycle. Skip = idempotent no-op.
if [ -z "$created" ]; then
    echo "NOHEAL_NEEDED (no missing chains — ufw reload skipped)"
    exit 0
fi

if out=$("$UFW_BIN" reload 2>&1) && ! grep -qi 'skipping reload' <<<"$out"; then
    echo "RELOAD_OK, was missing: $created"
    exit 0
fi

# No second attempt: a failed reload sets ENABLED=no, and UFW then skips every later reload.
# UFW can still report active with part of its rules loaded, so the fingerprint can still match.
ufw_drop_created_chains <<<"$created"
rm -f "$FINGERPRINT"
echo "RELOAD_FAILED, was missing: $created — $out"
exit 0
