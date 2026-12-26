# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
ARGS=(--watchdog)
fake_uptime 1000
ufw_model
# The ufw program does not start, and no chain is missing: no reload, no flush-all, exit 1.
echo 'ERROR: cannot start' >/harness/ufw/status
