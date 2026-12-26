# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
ARGS=(--watchdog)
OUT_FILES=(/etc/ufw/ufw.conf /run/ufw-reload-due)
fake_uptime 5000
ufw_model
# The same fault, but the reload failed less than 30 min ago: no repair, exit 1.
touch /harness/ufw/empty-ufw-logging-deny
echo 3300 >/run/ufw-reload-due
