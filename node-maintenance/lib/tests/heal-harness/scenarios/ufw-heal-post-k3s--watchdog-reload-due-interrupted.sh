# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
ARGS=(--watchdog)
OUT_FILES=(/etc/ufw/ufw.conf /run/ufw-reload-due)
fake_uptime 5000
ufw_model
# The unit's timeout stopped the last run between the new chain and its reload: no failure is recorded,
# so there is no backoff.
touch /harness/ufw/empty-ufw-logging-deny
echo 0 >/run/ufw-reload-due
