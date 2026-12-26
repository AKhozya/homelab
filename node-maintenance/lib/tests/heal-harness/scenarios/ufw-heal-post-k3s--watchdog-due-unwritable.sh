# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
ARGS=(--watchdog)
fake_uptime 5000
ufw_model
# The first six status reads fail, so the watchdog reaches phase C, which cannot write the due file.
# Phase D does not probe ufw-before-input, so only phase C can make this run fail.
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
