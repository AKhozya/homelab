# shellcheck shell=bash disable=SC2034
# UFW is disabled, so `ufw reload` exits 0 but prints a skip. Phase B must treat that as a no-op and
# force-enable; the status read after the enable reports active, which reaches the post-enable verify.
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
mkdir -p /etc/ufw && echo 'ENABLED=yes' >/etc/ufw/ufw.conf
ARGS=(--watchdog)
# An earlier reload failed. The enable loads every rule, so afterwards none is due.
OUT_FILES=(/run/ufw-reload-due)
echo 100 >/run/ufw-reload-due
fake_uptime 1000
behave ufw <<'EOF2'
case "$*" in
reload) echo 'Firewall not enabled (skipping reload)' ;;
'--force enable') touch /harness/ufw-enabled; echo 'Firewall is active and enabled on system startup' ;;
status*) if [ -e /harness/ufw-enabled ]; then echo 'Status: active'; else echo 'Status: inactive'; fi ;;
esac
EOF2
# The flush-all in phase B makes phases G and H run. Here they find every rule in place.
k3s_running
kube_proxy_model
for fam in iptables ip6tables; do
	kp $fam canary
	kp $fam kube-services
	kp $fam jumps
done
