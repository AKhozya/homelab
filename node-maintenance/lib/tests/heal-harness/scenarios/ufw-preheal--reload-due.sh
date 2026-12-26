# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-preheal.sh
ufw_model
mkdir -p /var/lib/ufw-state && echo old >/var/lib/ufw-state/ufw-fingerprint
OUT_FILES=(/var/lib/ufw-state/ufw-fingerprint /etc/ufw/ufw.conf)
# No chain is missing, but an earlier reload failed and left an empty one.
touch /harness/ufw/empty-ufw-logging-deny
echo 100 >/run/ufw-reload-due
