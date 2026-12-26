# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
ARGS=(--watchdog)
OUT_FILES=(/etc/ufw/ufw.conf /run/ufw-reload-due)
fake_uptime 5000
ufw_model
# A reload failed exactly 30 min before the second read and left an empty chain. Every check that lists the chain passes, but the
# reload is still due, so the watchdog reloads now.
touch /harness/ufw/empty-ufw-logging-deny
echo 3205 >/run/ufw-reload-due
