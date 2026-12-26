# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
ARGS=(--watchdog)
fake_uptime 1000
ufw_model
# The reload succeeds, but UFW then says inactive: exit 1.
echo inactive >/harness/ufw/status
echo inactive >/harness/ufw/after-reload
