# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
ARGS=(--watchdog)
fake_uptime 1000
ufw_model
# iptables cannot read a chain that is not known to be missing: no reload, exit 1.
touch /harness/ufw/unread-ufw-user-input
