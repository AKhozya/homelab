# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
ARGS=(--watchdog)
fake_uptime 1000
ufw_model
# UFW recovers, but phase H cannot check the kube-proxy jumps that the flush-all removed, because
# K3s does not run: exit 1.
echo inactive >/harness/ufw/status
echo skip >/harness/ufw/reload
stub_at /usr/local/sbin/telegram-notify.sh
