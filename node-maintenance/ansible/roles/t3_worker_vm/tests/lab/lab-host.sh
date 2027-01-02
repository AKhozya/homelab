#!/bin/bash
# Makes an Arch test machine look like a k3s worker to the t3_worker_vm role: the data volume, a pod bridge, a second
# node behind VXLAN, a LAN device, a pod, a ClusterIP. Root, on a throwaway VM only. Needs iptables, nftables, python3.
# After a reboot of the machine run it again. Then run the role: see README.md.
set -euo pipefail

mkdir -p /run/empty /mnt/vol /mnt/k8s-storage /run/fakepods /var/lib/node_exporter/textfile
chmod 700 /mnt/vol
mountpoint -q /mnt/k8s-storage || mount --bind /mnt/vol /mnt/k8s-storage
# The limit on all pods: leaves 10 GB for the rest of the machine.
awk '/^MemTotal/{printf "%d\n", $2 * 1024 - 10000000000}' /proc/meminfo >/run/fakepods/memory.max
sysctl -qw net.ipv4.ip_forward=1
own=$(ip -4 -o route get 1.1.1.1 | sed 's/.* src \([0-9.]*\).*/\1/')

# A LAN device, a pod, and a ClusterIP that leads to the pod.
if [ ! -e /run/netns/lan ]; then
  ip netns add lan
  ip link add vl type veth peer name vlan0 netns lan
  ip addr add 10.99.0.1/24 dev vl
  ip link set vl up
  ip -n lan addr add 10.99.0.2/24 dev vlan0
  ip -n lan addr add 10.42.0.7/32 dev vlan0
  ip -n lan link set vlan0 up
  ip -n lan link set lo up
  ip -n lan route add default via 10.99.0.1
  ip route add 10.42.0.7/32 via 10.99.0.2
  iptables -t nat -A OUTPUT -d 10.43.0.5 -p tcp --dport 80 -j DNAT --to 10.42.0.7:8080
fi
# The block check's packets go to a dummy card, not through the default route: a user-mode network under this machine,
# as Lima's, opens a socket for each of them and can run out of files.
cat >/usr/local/sbin/sink <<'X'
#!/bin/bash
ip link del sink0 2>/dev/null
[ "$1" = up ] || exit 0
ip link add sink0 type dummy
ip link set sink0 up
for a in 192.168.77.1 10.42.0.1 10.43.0.1 172.16.0.1 100.64.0.1 169.254.1.1 224.0.0.1; do ip route add "$a/32" dev sink0; done
X
chmod 755 /usr/local/sbin/sink
sink up

# A pod bridge and a second node behind VXLAN, for first-load.
if [ ! -e /run/netns/nodeb ]; then
  mkdir -p /var/lib/cni/networks/cbr0
  ip link add cni0 type bridge
  ip addr add 10.42.1.1/24 dev cni0
  ip link set cni0 up
  ip link add podx type dummy
  ip link set podx master cni0 up # a bridge without a pod has no IPv6 address
  ip netns add nodeb
  ip link add ua type veth peer name ub netns nodeb
  ip addr add 192.168.50.1/24 dev ua
  ip link set ua up
  ip -n nodeb addr add 192.168.50.2/24 dev ub
  ip -n nodeb link set ub up
  ip -n nodeb link set lo up
  ip link add flannel.1 type vxlan id 1 dstport 8472 local 192.168.50.1 remote 192.168.50.2 dev ua
  ip addr add 10.42.1.0/32 dev flannel.1
  ip link set flannel.1 up
  ip -n nodeb link add vb type vxlan id 1 dstport 8472 local 192.168.50.2 remote 192.168.50.1 dev ub
  ip -n nodeb addr add 10.42.5.1/24 dev vb
  ip -n nodeb link set vb up
  ip route add 10.42.5.0/24 dev flannel.1
  ip -n nodeb route add 10.42.1.0/24 dev vb
  sysctl -qw net.ipv4.conf.flannel/1.proxy_arp=1 # no flannel here that tells the other node the way
fi

serve() { # UNIT COMMAND...
  systemctl is-active -q "$1" || systemd-run -q --unit="$1" "${@:2}"
}
serve lanweb ip netns exec lan python3 -m http.server 8080 --directory /run/empty
serve hostweb -p DynamicUser=yes python3 -m http.server 9100 --directory /run/empty
serve loweb -p DynamicUser=yes python3 -m http.server 6444 --bind 127.0.0.1 --directory /run/empty
echo "ready: $own"
