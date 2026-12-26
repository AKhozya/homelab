# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
ARGS=(--watchdog)
fake_uptime 1000
ufw_model
# Every reload fails and ufw status fails too: no flush-all.
touch /harness/ufw/absent-ufw6-user-input
echo fail >/harness/ufw/reload
