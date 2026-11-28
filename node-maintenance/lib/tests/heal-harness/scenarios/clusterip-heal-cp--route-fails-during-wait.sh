# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/clusterip_heal_cp/files/clusterip-heal-cp.sh
OUT_FILES=(/var/lib/node-maintenance/clusterip-heal-cp.state)
stub_at /usr/local/sbin/clusterip-probe-cp.sh
export LAN_IFACE=enp3s0
# Seeded files: write_state writes one line and emit_metric writes no "# seeded" line, so any write shows.
printf '%s\n' '# seeded' 'node_clusterip_heal_wedged 0' 'node_clusterip_heal_restarts_total 5' 'node_clusterip_heal_giveup 0' >/var/lib/node_exporter/textfile/clusterip_heal_cp.prom
printf '%s\n' "$((FAKE_NOW - 100)) 1 5 $((FAKE_NOW - 1000))" seed >/var/lib/node-maintenance/clusterip-heal-cp.state
behave_seq clusterip-probe-cp.sh "1 1"
ip_seq "default via 192.0.2.1 dev enp3s0 proto static|0" "|3"
echo "$((FAKE_NOW - 20))" >/run/ufw-heal-kube-proxy-resync
# The waits advance the fake clock, so the resync stamp ages as it does on a node.
behave sleep <<'EOF'
echo "$(( $(cat /harness/now 2>/dev/null || echo "$FAKE_NOW") + $1 ))" >/harness/now
EOF
