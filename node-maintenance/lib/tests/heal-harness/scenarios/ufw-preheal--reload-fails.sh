# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-preheal.sh
ufw_model
mkdir -p /var/lib/ufw-state && echo old >/var/lib/ufw-state/ufw-fingerprint
OUT_FILES=(/var/lib/ufw-state/ufw-fingerprint /etc/ufw/ufw.conf)
# The fingerprint must go, so that the role's rules block runs.
touch /harness/ufw/absent-ufw-logging-deny
echo fail >/harness/ufw/reload
