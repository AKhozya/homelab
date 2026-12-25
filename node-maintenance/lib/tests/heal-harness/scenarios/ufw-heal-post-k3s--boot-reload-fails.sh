# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
fake_uptime 1000
ufw_model
# Every reload fails, UFW still says active, and every canary chain exists: only the failed reload
# makes the script exit 1.
echo fail >/harness/ufw/reload
