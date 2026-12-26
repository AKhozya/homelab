# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall_preflight/files/firewall-preflight.sh
OUT_FILES=(/run/ufw-reload-due /var/lib/node_exporter/textfile/firewall_preflight_probe.counter)
behave date <<'EOF'
n=$(( $(cat /harness/clock 2>/dev/null || echo 0) + 1 )); echo "$n" >/harness/clock
if [ "${1:-}" = "+%s" ]; then echo $((FAKE_NOW + n * 5)); else echo "Fri Oct  2 20:00:00 UTC 2026"; fi
EOF
mkdir -p /etc/ufw && echo 'ENABLED=yes' >/etc/ufw/ufw.conf
printf '%s\n' '*filter' ':ufw-before-input - [0:0]' ':ufw-user-input - [0:0]' 'COMMIT' >/etc/ufw/user.rules
printf '%s\n' '*filter' ':ufw6-user-input - [0:0]' 'COMMIT' >/etc/ufw/user6.rules
behave iptables-save <<'EOF'
cat /harness-src/inputs/iptables-save.v4
EOF
behave ip6tables-save <<'EOF'
cat /harness-src/inputs/iptables-save.v6
EOF
# An earlier reload failed and left UFW inactive. The enable loads every rule, so none is due.
echo 100 >/run/ufw-reload-due
behave ufw <<'EOF'
case "$*" in
status*) if [ -e /harness/enabled ]; then echo 'Status: active'; else echo 'Status: inactive'; fi ;;
'--force enable') touch /harness/enabled; echo 'Firewall is active and enabled on system startup' ;;
esac
EOF
