#!/bin/bash
# Loads the firewall rule for the first time and proves that this node's own traffic survives it. Root.
# If the rule is there already, only the second half of the test runs.
# If anything that worked before stops working, t3vm-off removes the rule at once. It says so if it cannot.
# Exit 0: safe. 2: nothing was loaded. 1: not proven, or interrupted. If the load had begun, t3vm-off ran, and the output says
# whether the rule is still loaded.
#
# The faulty kind of rule drops packets that the kernel sends without an owner, so each ping below needs one of them:
# flannel's packets to another node, and a ping reply over IPv4 and IPv6.
set -u
# For the tests only. NO6= (set but empty) leaves the IPv6 ping out.
load=${LOAD:-systemctl start t3vm-wall.service} off=${OFF:-/usr/local/sbin/t3vm-off}

leases=/var/lib/cni/networks/cbr0 ns=t3vcheck lease=
# 1 from the load until the last ping: if the script ends in between, clean() runs t3vm-off.
open=0
clean() {
  trap '' INT TERM HUP PIPE
  if [ "$open" = 1 ]; then
    echo "interrupted before the rule was proven"
    $off
  fi
  ip netns del "$ns" 2>/dev/null
  ip link del "$ns" 2>/dev/null
  [ -z "$lease" ] || rm -f "$lease"
}
trap clean EXIT
trap 'exit 1' INT TERM HUP # a dropped SSH session sends several

switch_off() {
  trap '' INT TERM HUP PIPE
  $off
  open=0
}
void() {
  echo "nothing loaded: $*"
  exit 2
}

[ ! -e /etc/t3vm/off ] || void "the emergency mark /etc/t3vm/off exists"
tables=$(nft list tables) || void "nft does not answer"
there=0
if grep -qw 'inet t3vm' <<<"$tables"; then there=1; fi

# A pod address of our own, reserved in the list that k3s's address plugin keeps, so that no pod gets it meanwhile.
gw=$(ip -4 -o addr show cni0 | awk '{print $4}')
net=${gw%.*}
{ [ -n "$gw" ] && [ -d "$leases" ]; } || void "no pod network here"
for n in $(seq 254 -1 200); do
  if (set -C && echo t3vm-check >"$leases/$net.$n") 2>/dev/null; then
    lease=$leases/$net.$n
    break
  fi
done
[ -n "$lease" ] || void "no free pod address"
pod=$net.${lease##*.}
node=$(ip -4 -o route get 1.1.1.1 | sed 's/.* src \([0-9.]*\).*/\1/')
v6=$(ip -6 -o addr show cni0 scope link | awk '{sub("/.*", "", $4); print $4; exit}')
# The veth interface on the node has the same name as the namespace.
{ ip netns add "$ns" && ip link add "$ns" type veth peer name eth0 netns "$ns" &&
  ip link set "$ns" master cni0 up; } || void "no test pod"
{ ip -n "$ns" addr add "$pod/${gw#*/}" dev eth0 && ip -n "$ns" link set eth0 up &&
  ip -n "$ns" route add default via "${gw%/*}"; } || void "no test pod"
mapfile -t far < <(
  set -o pipefail
  ip -4 route show dev flannel.1 | awk '{sub("0/24", "1", $1); print $1}'
)
wait "$!" || void "no list of the other nodes"
[ "${#far[@]}" -gt 0 ] || void "no other node"

answers() { ip netns exec "$ns" ping -c1 -W2 "$1" >/dev/null 2>&1; }
# Prints what does not answer, two tries each.
check() {
  local rc=0 t
  for t in "$node" ${NO6-"$v6%eth0"} "${far[@]}"; do
    if [ "$t" = %eth0 ]; then
      echo "  no IPv6 address on cni0"
      rc=1
    elif ! answers "$t" && ! answers "$t"; then
      echo "  no answer from $t"
      rc=1
    fi
  done
  return "$rc"
}

sleep 3
if [ "$there" = 1 ]; then
  echo "the rule was there already"
else
  check || void "the traffic does not work without the rule either"
  echo "before: $pod reaches $node over IPv4 and IPv6, and ${#far[@]} other nodes"
  open=1
  $load || {
    echo "the rule did not load"
    switch_off
    exit 1
  }
fi
open=1
nft list table inet t3vm >/dev/null || {
  echo "the rule is not there"
  switch_off
  exit 1
}
for _ in 1 2 3; do
  if ! check; then
    echo "the rule hurts this node's traffic"
    switch_off
    if ! tables=$(nft list tables); then
      echo "NFT DOES NOT ANSWER, so the rule may still be loaded and hurt this node. Once it answers: sudo nft delete table inet t3vm"
    elif grep -qw 'inet t3vm' <<<"$tables"; then
      echo "THE RULE IS STILL LOADED, and it hurts this node. Delete it: sudo nft delete table inet t3vm"
    elif check; then
      echo "traffic is back"
    else
      echo "TRAFFIC IS STILL BROKEN WITHOUT THE RULE, so something else is probably the cause, such as a node that is down"
      echo "Once that works again: sudo rm /etc/t3vm/off, and repeat what you did"
    fi
    exit 1
  fi
  sleep 1
done
open=0
echo "after: all of it still works. The rule stays"
