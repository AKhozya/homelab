#!/bin/bash
# The firewall rule and first-load on a real two-node k3s in Docker. Runs on any Docker host, touches no other cluster.
#   k3s.sh up          starts the nodes t3t-cp and t3t-w1, with a pod and a service on each
#   k3s.sh rule        traffic without a rule, with a faulty rule (control: it must break traffic), with the role's rule
#   k3s.sh first-load  a good rule stays, a faulty one goes at once, an interrupted load leaves nothing
#   k3s.sh restart     k3s on t3t-w1 restarts, and the rule survives it
#   k3s.sh clean
set -uo pipefail
here=$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)
lib=$here/../../files/lib
img=rancher/k3s:${K3S_TAG:-v1.37.4-k3s1} alpine=alpine:3.25.1 web=oven/bun:1.5.0-alpine
export vmuid=950 alpine
bad=0
say() { # NAME GOT WANT
  if [ "$2" = "$3" ]; then echo "PASS $1"; else
    echo "FAIL $1: got '$2', want '$3'"
    echo >>"$fails"
  fi
}
fails=$(mktemp)
trap 'rm -f "$fails"' EXIT
k() { docker exec -i t3t-cp kubectl "$@"; }
nft_() { docker exec -i t3t-nft nft "$@"; }
# The rule names a user. The containers have none, so it gets the number.
rule_file() { sed "s/\"t3vm\"/$vmuid/g" "$1"; }

clean() {
  docker rm -fv t3t-cp t3t-w1 t3t-nft >/dev/null 2>&1
  docker network rm t3t >/dev/null 2>&1
}

# As process 1, k3s moves itself into a child cgroup. Here it is a child, so that it can restart.
agent='cd /sys/fs/cgroup && mkdir -p init && xargs -n1 <cgroup.procs >init/cgroup.procs 2>/dev/null
sed "s/ / +/g; s/^/+/" cgroup.controllers >cgroup.subtree_control
while :; do k3s agent --prefer-bundled-bin >>/var/log/k3s.log 2>&1; sleep 1; done'

up() {
  set -e
  clean || :
  local n token
  token=$(openssl rand -hex 16)
  docker network create --subnet 172.29.0.0/24 t3t >/dev/null
  local opts=(-d --privileged --network t3t --tmpfs /run --tmpfs /var/run -v /var/lib/rancher/k3s -e "K3S_TOKEN=$token")
  docker run "${opts[@]}" --name t3t-cp --hostname t3t-cp --ip 172.29.0.2 "$img" server --prefer-bundled-bin \
    --disable traefik,metrics-server,servicelb,local-storage >/dev/null
  docker run "${opts[@]}" --name t3t-w1 --hostname t3t-w1 --ip 172.29.0.3 -e K3S_URL=https://172.29.0.2:6443 \
    --entrypoint sh "$img" -c "$agent" >/dev/null
  docker run -d --name t3t-nft --privileged --network container:t3t-w1 --volumes-from t3t-w1 "$alpine" sleep 99999 >/dev/null
  docker exec t3t-nft apk add -q bash iproute2 iputils nftables
  for _ in $(seq 60); do
    [ "$(k get nodes --no-headers 2>/dev/null | grep -cw Ready)" = 2 ] && break
    sleep 2
  done
  [ "$(k get nodes --no-headers | grep -cw Ready)" = 2 ]
  docker image inspect "$web" >/dev/null 2>&1 || docker pull -q "$web" >/dev/null
  for n in cp w1; do
    docker save "$web" | docker exec -i "t3t-$n" ctr -n k8s.io images import - >/dev/null
    k create -f - >/dev/null <<Y
apiVersion: v1
kind: Pod
metadata: {name: p-$n, labels: {app: p-$n}}
spec:
  nodeName: t3t-$n
  terminationGracePeriodSeconds: 1
  containers:
  - name: c
    image: $web
    imagePullPolicy: IfNotPresent
    command: [bun, -e, "Bun.serve({port: 8080, fetch: () => new Response('hello-$n')})"]
    readinessProbe: {tcpSocket: {port: 8080}, periodSeconds: 2}
---
apiVersion: v1
kind: Service
metadata: {name: s-$n}
spec: {type: NodePort, selector: {app: p-$n}, ports: [{port: 80, targetPort: 8080}]}
Y
  done
  k wait --for=condition=Ready pod/p-cp pod/p-w1 --timeout=180s >/dev/null
  k -n kube-system rollout status deploy/coredns --timeout=180s >/dev/null
  k get nodes -o wide
}

addresses() {
  pod_cp=$(k get pod p-cp -o jsonpath='{.status.podIP}')
  pod_w1=$(k get pod p-w1 -o jsonpath='{.status.podIP}')
  svc_cp=$(k get svc s-cp -o jsonpath='{.spec.clusterIP}')
  svc_w1=$(k get svc s-w1 -o jsonpath='{.spec.clusterIP}')
  port_w1=$(k get svc s-w1 -o jsonpath='{.spec.ports[0].nodePort}')
  [ -n "$pod_cp" ] && [ -n "$pod_w1" ] && [ -n "$port_w1" ] || {
    echo "the cluster is not up: k3s.sh up"
    exit 2
  }
}
# try NAME WANT(ok|no) COMMAND...: up to three tries
try() {
  local name=$1 want=$2 got=no
  shift 2
  for _ in 1 2 3; do
    if timeout 12 bash -c '"$@"' _ "$@" >/dev/null 2>&1; then
      got=ok
      break
    fi
  done
  say "$name" "$got" "$want"
}
pod_get() { k exec "p-$1" -- wget -qO- -T 3 "http://$2"; }
as_vm() { docker run --rm --network container:t3t-w1 --user "$vmuid" "$alpine" "$@"; }
export -f k pod_get as_vm
# These leave W1 in packets that the kernel sends without an owner (VXLAN, ping replies).
traffic() { # WANT
  try "pod on W1 -> pod on CP" "$1" pod_get w1 "$pod_cp:8080" &
  try "pod on CP -> pod on W1" "$1" pod_get cp "$pod_w1:8080" &
  try "pod on W1 -> service on CP" "$1" pod_get w1 "$svc_cp" &
  try "pod on CP -> service on W1" "$1" pod_get cp "$svc_w1" &
  try "pod on W1 -> cluster DNS" "$1" k exec p-w1 -- nslookup -timeout=3 s-cp.default.svc.cluster.local &
  try "CP -> W1 ping" "$1" docker exec t3t-cp ping -c1 -W3 172.29.0.3 &
  wait
}
always() {
  try "CP -> NodePort on W1" ok docker exec t3t-cp wget -qO- -T 3 "http://172.29.0.3:$port_w1" &
  try "root on W1 -> pod on W1" ok docker exec t3t-nft wget -qO- -T 3 "http://$pod_w1:8080" &
  try "root on W1 -> API server" ok docker exec t3t-nft nc -z -w 3 172.29.0.2 6443 &
  try "kubectl exec on W1" ok k exec p-w1 -- true &
  wait
}
vm_user() { # WANT
  try "user t3vm -> pod on CP" "$1" as_vm wget -qO- -T 3 "http://$pod_cp:8080" &
  try "user t3vm -> pod on W1" "$1" as_vm wget -qO- -T 3 "http://$pod_w1:8080" &
  try "user t3vm -> service" "$1" as_vm wget -qO- -T 3 "http://$svc_cp" &
  try "user t3vm -> NodePort on W1's own address" "$1" as_vm wget -qO- -T 3 "http://172.29.0.3:$port_w1" &
  try "user t3vm -> API server" "$1" as_vm nc -z -w 3 172.29.0.2 6443 &
  try "user t3vm -> internet" ok as_vm nc -z -w 5 1.1.1.1 443 &
  wait
}

rule() {
  addresses
  nft_ delete table inet t3vm 2>/dev/null
  echo "== no rule"
  always
  traffic ok
  vm_user ok
  echo "== faulty rule"
  rule_file "$here/faulty.nft" | nft_ -f -
  traffic no
  always
  nft_ delete table inet t3vm
  echo "== the role's rule"
  rule_file "$lib/t3vm.nft" | nft_ -f -
  sleep 2
  always
  traffic ok
  vm_user no
}

restart() {
  addresses
  echo "== k3s on W1 restarts, and nobody loads the rule again"
  rule_file "$lib/t3vm.nft" | nft_ -f -
  local table old new
  first_k3s() { docker exec t3t-w1 pidof k3s | tr ' ' '\n' | sort -n | head -1; }
  table=$(nft_ list table inet t3vm)
  old=$(first_k3s)
  docker exec t3t-w1 kill "$old"
  sleep 12
  for _ in $(seq 40); do
    new=$(first_k3s)
    [ -n "$new" ] && [ "$new" != "$old" ] &&
      docker exec t3t-w1 wget -qO- http://127.0.0.1:10256/healthz >/dev/null 2>&1 && break
    sleep 1
  done
  say "k3s is a new process" "$([ -n "$new" ] && [ "$new" != "$old" ] && echo yes)" yes
  say "the rule is there, unchanged" "$(nft_ list table inet t3vm)" "$table"
  k wait --for=condition=Ready node/t3t-w1 pod/p-w1 --timeout=60s >/dev/null
  always
  traffic ok
  vm_user no
}

first_load() {
  addresses
  local o s
  on_w1() { docker exec t3t-nft bash -c "$1"; }
  docker exec -i t3t-nft sh -c 'cat >/tmp/first-load' <"$lib/first-load.sh"
  rule_file "$lib/t3vm.nft" | docker exec -i t3t-nft sh -c 'cat >/tmp/good.nft'
  rule_file "$here/faulty.nft" | docker exec -i t3t-nft sh -c 'cat >/tmp/faulty.nft'
  load() { on_w1 "LOAD='nft -f /tmp/$1.nft' OFF='nft delete table inet t3vm' bash /tmp/first-load" 2>&1; }
  left() {
    on_w1 'echo $(nft list tables | grep -c t3vm) $(ip netns list | grep -c t3vcheck) $(ip link | grep -c t3vcheck) \
      $(grep -l t3vm-check /var/lib/cni/networks/cbr0/* 2>/dev/null | wc -l)'
  }
  nft_ delete table inet t3vm 2>/dev/null
  echo "== first-load, faulty rule"
  o=$(load faulty)
  say "switched off: exit, rule and leftovers" "$? $(left)" "1 0 0 0 0"
  say "  all three kinds of traffic noticed, and back" "$(grep -c 'no answer' <<<"$o") $(grep -c 'traffic is back' <<<"$o")" "3 1"
  o=$(on_w1 "LOAD='nft -f /tmp/faulty.nft' OFF=true bash /tmp/first-load" 2>&1)
  say "the emergency stop does not remove it: says so, blames nothing else" \
    "$? $(grep -c 'STILL LOADED' <<<"$o") $(grep -c 'WITHOUT THE RULE' <<<"$o")" "1 1 0"
  nft_ delete table inet t3vm
  # From the emergency stop on, nft does not answer.
  o=$(on_w1 "mkdir -p /tmp/bin && printf '%s\n' '#!/bin/sh' '[ ! -e /tmp/mute ] || exit 1' 'exec /usr/sbin/nft \"\$@\"' >/tmp/bin/nft
    chmod 755 /tmp/bin/nft; PATH=/tmp/bin:\$PATH LOAD='nft -f /tmp/faulty.nft' OFF='touch /tmp/mute' bash /tmp/first-load; echo exit \$?; rm /tmp/mute" 2>&1)
  say "nft does not answer after the emergency stop: says so, blames nothing else" \
    "$(grep -c 'exit 1' <<<"$o") $(grep -c 'NFT DOES NOT ANSWER' <<<"$o") $(grep -c 'WITHOUT THE RULE' <<<"$o")" "1 1 0"
  o=$(load good)
  say "a faulty rule that is there already: switched off" "$? $(left) $(grep -c 'traffic is back' <<<"$o")" "1 0 0 0 0 1"
  echo "== first-load, the role's rule"
  o=$(load good)
  say "stays" "$? $(left)" "0 1 0 0 0"
  o=$(load good)
  say "a second call only checks" "$? $(left) $(grep -c already <<<"$o")" "0 1 0 0 0 1"
  nft_ delete table inet t3vm
  on_w1 'mkdir -p /etc/t3vm && touch /etc/t3vm/off'
  o=$(load good)
  say "with the emergency mark: loads nothing" "$? $(left)" "2 0 0 0 0"
  on_w1 'rm /etc/t3vm/off'
  # Without the exit status, half a list of nodes would pass for a full one.
  o=$(on_w1 "mkdir -p /tmp/ipbin && printf '%s\n' '#!/bin/sh' '/sbin/ip \"\$@\" || exit' 'case \"\$*\" in *flannel.1) exit 1 ;; esac' >/tmp/ipbin/ip
    chmod 755 /tmp/ipbin/ip; PATH=/tmp/ipbin:\$PATH LOAD='nft -f /tmp/good.nft' OFF=true bash /tmp/first-load; echo exit \$?" 2>&1)
  say "the list of the other nodes breaks off: loads nothing" "$(left) $(grep -c 'exit 2' <<<"$o") $(grep -c 'no list of' <<<"$o")" "0 0 0 0 1 1"
  for s in TERM HUP INT; do
    o=$(on_w1 "set -m
      LOAD='nft -f /tmp/good.nft' OFF='nft delete table inet t3vm' bash /tmp/first-load & p=\$!
      for _ in \$(seq 200); do nft list tables | grep -q t3vm && break; sleep 0.1; done
      nft list tables | grep -q t3vm && echo loaded
      kill -$s -\$p; sleep 0.05; kill -$s -\$p 2>/dev/null; wait \$p; echo exit \$?" 2>&1)
    say "$s right after the load: nothing left" "$(left) $(grep -c 'exit 1' <<<"$o") $(grep -c '^loaded' <<<"$o")" "0 0 0 0 1 1"
  done
  on_w1 "nft add table inet cut; nft add chain inet cut o '{ type filter hook output priority 0; }'
    nft add rule inet cut o udp dport 8472 drop"
  o=$(load good)
  say "the other node does not answer before the rule: loads nothing" "$? $(left)" "2 0 0 0 0"
  nft_ delete table inet cut
}

# Outside the `case`: bash ignores `set -e` in everything beside its `||`, and a half-built cluster would pass.
if [ "${1:-}" = up ]; then
  up
  exit
fi
case ${1:-} in
rule | restart | clean) "$1" ;;
first-load) first_load ;;
*) sed -n '2,7s/^# *//p' "$0" && exit 2 ;;
esac || bad=1
[ ! -s "$fails" ] && [ "$bad" = 0 ]
