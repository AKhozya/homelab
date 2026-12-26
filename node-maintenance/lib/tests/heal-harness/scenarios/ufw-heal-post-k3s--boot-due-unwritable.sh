# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
OUT_FILES=(/etc/ufw/ufw.conf /run/ufw-reload-due)
fake_uptime 5000
ufw_model
# The due file cannot be written. No probe covers this chain, so only phase C reports the fault: the
# reload still runs, and the exit code is 1.
touch /harness/ufw/absent-ufw-before-input
ln -s /no-such-dir/due /run/ufw-reload-due
