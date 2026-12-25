# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
ARGS=(--watchdog)
fake_uptime 1000
ufw_model
# Another process's reload is in progress at the first read. The second read finds every chain.
touch /harness/ufw/blip-ufw-logging-deny
