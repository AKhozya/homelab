# shellcheck shell=bash disable=SC2034
SCRIPT=node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh
ARGS=(--watchdog)
fake_uptime 1000
ufw_model
# UFW never comes back after the flush-all. Phases G and H must still repair the CNI jumps, and the
# script exits 1.
echo inactive >/harness/ufw/status
echo skip >/harness/ufw/reload
echo fail >/harness/ufw/enable
k3s_running
kube_proxy_model
stub_at /usr/local/sbin/telegram-notify.sh
kp iptables canary
kp iptables kube-services
kp iptables portmap
kp ip6tables canary
kp ip6tables kube-services
kp ip6tables jumps
OUT_FILES=(/run/ufw-heal-kube-proxy-resync)
