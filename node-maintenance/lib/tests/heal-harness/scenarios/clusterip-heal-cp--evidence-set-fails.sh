# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/clusterip_heal_cp/files/clusterip-heal-cp.sh
OUT_FILES=(/var/lib/node-maintenance/clusterip-heal-cp.state)
stub_at /usr/local/sbin/clusterip-probe-cp.sh
export LAN_IFACE=enp3s0
behave_seq clusterip-probe-cp.sh "1 0"
# Advancing the clock at restart gives the two state writes distinct `last` values.
behave systemctl <<'EOF'
[ "$1" = restart ] && echo "$((FAKE_NOW + 200))" >/harness/now
EOF
mkdir -p /var/log/node-maintenance/clusterip-heal-cp/20261003T200000Z && echo old >/var/log/node-maintenance/clusterip-heal-cp/20261003T200000Z/k3s-journal.txt
mkdir -p /var/log/node-maintenance/clusterip-heal-cp/20261003T200000Z-1 && echo old >/var/log/node-maintenance/clusterip-heal-cp/20261003T200000Z-1/k3s-journal.txt
mkdir -p /var/log/node-maintenance/clusterip-heal-cp/20261003T200000Z-2 && echo old >/var/log/node-maintenance/clusterip-heal-cp/20261003T200000Z-2/k3s-journal.txt
mkdir -p /var/log/node-maintenance/clusterip-heal-cp/20261003T200000Z-3 && echo old >/var/log/node-maintenance/clusterip-heal-cp/20261003T200000Z-3/k3s-journal.txt
mkdir -p /var/log/node-maintenance/clusterip-heal-cp/20261003T200000Z-4 && echo old >/var/log/node-maintenance/clusterip-heal-cp/20261003T200000Z-4/k3s-journal.txt
mkdir -p /var/log/node-maintenance/clusterip-heal-cp/20261003T200000Z-5 && echo old >/var/log/node-maintenance/clusterip-heal-cp/20261003T200000Z-5/k3s-journal.txt
mkdir -p /var/log/node-maintenance/clusterip-heal-cp/20261003T200000Z-6 && echo old >/var/log/node-maintenance/clusterip-heal-cp/20261003T200000Z-6/k3s-journal.txt
mkdir -p /var/log/node-maintenance/clusterip-heal-cp/20261003T200000Z-7 && echo old >/var/log/node-maintenance/clusterip-heal-cp/20261003T200000Z-7/k3s-journal.txt
mkdir -p /var/log/node-maintenance/clusterip-heal-cp/20261003T200000Z-8 && echo old >/var/log/node-maintenance/clusterip-heal-cp/20261003T200000Z-8/k3s-journal.txt
mkdir -p /var/log/node-maintenance/clusterip-heal-cp/20261003T200000Z-9 && echo old >/var/log/node-maintenance/clusterip-heal-cp/20261003T200000Z-9/k3s-journal.txt
