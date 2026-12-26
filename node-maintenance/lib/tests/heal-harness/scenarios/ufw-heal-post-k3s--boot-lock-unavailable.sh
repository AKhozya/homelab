# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
OUT_FILES=(/etc/ufw/ufw.conf /run/ufw-reload-due)
fake_uptime 5000
ufw_model
# A directory in place of the lock file: nobody holds the lock, so the boot unit must fail.
touch /harness/ufw/absent-ufw-logging-deny
mkdir /run/ufw-repair.lock
