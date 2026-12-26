# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
ARGS=(--watchdog)
OUT_FILES=(/etc/ufw/ufw.conf /run/ufw-reload-due)
fake_uptime 5000
ufw_model
# Another repair holds the lock: this run changes nothing and exits 1.
touch /harness/ufw/absent-ufw-logging-deny
exec 7>/run/ufw-repair.lock && flock 7
