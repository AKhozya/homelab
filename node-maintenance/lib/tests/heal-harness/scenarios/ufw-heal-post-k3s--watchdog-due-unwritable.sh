# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
ARGS=(--watchdog)
fake_uptime 5000
ufw_model
# The first six status reads fail, so the watchdog goes on to phase C. The due file cannot be written, and
# the missing chain is none that phase D probes: only phase C reports the fault.
touch /harness/ufw/absent-ufw-before-input
ln -s /no-such-dir/due /run/ufw-reload-due
behave ufw <<'EOF2'
case "$*" in
status*)
	echo x >>/harness/ufw/reads
	if [ "$(wc -l </harness/ufw/reads)" -le 6 ]; then echo 'ERROR: problem running iptables'; rc=1; else echo 'Status: active'; fi
	;;
esac
EOF2
