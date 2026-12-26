# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
ARGS=(--watchdog)
OUT_FILES=(/etc/ufw/ufw.conf /run/ufw-reload-due)
fake_uptime 1000
ufw_model
# Every reload fails while UFW says active. The script deletes the empty chain it made, does not
# flush, and exits 1.
touch /harness/ufw/absent-ufw-logging-deny
echo fail >/harness/ufw/reload
