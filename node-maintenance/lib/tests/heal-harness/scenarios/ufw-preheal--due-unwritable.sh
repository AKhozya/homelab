# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-preheal.sh
ufw_model
mkdir -p /var/lib/ufw-state && echo old >/var/lib/ufw-state/ufw-fingerprint
OUT_FILES=(/var/lib/ufw-state/ufw-fingerprint)
# The due file cannot be written, so the missing chain must stay missing and no reload may run.
touch /harness/ufw/absent-ufw-logging-deny
ln -s /no-such-dir/due /run/ufw-reload-due
