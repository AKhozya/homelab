# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-preheal.sh
ufw_model
mkdir -p /var/lib/ufw-state && echo old >/var/lib/ufw-state/ufw-fingerprint
OUT_FILES=(/var/lib/ufw-state/ufw-fingerprint)
# Another repair holds the lock, and the wait of 300 s ends in vain.
install -m 0755 /harness-src/stub.sh /usr/bin/flock
behave flock <<'EOF'
exit 1
EOF
