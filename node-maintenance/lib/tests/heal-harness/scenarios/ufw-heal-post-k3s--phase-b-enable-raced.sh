# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
fake_uptime 1000
ufw_model
# Each force-enable reports success, but K3s turns UFW off again before the check. Phase E must still
# reload: the fourth reload works.
echo inactive >/harness/ufw/status
behave ufw <<'EOF2'
s=/harness/ufw
case "$*" in
reload)
	echo x >>"$s/reloads"
	if [ "$(wc -l <"$s/reloads")" -lt 4 ]; then echo 'Firewall not enabled (skipping reload)'; else echo active >"$s/status"; fi
	;;
'--force enable') echo 'Firewall is active and enabled on system startup' ;;
status*) echo "Status: $(cat "$s/status")" ;;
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
