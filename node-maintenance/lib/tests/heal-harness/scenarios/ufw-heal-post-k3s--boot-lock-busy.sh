# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
OUT_FILES=(/etc/ufw/ufw.conf /run/ufw-reload-due)
fake_uptime 5000
ufw_model
# Another repair holds the lock: the boot run changes nothing and exits 0.
touch /harness/ufw/absent-ufw-logging-deny
install -m 0755 /harness-src/stub.sh /usr/bin/flock
behave flock <<'EOF'
exit 1
EOF
