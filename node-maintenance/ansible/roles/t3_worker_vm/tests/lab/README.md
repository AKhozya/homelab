# Tests on a throwaway machine

CI runs `../test-offline.sh`, which replaces systemd, nftables and QEMU with stand-ins. The tests here use the real ones. Run them after a change to the role's units, scripts or firewall rule. They break the machine's network and its units on purpose, so never run them on a node.

| Test | Runs on | Proves | Takes |
|---|---|---|---|
| `role-cases.sh` | the workstation, against the test machine | the role itself: on, off, twice, half way, with a running guest, with the emergency mark | 15 min |
| `cases.sh` | the test machine | blocks, crashes, stops, races between the repair and `t3vm-off` | 20 min |
| `k3s.sh` | any Docker host | the rule and `first-load` on a real two-node k3s | 5 min |

## The test machine

An Arch Linux VM with about 14 GB of memory, 4 CPUs and systemd as the init system, with `nftables`, `iptables`, `python`, `dosfstools` and sudo without a password. QEMU always emulates the guest here, so the machine needs no KVM. If it is not x86, `edk2-ovmf` must be installed by hand from the x86 repository.

Set these on the workstation, from the repo's root:

```bash
export LAB_HOST=<name> LAB_ADDRESS=<its address> LAB_SSH="-F <ssh.config>"
role=node-maintenance/ansible/roles/t3_worker_vm
```

1. Build the small guest:

   ```bash
   docker build -q -t t3w-guest $role/files/guest && docker run --rm t3w-guest >guest.tar
   ```

2. Prepare the machine, again after each reboot of it:

   ```bash
   scp $LAB_SSH guest.tar $role/tests/lab/{cases.sh,lab-host.sh,faulty.nft} $LAB_HOST:/tmp/
   ssh $LAB_SSH $LAB_HOST sudo bash /tmp/lab-host.sh
   ```

3. Run the role's cases, then the cases on the machine:

   ```bash
   $role/tests/lab/role-cases.sh
   ANSIBLE_ROLES_PATH=$role/.. ANSIBLE_SSH_COMMON_ARGS=$LAB_SSH ansible-playbook -i $LAB_HOST, -e lab_address=$LAB_ADDRESS $role/tests/lab/play.yml
   ssh $LAB_SSH $LAB_HOST sudo bash /tmp/cases.sh
   ```

Both scripts take the names of single cases as arguments.

## The k3s test

```bash
$role/tests/lab/k3s.sh up && $role/tests/lab/k3s.sh rule && $role/tests/lab/k3s.sh first-load && $role/tests/lab/k3s.sh restart
$role/tests/lab/k3s.sh clean
```

`K3S_TAG` sets the k3s version. Use the one the nodes run.

`faulty.nft` is the first version of the rule. It cut a k3s node off from the others, so both tests load it as a control: a test that does not notice it proves nothing.
