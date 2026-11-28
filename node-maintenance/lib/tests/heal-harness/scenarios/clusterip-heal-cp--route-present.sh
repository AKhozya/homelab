# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/clusterip_heal_cp/files/clusterip-heal-cp.sh
OUT_FILES=(/var/lib/node-maintenance/clusterip-heal-cp.state)
stub_at /usr/local/sbin/clusterip-probe-cp.sh
# Not enp3s0: both route reads must use the configured interface.
export LAN_IFACE=eno1
ip_seq "default via 192.0.2.1 dev eno1 proto static|0"
behave_seq clusterip-probe-cp.sh "1 0"
# Advancing the clock at restart gives the two state writes distinct `last` values.
behave systemctl <<'EOF'
[ "$1" = restart ] && echo "$((FAKE_NOW + 200))" >/harness/now
EOF
