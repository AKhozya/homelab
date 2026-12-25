# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
ARGS=(--watchdog)
OUT_FILES=(/etc/ufw/ufw.conf /run/ufw-reload-due)
fake_uptime 5000
ufw_model
# UFW is inactive: a recent failed reload does not delay the repair.
echo inactive >/harness/ufw/status
echo 4900 >/run/ufw-reload-due
