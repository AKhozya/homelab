# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall_preflight/files/firewall-preflight.sh
OUT_FILES=(/var/lib/node_exporter/textfile/firewall_preflight_probe.counter)
behave date <<'EOF'
n=$(( $(cat /harness/clock 2>/dev/null || echo 0) + 1 )); echo "$n" >/harness/clock
if [ "${1:-}" = "+%s" ]; then echo $((FAKE_NOW + n * 5)); else echo "Fri Oct  2 20:00:00 UTC 2026"; fi
EOF
# ufw status fails because a chain is missing. The rules can still be loaded: no flush-all, and no
# new chain.
ufw_model
touch /harness/ufw/absent-ufw6-user-input
