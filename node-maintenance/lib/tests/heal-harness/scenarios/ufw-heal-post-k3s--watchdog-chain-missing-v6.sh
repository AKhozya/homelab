# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
ARGS=(--watchdog)
fake_uptime 1000
ufw_model
# ufw status fails, but the rules are loaded: a reload, no flush-all.
touch /harness/ufw/absent-ufw6-user-input
