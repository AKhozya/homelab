# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/clusterip_heal/files/clusterip-heal.sh
OUT_FILES=(/var/lib/node-maintenance/clusterip-heal.state /var/lib/k3s-agent-restart/cooldown)
stub_at /etc/node-maintenance/bin/clusterip-probe.sh
behave_seq clusterip-probe.sh "1"
# Earlier restarts in this window.
echo "$((FAKE_NOW - 900)) 1 5 $((FAKE_NOW - 600))" >/var/lib/node-maintenance/clusterip-heal.state
# The API server accepts the request but is not ready: no restart, no state change, no metric.
behave curl <<'EOF'
printf 503
EOF
