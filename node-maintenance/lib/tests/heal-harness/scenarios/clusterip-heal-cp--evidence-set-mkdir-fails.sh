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
mkdir -p /var/log/node-maintenance/clusterip-heal-cp
# If the set name is free, a mkdir error must end the save attempt.
cp /usr/bin/mkdir /usr/bin/mkdir.real
stub_at /usr/bin/mkdir
behave mkdir <<'EOF'
case "$*" in
*/var/log/node-maintenance/clusterip-heal-cp/*) echo "mkdir: cannot create directory: Input/output error" >&2; rc=1 ;;
*) /usr/bin/mkdir.real "$@"; rc=$? ;;
esac
EOF
