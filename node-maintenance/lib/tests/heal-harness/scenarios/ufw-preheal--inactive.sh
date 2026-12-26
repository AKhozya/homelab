# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-preheal.sh
ufw_model
mkdir -p /var/lib/ufw-state && echo old >/var/lib/ufw-state/ufw-fingerprint
OUT_FILES=(/var/lib/ufw-state/ufw-fingerprint /etc/ufw/ufw.conf)
# A new node: the script must not turn UFW on.
echo inactive >/harness/ufw/status
touch /harness/ufw/absent-ufw-user-input
