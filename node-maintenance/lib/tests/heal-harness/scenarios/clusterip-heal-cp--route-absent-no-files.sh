# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/clusterip_heal_cp/files/clusterip-heal-cp.sh
OUT_FILES=(/var/lib/node-maintenance/clusterip-heal-cp.state)
stub_at /usr/local/sbin/clusterip-probe-cp.sh
export LAN_IFACE=enp3s0
behave_seq clusterip-probe-cp.sh "1"
ip_seq "|0"
rm -f /var/lib/node_exporter/textfile/clusterip_heal_cp.prom /var/lib/node-maintenance/clusterip-heal-cp.state
