# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
fake_uptime 1000
ufw_model
# Each force-enable reports success, but the check after it does not confirm that UFW is active: UFW is
# inactive, then the read fails, then only a comment says active. Phase E must still reload: the fourth
# reload works.
echo inactive >/harness/ufw/status
behave ufw <<'EOF2'
s=/harness/ufw
case "$*" in
reload)
	echo x >>"$s/reloads"
	if [ "$(wc -l <"$s/reloads")" -lt 4 ]; then echo 'Firewall not enabled (skipping reload)'; else echo active >"$s/status"; fi
	;;
'--force enable') echo x >>"$s/enables"; touch "$s/check"; echo 'Firewall is active and enabled on system startup' ;;
status*)
	n=1
	if [ -e "$s/check" ]; then rm "$s/check"; n=$(wc -l <"$s/enables"); fi
	case $n in
	1) echo "Status: $(cat "$s/status")" ;;
	2) echo 'Status: active'; rc=1 ;;
	*) printf '%s\n' 'Status: inactive' '22/tcp ALLOW IN Anywhere # Status: active' ;;
	esac
	;;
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
