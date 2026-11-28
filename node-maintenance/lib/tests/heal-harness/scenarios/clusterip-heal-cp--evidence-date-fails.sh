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
# The state writes still need the fake epoch time.
behave date <<'EOF'
now="$(cat /harness/now 2>/dev/null || echo "$FAKE_NOW")"
case "$*" in
"+%s") echo "$now" ;;
"-u +%Y%m%dT%H%M%SZ") rc=1 ;;
*) echo "Sat Oct  3 20:00:00 UTC 2026" ;;
esac
EOF
