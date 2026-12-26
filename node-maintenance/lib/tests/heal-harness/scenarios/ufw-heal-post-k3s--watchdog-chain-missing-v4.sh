# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
ARGS=(--watchdog)
fake_uptime 1000
ufw_model
# UFW still says active, so only the canary check sees the fault. One reload, no flush-all.
touch /harness/ufw/absent-ufw-logging-deny
