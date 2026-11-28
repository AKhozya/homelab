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
mkdir -p /var/log/node-maintenance/clusterip-heal-cp/20260901T000000Z && echo old >/var/log/node-maintenance/clusterip-heal-cp/20260901T000000Z/k3s-journal.txt
mkdir -p /var/log/node-maintenance/clusterip-heal-cp/20260902T000000Z && echo old >/var/log/node-maintenance/clusterip-heal-cp/20260902T000000Z/k3s-journal.txt
mkdir -p /var/log/node-maintenance/clusterip-heal-cp/20260903T000000Z && echo old >/var/log/node-maintenance/clusterip-heal-cp/20260903T000000Z/k3s-journal.txt
mkdir -p /var/log/node-maintenance/clusterip-heal-cp/20260904T000000Z && echo old >/var/log/node-maintenance/clusterip-heal-cp/20260904T000000Z/k3s-journal.txt
mkdir -p /var/log/node-maintenance/clusterip-heal-cp/20260905T000000Z && echo old >/var/log/node-maintenance/clusterip-heal-cp/20260905T000000Z/k3s-journal.txt
mkdir -p /var/log/node-maintenance/clusterip-heal-cp/20260906T000000Z && echo old >/var/log/node-maintenance/clusterip-heal-cp/20260906T000000Z/k3s-journal.txt
# If rm blocks on the FIFO, the pruning budget must let the restart proceed.
mkfifo /harness/fifo
cp /usr/bin/rm /usr/bin/rm.real
stub_at /usr/bin/rm
behave rm <<'EOF'
case "$*" in
*/var/log/node-maintenance/clusterip-heal-cp/*) cat /harness/fifo ;;
*) /usr/bin/rm.real "$@"; rc=$? ;;
esac
EOF
