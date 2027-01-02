#!/usr/bin/env bash
# Offline tests for what joins the t3_worker_vm role to the rest of a node. They read the real settings of each node and
# run the real stop step from phase2.yml with stand-ins for its script. They also pass after the runbook's "Remove".
# Needs ansible-playbook and yq. Run: bash tests/test-wiring.sh
set -uo pipefail

role="$(cd "$(dirname "$0")/.." && pwd)"
T="$(mktemp -d)"
trap 'rm -rf "$T"' EXIT
bash_bin=$(command -v bash)
pass=0 fail=0
chk() { # NAME WANT GOT
  if [ "$2" = "$3" ]; then pass=$((pass + 1)); else
    echo "FAIL: $1 (want '$2', got '$3')"
    fail=$((fail + 1))
  fi
}

# ---- worker-node's settings fit the role ----
ans=$role/../..
cfg=$T/cfg
mkdir -p "$cfg"
touch "$cfg/ansible.cfg"
cat >"$cfg/render.yml" <<X
- hosts: all
  gather_facts: false
  tasks:
    - ansible.builtin.template: {src: "$ans/roles/k3s_config/templates/config.yaml.j2", dest: "$cfg/{{ inventory_hostname }}.yaml"}
    - ansible.builtin.include_vars: {file: "$role/defaults/main.yml", name: role_defaults}
    - ansible.builtin.copy:
        dest: "$cfg/{{ inventory_hostname }}.json"
        content: "{{ {'on': t3_worker_vm_enabled | default(role_defaults.t3_worker_vm_enabled), 'reserve': reserve, 'reserve_bytes': reserve | replace('Gi', 'G') | human_to_bytes,
          'need': t3_worker_vm_need_bytes | default(role_defaults.t3_worker_vm_need_bytes) | int,
          'stop_wait': t3_worker_vm_stop_wait | default(role_defaults.t3_worker_vm_stop_wait) | int,
          'max': t3_worker_vm_memory_max | default(role_defaults.t3_worker_vm_memory_max) | human_to_bytes,
          'ufw': ufw_rules_base + ufw_rules_group + ufw_rules_host} | to_json }}"
      vars: {reserve: "{{ k3s_system_reserved_memory | default('0') }}"}
X
ANSIBLE_CONFIG="$cfg/ansible.cfg" ansible-playbook -i "$ans/inventory.yml" -e ansible_connection=local \
  -e ansible_python_interpreter="$(command -v python3)" -e ansible_become=false "$cfg/render.yml" >"$T/out" 2>&1
chk "the settings of all four nodes render" "0 4 4" "$? $(find "$cfg" -name '*.yaml' | wc -l | tr -d ' ') $(find "$cfg" -name '*.json' | wc -l | tr -d ' ')"
get() { yq -p json -o yaml "$2" "$cfg/$1.json"; } # NODE EXPRESSION
port=$(sed -n 's/^ListenStream=\([0-9]*\)$/\1/p' "$role/files/units/t3vm-ssh.socket")
read -r grace limit < <(sed -n 's#.*cmd: "timeout --kill-after=\([0-9]*\) \([0-9]*\) /usr/local/lib/t3vm/phase2-stop.*#\1 \2#p' "$ans/phase2.yml")
for n in gmk-k3s-control-plane worker-node worker-node-2 immich-vm; do
  args="config=/etc/rancher/k3s/kubelet.yaml"
  [ "$(get $n .reserve)" = 0 ] || args+=" system-reserved=memory=$(get $n .reserve)"
  chk "$n: the kubelet reads its config file, and the reserve if there is one" "$args" "$(yq '."kubelet-arg" | join(" ")' "$cfg/$n.yaml")"
  rules=$(yq -p json -o json -I0 "[.ufw[] | select(.to_port == $port) | del(.comment) | sort_keys(.)]" "$cfg/$n.json")
  if [ "$(get $n .on)" = false ]; then
    chk "$n: the role is off, so its port is closed" "[]" "$rules"
    continue
  fi
  chk "$n: the role is on, and this is a physical worker" yes "$([[ $n = worker-node* ]] && echo yes)"
  chk "$n: 1 GiB or more between the reserve and what the start guard asks for, and between that and the VM's limit" "true true" \
    "$(get $n '[.reserve_bytes - .need >= 1073741824, .need - .max >= 1073741824] | join(" ")')"
  # t3vm.service.j2 sets TimeoutStopSec to the stop wait plus 10 s.
  chk "$n: systemd's limit for stopping the VM ends before the limit of phase 2" yes "$([ "$limit" -gt $(($(get $n .stop_wait) + 10)) ] && echo yes)"
  chk "$n: the firewall opens the port of the SSH socket, to the LAN only" \
    "[{\"from_ip\":\"192.168.1.0/24\",\"proto\":\"tcp\",\"rule\":\"allow\",\"to_port\":$port}]" "$rules"
done

# ---- phase 2: the stop step of phase2.yml itself, with stand-ins for the stop script ----
stop_file=$cfg/phase2-stop
# The role installs lib/NAME.sh as /usr/local/lib/t3vm/NAME. Without the script, the step's "removes" skips it silently.
chk "the step runs a program that the role installs" "1 phase2-stop.sh yes" "$(grep -c '/usr/local/lib/t3vm/phase2-stop {{' "$ans/phase2.yml") \
$(yq '.[] | select(.name == "Install the programs that the units run") | .loop[] | select(. == "phase2-stop.sh")' "$role/tasks/install.yml") \
$([ -s "$role/files/lib/phase2-stop.sh" ] && echo yes)"
chk "only the stop and its result carry the tag" "Stop the T3 worker VM (best effort)|Result of the T3 worker VM stop" \
  "$(yq '[.. | select(tag == "!!map" and .tags != null) | select(.tags | contains(["t3vm-stop"])) | .name] | join("|")' "$ans/phase2.yml")"
# Nothing else in the task, such as a "when", may decide whether it runs: the runs below are on localhost.
chk "what the stop task consists of" "name ansible.builtin.command register changed_when failed_when tags" \
  "$(yq '.[].tasks[] | select(.name == "Stop the T3 worker VM (best effort)") | keys | join(" ")' "$ans/phase2.yml")"
# If --kill-after=0, timeout never sends KILL.
chk "the step's limit, with the time before the KILL, is 180 s at most" yes \
  "$([ "$grace" -gt 0 ] && [ $((limit + grace)) -le 180 ] && echo yes)"
yq '[{"hosts": "localhost", "gather_facts": false, "tasks":
  ([.[].tasks[] | select(.tags != null) | select(.tags | contains(["t3vm-stop"]))] + [{"name": "Next", "ansible.builtin.debug": {"msg": "the play goes on"}}])}]' \
  "$ans/phase2.yml" | sed "s#/usr/local/lib/t3vm/phase2-stop#$stop_file#" >"$cfg/stop.tmpl"
stop_step() { # LIMIT: prints the exit code, the changes, the message and whether the play went on
  sed "s/--kill-after=$grace $limit /--kill-after=1 $1 /" "$cfg/stop.tmpl" >"$cfg/stop.yml"
  INVOCATION_ID=run-7 ANSIBLE_CONFIG="$cfg/ansible.cfg" ANSIBLE_LOCALHOST_WARNING=False ANSIBLE_INVENTORY_UNPARSED_WARNING=False ANSIBLE_NOCOLOR=1 \
    ansible-playbook -c local -e ansible_python_interpreter="$(command -v python3)" "$cfg/stop.yml" >"$T/out" 2>&1
  echo "$? $(grep -o 'changed=[0-9]*' "$T/out") $(sed -n 's/^ *"msg": //p' "$T/out" | tr '\n' ' ')"
}
on='"the play goes on" '
chk "a node without the role: nothing to stop" "0 changed=0 \"skipped, since $stop_file does not exist rc=0\" $on" "$(stop_step 20)"
stop_script() { printf '#!%s\n%s\n' "$bash_bin" "$1" >"$stop_file" && chmod 755 "$stop_file"; }
stop_script 'echo "stopped: qemu was 42 ($1)"'
chk "it stops the VM and hands over the run ID" "0 changed=1 \"stopped: qemu was 42 (run-7) rc=0\" $on" "$(stop_step 20)"
stop_script 'echo "stopped: qemu was 0"'
chk "no VM runs: no change" "0 changed=0 \"stopped: qemu was 0 rc=0\" $on" "$(stop_step 20)"
stop_script 'echo "skipped: run=$1"'
chk "a skip file: no change" "0 changed=0 \"skipped: run=run-7 rc=0\" $on" "$(stop_step 20)"
stop_script 'echo "VM still running: 42"; exit 1'
chk "the stop fails: the play goes on" "0 changed=1 \"VM still running: 42 rc=1\" $on" "$(stop_step 20)"
stop_script 'sleep 30'
chk "the stop hangs: the limit ends it, and the play goes on" "0 changed=1 \" rc=124\" $on" "$(stop_step 1)"

stop_script 'trap "" TERM; for _ in $(seq 150); do sleep 0.2; done'
# After a KILL, GNU timeout (Arch, macOS) dies of the signal itself: -9. The Rust one on GitHub's Ubuntu 26.04 exits with 137.
chk "the stop ignores the limit: it is killed, and the play goes on" "0 changed=1 \" rc=-9\" $on" "$(stop_step 1 | sed 's/ rc=137"/ rc=-9"/')"

echo "passed $pass, failed $fail"
[ "$fail" = 0 ]
