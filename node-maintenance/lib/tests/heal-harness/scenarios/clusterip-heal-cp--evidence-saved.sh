# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/clusterip_heal_cp/files/clusterip-heal-cp.sh
OUT_FILES=(/var/lib/node-maintenance/clusterip-heal-cp.state)
stub_at /usr/local/sbin/clusterip-probe-cp.sh
export LAN_IFACE=enp3s0
behave_seq clusterip-probe-cp.sh "1 0"
# Each file must hold the restart count at save time.
for t in journalctl iptables-nft-save ip6tables-nft-save iptables-legacy-save ip6tables-legacy-save; do
	behave "$t" <<'EOF'
echo "$cmd"
cat /var/lib/node-maintenance/clusterip-heal-cp.state 2>/dev/null
EOF
done
# All five files must be complete when systemctl receives the restart request.
behave systemctl <<'EOF'
if [ "$1" = restart ]; then
	echo "$((FAKE_NOW + 200))" >/harness/now
	find /var/log/node-maintenance/clusterip-heal-cp -type f | sort | while read -r f; do echo "== $f"; cat "$f"; done
fi
EOF
