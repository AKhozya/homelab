# T3 Code worker VM

A virtual machine on a physical worker, in which T3 Code runs coding agents. The role `t3_worker_vm` installs it. The [design](../superpowers/specs/2026-12-31-t3-worker-vm-design.md) says why each part is the way it is.

**State, 2027-01-02:** the role is on for `worker-node` and off for every other node. Each configuration run puts its units and scripts in place there. No VM exists. If no operator has installed or validated one, the units stay off and the role does not load its nftables rule. Only phase 2 calls a script of the role, `phase2-stop`, which then finds nothing to stop. The design's "Order of work" lists the next steps.

Every command here runs on the node, as an operator with sudo. Agents have no sudo there.

## Where things are

| Thing | Where |
|---|---|
| Switch | `t3_worker_vm_enabled` in the node's file under `node-maintenance/ansible/host_vars/` |
| Sizes | `node-maintenance/ansible/roles/t3_worker_vm/defaults/main.yml` |
| Memory reserve, firewall port | `k3s_system_reserved_memory` and `ufw_rules_host` in the node's file under `host_vars/` |
| Disk | `/mnt/k8s-storage/t3vm`. No backup, by design |
| SSH into the VM | port 65322 of the node |
| Marks | `/etc/t3vm/installed`: a VM belongs here. `/etc/t3vm/off`: emergency stop. `/etc/t3vm/removing`: a removal has begun |
| State | `systemctl list-units 't3vm*'` and `cat /var/lib/node_exporter/textfile/t3vm.prom` |

The guest cannot reach the LAN, a node, a pod or a Service. Two blocks refuse its packets to every private address, and each works without the other:

- `IPAddressDeny` on `t3vm.slice` refuses what any process in the slice sends.
- The nftables table `inet t3vm` drops what the user `t3vm` sends.

`t3vm-state.timer` tests both every minute with a packet to six private IPv4 ranges, and cuts the VM's network if one block is missing.

## Stop it now

If you suspect that the VM or its firewall rule hurts the node:

```bash
sudo t3vm-off
```

It stops the VM's network, and then removes the firewall rule. If it cannot confirm both, it prints `FAILED` with the reason. The rule stays if nothing proves that the network has stopped, or if the script cannot write its mark `/etc/t3vm/off`, for example because the disk is full. The script then prints the command that deletes the rule. After that command only the block on the slice keeps the VM away from the LAN, so stop the VM too.

After a success the VM itself runs on without a network. Nothing starts the network or the rule again, not even a reboot or a configuration run, until you undo it:

```bash
sudo rm /etc/t3vm/off && sudo systemctl start t3vm-net.service
```

If it could not write the mark, the undo is different. The script then also stops the timers and asks systemd to stop the VM, which can take up to 150 seconds. If one of these fails, the output says so. None of it lasts: a reboot or the next configuration run starts everything again. Make room on the disk first. Then choose:

| You want | Run |
|---|---|
| the network to stay off | `sudo t3vm-off` again. With the mark in place, it also removes the rule. To undo that later: `sudo rm /etc/t3vm/off`, and then the command below |
| everything back | `sudo systemctl start t3vm-state.timer t3vm-start.timer`. The VM starts with its network, the rule and the check, but not before the node has been up for 5 minutes, its disk is mounted and the pods' memory limit leaves room |

To stop the VM as well: `sudo systemctl stop t3vm.service`. This takes up to 150 seconds. A reboot starts it again.

**Never run `systemctl restart t3vm-wall.service`.** A restart deletes the rule before it loads it again. `systemctl reload` replaces it in one step.

## When an alert fires

| Alert | Look at | Usual cause and next step |
|---|---|---|
| `T3WorkerDown` | `systemctl status t3vm t3vm-net t3vm-fence t3vm-ssh.socket`, `ls /etc/t3vm` | see the table below |
| `T3WorkerRestarting` | `journalctl -u t3vm` | QEMU crashes. If the journal says "oom-kill" or "status=9/KILL", look in `journalctl -k`. "Memory cgroup out of memory" there: the VM reached its limit `t3_worker_vm_memory_max`. "Out of memory" alone: the whole node ran short, so do not raise the limit. Neither: the cause is unknown. A person, the stop step or `systemd-oomd` can have killed it (`journalctl -u systemd-oomd`), or the kernel's lines are gone |
| `T3WorkerUnfenced` | `ls /etc/t3vm`, `journalctl -u t3vm-fence` | If `/etc/t3vm/off` exists, someone ran `t3vm-off`. The alert then stays on purpose until you undo it, see above. Otherwise the line "block missing" names the block. The VM has no network until both hold. `systemctl start t3vm-net.service` loads the firewall rule again and checks. If the slice's block is missing, look in `/run/systemd/system/t3vm.slice.d` and at the last systemd upgrade |
| `T3WorkerStateMissing` | `systemctl status t3vm-state.timer t3vm-state.service` | The check does not run, so nothing proves the blocks. If you cannot repair it at once, run `t3vm-off` |
| `T3WorkerForcedStop` | `journalctl -u t3vm` | The guest did not shut down within 140 seconds. Work that was not yet on its disk is lost. After a reboot it starts again by itself, otherwise with `sudo systemctl start t3vm` |

If `T3WorkerDown` fires:

| If | Cause | Next step |
|---|---|---|
| `/etc/t3vm/off` exists | someone ran `t3vm-off` | undo it, see above |
| `t3vm` is "activating" | it waits until the pods' memory limit leaves room for the VM | check the kubelet's memory reserve |
| `t3vm` is "failed" | a forced stop, see `T3WorkerForcedStop` | `sudo systemctl start t3vm` |
| `t3vm` runs and `t3vm-net` does not | a block could not be proven, or this node has no route | `journalctl -u t3vm-fence`. "no route: cannot check": repair the node's routes, and the network comes back by itself. Otherwise see `T3WorkerUnfenced` |
| `t3vm` is "inactive" | someone powered the VM off from inside, or phase 2 stopped it and did not reboot the node | `sudo systemctl start t3vm` |
| `t3vm` runs, and nothing listens on port 65322 (`ss -ltn`) | the SSH socket or its proxy failed | `sudo systemctl stop t3vm-ssh.socket t3vm-ssh.service && sudo systemctl start t3vm-ssh.socket` |

A failed unit also shows as `NodeSystemdUnitFailed`. `t3vm.service` counts as failed after a forced stop, until its next start. An unfinished removal shows as a failed configuration run on Telegram.

## Saturday

Phase 2 stops the VM before it reboots the node, and waits for that at most 180 seconds. If the stop fails, the reboot goes on. `t3vm-start.timer` starts the VM 5 minutes after boot.

Agents that work at 04:30 UTC stop. T3 Code keeps their threads.

## Memory reserve

`k3s_system_reserved_memory` tells the kubelet on `worker-node` to keep 28 GiB away from pods. The VM's start guard waits until the limit on all pods leaves at least 27 GiB. A new value applies when K3s on the node restarts:

```bash
# on the control plane: restarts K3s on all nodes, one after the other
sudo systemctl start node-maintenance-rolling-restart.service
```

Then check both values that depend on it. The first command runs on any machine with cluster access, the second on the node:

```bash
kubectl get node worker-node -o jsonpath='{.status.allocatable.memory}{"\n"}'
cat /sys/fs/cgroup/kubepods.slice/memory.max
```

| Value | With the reserve | Without it |
|---|---|---|
| allocatable memory | about 35.0 million Ki (33.4 GiB) | about 64.4 million Ki |
| limit on all pods, which the start guard reads | about 35.95 billion bytes (33.5 GiB) | about 66.0 billion bytes |

## Install

The design's "Order of work" and its table "What is still to check on W1" hold the full list. The commands are:

| Step | Command | Result |
|---|---|---|
| 1 | `sudo t3vm-validate run <guest.tar> <pod-ip:port>` | loads the firewall rule for the first time, watches the node's own traffic, and tests the blocks with a small throwaway guest. Any running pod with an open port will do |
| 2 | `sudo t3vm-validate v11 no-run-pending` | prepares the reboot test, with the guest still running. It refuses from Friday 20:00 to Saturday 12:00 UTC. Without the word it says how to check that no reboot run is unfinished |
| 3 | `sudo t3vm-validate remove` | deletes the throwaway guest and the rule |
| 4 | `sudo t3vm-install <T3OS.iso>` | installs T3OS, starts it from its disk and opens the SSH port. It deletes the ISO, which holds the VM's SSH host key |
| 5 | on the control plane: `sudo systemctl start node-maintenance-config.service` | turns on the start after a reboot, and the alerts |

If the disk stops growing in step 4, the installer has probably failed. It then shows the reason on its screen and waits. This takes a picture of the screen:

```bash
sudo /usr/local/lib/t3vm/qmp screendump '{"filename":"/run/t3vm/screen.ppm"}'
sudo mv /run/t3vm/screen.ppm /var/tmp/
```

This presses Ctrl+Alt+Del in the guest. If the disk holds less than 2 GiB, the installer then begins again. One run of `t3vm-install` allows three starts in total. With 2 GiB or more, `t3vm-install` takes the restart for a finished install: stop it with Ctrl+C instead, move `disk.raw` away and begin again.

```bash
sudo /usr/local/lib/t3vm/qmp send-key '{"keys":[{"type":"qcode","data":"ctrl"},{"type":"qcode","data":"alt"},{"type":"qcode","data":"delete"}]}'
```

`sudo t3vm-install --keep-disk` takes an existing disk back into use, for example after a removal. Neither form overwrites a disk.

## Remove

1. In the node's file under `host_vars/`, set `t3_worker_vm_enabled: false` and take the rule for port 65322 out of `ufw_rules_host`. Add that rule to `ufw_rules_absent` in `group_vars/all.yml`, without its comment. Merge. The next configuration run closes the port and stops the VM, as the table below says.
2. If `pgrep -u t3vm` on the node prints nothing, remove `k3s_system_reserved_memory` and merge. The pods get the memory back when K3s on the node restarts.

The stop step in `phase2.yml` can stay: without its script it does nothing. What the configuration run does in step 1:

| What | Result |
|---|---|
| units, firewall rule, scripts, metrics and alerts of the role | removed |
| disk, user `t3vm`, packages | stay. Delete them by hand |
| files that the role did not write, such as your own drop-in for a unit | stay. The run names them if they are in one of the role's own folders |
| something does not stop, or systemd or `nft` does not answer | the run fails, keeps the rule and the alerts, and tries again next time |

## Watch an agent's screen

T3OS gives each agent a small desktop that listens inside the VM only. From the Mac, with `<vm>` as the VM's name in `~/.ssh/config` (not run: no VM exists yet):

```bash
ssh -L 5999:localhost:5999 <vm>
```

Then open `vnc://localhost:5999` and enter the VM's VNC password.

## What does not see the VM

- **Loki** does not collect the journals of the `t3vm` units.
- **The Telegram bot** can read those journals but not `/usr/local/lib/t3vm`.

Both are on purpose. A guest runs code from the internet, and the bot can change the cluster. So no text from the guest may reach a log that the bot reads, and the validation checks that none does.

## Tests

[tests/lab/README.md](../../node-maintenance/ansible/roles/t3_worker_vm/tests/lab/README.md) says how to run the role on a throwaway machine. Do that after a change to the role's units or scripts: CI runs only the offline part.
