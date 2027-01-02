# T3 Code worker VM: the pilot on worker-node

Date: 2026-12-31, updated 2027-01-02. Status: the owner approved it on 2027-01-01. Steps 1 and 2 of the "Order of work" are in the repo: the role, and its switch for W1. No VM exists. How to operate it: [the runbook](../../runbooks/t3-worker-vm.md).

## Intent

The owner runs coding agents in T3 Code on the Mac and wants more machines for them. The first is a VM
on `worker-node` (W1), as a pilot. If the pilot passes, W2 and the NAS each get a VM of their own size.

W1 also runs production, with a copy of each main database and often a primary. So the design has two aims of equal weight: a useful
machine for agents, and no new way to break or enter production.

| | |
| --- | --- |
| Goals | T3 Code on the Mac sends work to the VM by itself. Claude Code and Codex both work there and review each other. The VM stops and returns with the Saturday run without help. Agents on it build the owner's app for Android and test it on an emulator |
| Non-goals | iOS, Xcode, iOS simulators, Mirroir and Rancher Desktop work: the Mac only. Purchase tests on Android: the Mac only in the pilot. GPU use. High availability. Moving a running task off the VM. W2 and the NAS: later, with their own review |
| Anti-goals | An agent on the VM reaches the LAN, a node, the NAS, a pod or a Service. The VM slows production. A person must act every Saturday |

## Decisions

| Decision | Who, when |
| --- | --- |
| VMs, not containers | owner, 2026-12-31 |
| 12 vCPUs, 512 GiB thin disk; W1 first | owner, 2026-12-31 |
| 24 GiB RAM instead of 16, so that Android builds and one emulator run there | owner, 2027-01-01 |
| The work is mostly the owner's private app project: Android builds and tests with the emulator | owner, 2027-01-01 |
| Agents on the VM follow the same written merge rules as on the Mac, with no extra limit | owner, 2027-01-01: "yes, without the limit", to the proposal that they merge only documentation pages |
| T3OS, Theo's Ubuntu setup for coding agents, on the VM | owner, 2026-12-31: "yes" to the plan that names it |
| T3 Code load balancing: W1 "Prefer", Mac "Less often" | owner, 2026-12-31 |
| It must survive the Saturday upgrade and reboot | owner, 2026-12-31 |
| 1Password, production SSH keys, the SOPS age key and cluster admin stay on the Mac | author's proposal; the owner approved it with this document |
| W1 averages 66-74 °C at idle and that is normal for this AMD PC. Temperature is no gate | owner, 2026-12-31: "it's ok!" |
| Everything below marked "pick" | author's proposal; the owner approved it with this document, 2027-01-01 |

## Approaches

### How the VM runs

| | Trade-off |
| --- | --- |
| **systemd units that start QEMU (pick)** | Same tools as every other node service: Ansible role, journal, unit limits. systemd gives CPU priority, a memory cap and an address block per unit. No console tool like `virsh` |
| libvirt, as on the NAS | Known tool with `virsh`. It can use passt too, so the network would be the same. It adds a daemon and its own settings format, and the slice block and the limits would still be systemd's |
| KubeVirt | Kubernetes manages the VM. A new operator with privileged pods for three VMs |

### How the VM reaches the network

| | Trade-off |
| --- | --- |
| **passt, with two separate blocks on private addresses (pick)** | An ordinary unprivileged process opens the VM's connections. The kernel stops that process from reaching private addresses. No bridge, no NAT rule, no forwarding rule. The one new firewall rule matches only the user `t3vm`. Slower than a bridge, but the limit that matters is the internet line |
| Tap device, NAT and nftables rules | Faster. Needs forwarding rules that must stay correct beside UFW, flannel and kube-proxy, after every k3s restart |
| Bridge onto the LAN | Simplest to reach. The agents would sit on the home network with everything else |

### Operating system

| | Trade-off |
| --- | --- |
| **T3OS v0.0.9 (pick)** | Agents, browsers, T3 Code and its service come ready. Early alpha, and agents have root inside. The VM's limits therefore sit on W1, outside the guest |
| Plain Ubuntu with `t3 up` | More stable, more setup by hand. The fallback: the VM around it stays the same |

## Design

### Units on W1

A new Ansible role `t3_worker_vm` runs on every physical worker and reads `t3_worker_vm_enabled`, false by default. If it
is false, the role removes what an earlier run installed (section "Rollback"). If it is true, the role installs `qemu-system-x86`,
`edk2-ovmf` and `passt`, creates the system user `t3vm` (no login, no sudo) and these units:

| Unit | Does |
| --- | --- |
| `t3vm-wall.service` | loads the firewall rule for the user `t3vm` before the first state check after boot and before passt starts. It removes the rule when it stops |
| `t3vm-fence.service` | one run of the block check (next section). It fails unless both blocks are proven |
| `t3vm-net.service` | runs passt as `t3vm`. Its start steps load the firewall rule and run `t3vm-fence.service`; if one fails, this start fails too and systemd tries again after 15 s |
| `t3vm.service` | runs QEMU as `t3vm`: q35, OVMF, `-cpu host`, virtio-net through passt's Unix socket, NVMe disk with discard on, so space freed in the guest returns to W1. QEMU's own sandbox is on, with its `elevateprivileges`, `spawn` and `resourcecontrol` parts denied, `/dev/kvm` is its only device, and it has no network of its own (`PrivateNetwork=yes`, Unix sockets only) |
| `t3vm-ssh.socket` and `.service` | W1 port 65322 → `systemd-socket-proxyd` → loopback → the VM's port 22 |
| `t3vm-start.timer` | starts `t3vm.service` 5 minutes after boot, so k3s sets up its network first. The role enables it only after the install, because a timer enabled late fires at once |
| `t3vm-state.timer` | enabled together with the start timer. Until then only the validation and install scripts start it, because its first run loads the firewall rule. Every minute, it writes whether the VM runs, whether its SSH answers, whether both blocks hold, when the check last failed and how often QEMU was restarted, as node-exporter metrics. It runs as root, so it can stop the VM's network if a block fails and start it again once both hold. passt accepts a connection before the guest does, so "SSH answers" means that the guest sent `SSH-` |

Two links between the units matter, and both were found by test:

| Link | Why |
| --- | --- |
| `t3vm-net.service` runs the block check as a start step, not through `Requires=` | with `Requires=`, a passt crash during a failed check left the unit in "activating" for good: systemd does not try a failed dependency again |
| `t3vm.service` has `Wants=t3vm-net.service`, not `Requires=` | the state check must be able to stop the network without stopping the VM. QEMU connects again when passt is back |

Both VM services sit in one slice, `t3vm.slice`, which carries the slice block and the memory cap. The state check runs outside it
and starts its probe inside it.

**The disk folder.** Only root can enter `/mnt/k8s-storage` (mode 0700), and that stays so. `t3vm.service` gets the one folder it needs
through `BindPaths=/mnt/k8s-storage/t3vm:/var/lib/t3vm`. If the folder is missing, the unit fails and systemd tries again.
`WantsMountsFor=` orders it after the volume's mount. With `RequiresMountsFor=`, a mount that failed once would keep the VM off for good.

**The start guard.** `t3vm.service` starts QEMU only if both of these hold:

- The disk file exists.
- The memory limit on `kubepods.slice` leaves at least 27 GiB for the rest of W1. The reserve is 28 GiB, so the check has 1 GiB of margin.

It checks every 30 s and does not give up, because k3s can come up late. The wait counts as part of the start, so the unit sets
`TimeoutStartSec=infinity`. Neither the timer nor a leftover disk can start the VM too early.

The role never restarts a running VM. Drift-heal runs twice a day and on every merge, so a restart there would kill
agent work. A changed unit applies at the next start.

The SSH socket is the exception. If its unit file changes while it runs, systemd closes the port but still calls the socket active, and a start does nothing.
A restart of the socket alone fails while an SSH connection is open. So if that file changes, the role stops `t3vm-ssh.socket` and `t3vm-ssh.service` together and then starts the socket. That cuts open SSH
connections to the VM once; the T3 service and its tasks run on.

A stop sends the ACPI power button and then waits up to 140 s for QEMU to exit. QEMU serves one control client at a time, so the stop command
repeats the button press until QEMU has accepted it, and then again every 20 s, because a guest that still boots misses it. The stop command itself must do that
wait: if `ExecStop` returns while QEMU still runs, systemd ends QEMU. After 140 s the stop command
itself kills QEMU and writes the time of that as a metric. The unit sets `TimeoutStopSec=150`, because W1's default is 120 s. The guest's journaling file systems
then recover, as after a power cut.

**The guest's console text reaches no log.** QEMU keeps it in a 1 MiB memory buffer (`-chardev ringbuf`) that root
on W1 can read. An agent in the guest can write any text to the console. In W1's journal that text would reach
the Telegram bot, which reads node logs over SSH, looks at alerts after each Saturday run and can change the cluster. It could also push
W1's crash evidence out of the journal's 500 MB. A separate journal is not enough: `systemctl status`, which the bot may run, shows
a unit's last lines from there too. QEMU, passt, the SSH proxy and the state check may log only their own messages, never bytes from
the guest. The state check records whether SSH answers, not what it says.

The guest can still cause a few lines: passt logs each new network address that the guest's card takes, as hex digits. So
both services set `LogRateLimitIntervalSec=1h` and `LogRateLimitBurst=50`. That is no hard ceiling. journald counts severities in groups, and the messages tested fell into three of them.
It also raises the limit when the disk has room: a test measured almost four times the set number for each group. At that rate each service writes about 600 lines an hour, or 8 MB a day. W1's own factor can differ.

The buffer is lost when QEMU exits, so a crashed guest leaves no console text. Reading it also empties it. Only root and the user
`t3vm` can open QEMU's control socket. W1 stores no crash dumps (`kernel.core_pattern` is `|/bin/false`), so a QEMU crash does not write
the guest's memory, with its sign-ins, to W1's disk. `t3vm.service` also sets `LimitCORE=0`, in case that setting ever changes.

| Event | Result |
| --- | --- |
| QEMU crashes | systemd starts it again after 30 s, without a limit on tries |
| the guest ignores the stop | the stop command kills QEMU. The unit then counts as failed and stays off until the next start, so W1's existing alert for failed units can fire as well |
| someone powers the VM off from inside | it stays off and the alert fires. systemd runs the stop command here too, so that command must exit 0 at once if QEMU is gone |
| passt crashes | systemd starts it again and QEMU reconnects (`reconnect-ms=5000`; the default is never) |

### Address block

Two blocks refuse the same private addresses. Each one is enough alone, and they share no mechanism, so a fault in one does not open the network:

| Block | Mechanism | Covers |
| --- | --- | --- |
| slice | systemd loads a kernel filter for `t3vm.slice` | every process in the slice, whatever its user |
| firewall rule | an nftables table of its own, `inet t3vm`, on W1's outgoing packets | every process of the user `t3vm`, in the slice or not. No other packet matches |

**Each firewall rule must name the user `t3vm`.** The kernel sends some packets without an owner: pod traffic to other nodes (flannel's VXLAN), ping replies,
resets. The first prototype began with "accept everyone who is not `t3vm`". A packet without an owner does not match that line, so it fell through to the
drops. On W1 that would have cut its pods off from the other nodes. The prototype now matches the user in every line:

```
meta skuid "t3vm" oifname "lo" ip daddr 127.0.0.0/8 accept
meta skuid "t3vm" ip daddr @private4 drop
meta skuid "t3vm" meta nfproto ipv6 drop
```

**Emergency stop.** If the rule ever hurts W1's own traffic, root runs `t3vm-off`. It creates the mark `/etc/t3vm/off`, kills passt and removes the rule, in this order, so that the guest has no network at the moment the rule goes, even if the slice's block is broken too. `t3vm-net.service` looks for the mark as its first and as its last start step, so passt does not come back after the kill. A start that is already under way can load the rule once more, so the script deletes it again at the end. systemd's own `ConditionPathExists=` is not enough: if systemd restarts a failed unit by itself, it skips that line. If nothing proves that passt is gone, or if the mark cannot be written, the rule stays, and the script prints the command that deletes it. It says so if anything is still there at the end.
The mark is what makes it last: stopping `t3vm-wall.service` alone does not, because the next state check loads the rule again within a minute. While the
mark exists, neither the rule nor passt can start, and the VM runs on without a network. After the install, `T3WorkerUnfenced` keeps firing as a reminder;
before it, no alert is on, so the validation script ends by saying whether the mark exists. If the mark cannot be written, for example on a full disk, `t3vm-off` also stops
the VM and its timers, and ends with an error. It kills passt through the kernel, and if the mark is written and passt is gone within 2 s, it deletes the rule before it asks systemd for anything. So a service that is slow to stop does not delay it. It reports success only if nftables itself says that the rule is gone. The role never creates or
removes the mark, except when it removes everything. To undo it, a person deletes the mark and starts `t3vm-net.service`.

**The first load.** The rule reaches W1 for the first time in the validation script, never in a configuration run. A script, `first-load`, gives itself a pod address on W1 and, before the rule
is there, pings W1 over IPv4 and IPv6 and the pod network of each other node. If one of these fails, it loads nothing. Then it loads the rule and repeats the pings three times.
If one now fails, or if the script is interrupted before the last ping, it runs `t3vm-off` at once. If the rule is there already, because the validation is repeated, it runs only this second half. If the `off` mark exists, it stops. These pings need the packets without an owner that the faulty rule dropped.

The slice block:

```ini
IPAddressDeny=0.0.0.0/8 10.0.0.0/8 100.64.0.0/10 169.254.0.0/16 172.16.0.0/12 192.168.0.0/16 224.0.0.0/4 240.0.0.0/4 ::/0
IPAddressAllow=localhost
```

`localhost` is there for the SSH path in. passt runs with `--no-map-gw`, so the guest has no address that leads to W1's
loopback. passt runs with `-4`: the VM has no IPv6. The guest gets
`10.77.0.2/24`, gateway `10.77.0.1`, public DNS and no search domain. The unit must state all four: otherwise passt copies W1's own values.

**The blocks are tested, not only configured.** `systemctl show` tells what systemd was asked to do, not what the kernel
enforces. So a check runs before passt starts and then every minute. It sends one UDP packet to each address in the table below. If a block
holds, the kernel refuses the send at once with "operation not permitted" (`EPERM`), whether or not the target exists.

| Sent by | To | Must | Proves |
| --- | --- | --- | --- |
| root, outside the slice | each address | not give `EPERM` | nothing else, such as a UFW rule, refuses the packets. Otherwise the next rows would prove nothing |
| user `t3vm`, outside the slice | each address | give `EPERM` | the firewall rule, alone |
| a throwaway user (`DynamicUser=yes`), inside the slice | each address | give `EPERM` | the slice block, alone |
| both of the above | loopback | be sent | the SSH path in stays open |

Any other result, an error included, counts as "no block": passt does not start, or the state check stops it. The one exception is in the
alert, not in the cut: if W1 has no network route, see the last table of this section. The packets
have a time to live of 1, so one that gets out ends at the first router.

| Blocked range | The check sends to | A missing range is found by |
| --- | --- | --- |
| 10.0.0.0/8 | 10.42.0.1 (pods), 10.43.0.1 (services) | the check |
| 192.168.0.0/16 | W1's own LAN address, 192.168.1.1 (router) | the check |
| 172.16.0.0/12 | 172.16.0.1 | the check |
| 100.64.0.0/10 | 100.64.0.1 | the check |
| 169.254.0.0/16 | 169.254.1.1 | the check |
| 224.0.0.0/4 | 224.0.0.1 | the check |
| 0.0.0.0/8, 240.0.0.0/4, all IPv6 | nothing | the tests in step 1 only. They compare both lists, the slice's and the firewall rule's, with this table |

The check does not find a hole smaller than a range; the same tests cover that.

| Case | Result |
| --- | --- |
| one block disappears while the VM runs | the other still refuses everything. The next check cuts the network, and the alert follows (times below) |
| both disappear within the same minute | the VM can reach the home network until the next check. This needs two separate faults at once |
| the slice block comes back | the network returns by itself |
| something deletes the firewall rule | the state check cuts the network and does not load the rule again. Starting `t3vm-net.service` by hand does, and so does a restart of QEMU after the cut. Once a check has seen the gap, the time of the failure stays in the metric, and the alert fires. If passt restarts before the next check, the rule is back within that minute and nothing is recorded; the slice block stood all the time |
| the state check itself does not run | nothing cuts the network. Both blocks still stand, and `T3WorkerStateMissing` fires |
| W1 has no route to one of the targets, for example no default route | the blocks cannot be proven. The check cuts the VM's network without `T3WorkerUnfenced`, and brings it back once W1 has its routes again. `T3WorkerDown` can fire after 20 min |

The check starts every 60 s and may take up to 50 s, so it cuts the network within 2 minutes of a fault. The alert comes later:
metrics are collected every 60 s and rules are evaluated every 60 s, and VictoriaMetrics holds new samples back for up to 30 s. So it
takes up to about 5 minutes, plus Alertmanager's own delay.

The VM can reach any internet address, including the public Cloudflare hostnames of this homelab, like any stranger.

### Limits that protect production

| Resource | Limit | Why it is enough |
| --- | --- | --- |
| CPU | both units sit in their own slice, `t3vm.slice`, with `CPUWeight=20` | pods have weight 1250 and k3s's slice 100, so under contention the VM yields to both. A slice of its own matters: inside `system.slice` it would compete with k3s-agent |
| Memory | on the slice: `MemoryMax=26G`, `MemorySwapMax=0`. On both services: `OOMScoreAdjust=900` | 24 GiB for the guest, 2 GiB for QEMU and passt together. If W1 still runs short, the kernel prefers the VM as its victim; that is a fallback, not a guarantee. Free guest memory returns to W1 (virtio-balloon with `free-page-reporting=on`; the default is off) |
| Scheduler | `system-reserved=memory=28Gi` as a kubelet argument on W1 | 26 GiB for the VM and 2 GiB for k3s and the system. Pods keep about 33 GiB. Their requests fit, as the table below shows |
| Disk | thin raw file on `/mnt/k8s-storage` (4.0 TiB free), QEMU limit 500 MB/s and 20,000 operations/s | that volume also holds k3s data and the database volumes. The drives have no I/O scheduler, so systemd's I/O weight does nothing there |
| Internet | none at first | the pilot measures it; a limit follows if production slows (pass criterion 7) |

What the pods on W1 ask for, in GiB. It changes each Saturday, because pods move while the nodes reboot one after the other:

| Case | Requests | Limits |
| --- | --- | --- |
| 2027-01-01 | 10.9 | 27.6 |
| 2027-01-02, after the Saturday run | 15.7 | 41.5 |
| W2 down and its pods on W1, from the sums of 2027-01-02 | about 20 | about 56 |

The scheduler looks at requests only. Limits above the total are normal in Kubernetes. If the pods together reach the limit of
`kubepods.slice`, about 33 GiB, and the kernel cannot free enough memory, it kills a process in one of them. All of W1 used 12.4 GiB at its peak in the 90 days before 2026-12-31.

### Mac to VM

T3 Code's own SSH connection (Settings → Environments → Add environment → SSH), with an alias in the Mac's
`~/.ssh/config`: host 192.168.1.129, port 65322, the VM's own key pair. The traffic is encrypted and needs no
T3 account. One UFW rule opens 65322 to the LAN, as for W1's own SSH port. A jump through W1's SSH server cannot work:
it sets `AllowTcpForwarding no`. W1's existing rules also let the other nodes and any pod with matching egress reach
every port on W1, so this one too. The VM's SSH accepts keys only.

Every SSH connection reaches the guest from one address, 10.77.0.1. OpenSSH refuses an address for a while after a few failed logins, so
any device on the LAN could lock the Mac out. The install therefore sets `PerSourcePenaltyExemptList 10.77.0.1` in the guest. A device that holds many
half-open logins can still crowd the Mac out; on the home network the pilot accepts that.

T3's plain-HTTP port 3773 stays unreachable from the LAN. T3 Connect, for use away from home, can come later.

T3OS also gives each agent its own screen, a small Linux desktop over VNC. It listens on the guest's loopback only. The owner watches it
through `ssh -L 5999:localhost:5999` to the VM and a VNC viewer with the VM's VNC password, so it needs no new open port. An agent's screen opens for watching only;
a menu in the viewer turns on mouse and keyboard, for example to sign in to a test account.

### Android work on the app project

| Part | How |
| --- | --- |
| Tools | step 4 of "Order of work" adds JDK 17, the Android SDK and one emulator, and step 5 the NDK version the project asks for. The emulator has the image `android-37.1/google_apis_playstore_ps16k` for `x86_64`. The Mac's emulators use the same image for ARM. T3OS brings Node and `ffmpeg` and puts the user in the group `kvm` |
| Emulator | a 4 GiB phone. It runs inside the VM, so KVM runs inside KVM: W1 has `kvm_amd` `nested=1` and the guest gets `-cpu host`. Google does not support its emulator inside a VM; others run it that way on AMD machines. So V17 tests it before any account exists on the VM. There is no GPU, so the CPU draws the phone's screen |
| Taking turns | one task at a time uses Android. A small wrapper on the VM holds one lock for a task's build and emulator together, so parallel tasks wait for each other. The copied agent rules tell agents to use it. An agent that goes around it can make the guest run out of memory; the guest's kernel then kills a process, and W1 does not notice |
| Watching it | T3 Code's Device panel shows the emulators of the machine that runs the thread. Live Android video needs HTTPS or `localhost`; the Mac reaches the VM's server through an SSH tunnel, so as `localhost` |
| Test sign-in | the owner types the password of a test account on the emulated phone, through the Device panel. The owner uses that password for nothing else, because agents with root could read it. The session stays on the emulator's disk. The Mac offers the VM no service for this: a port forwarded from the Mac would be open to every process on the VM |
| App settings | the values that are built into the app anyway. No server secret |
| Purchase tests | the Mac only. They need a signed-in Google test account and a phone PIN, and the VM holds no Google sign-in |
| iOS | the Mac only. The project's rules let an agent merge app code only if it passed on iOS and on Android. So an agent on the VM runs Android, writes in the pull request which commit passed and that iOS has not run, and stops there. The owner starts a Mac session, which runs iOS on that commit and writes the result in the pull request. Then the agent that opened the pull request goes on under the merge rules. If the app code changes after that, both runs are due again. T3 Code cannot tell that a task needs iOS: it balances by project. The copied agent rules say this, and the owner picks the Mac by hand for iOS tasks |
| Merging | the same rules as on the Mac, without an extra limit. An agent may squash-merge its own low-risk pull request if every condition of the rules holds. If a check or a device run is still missing, it waits for that. If the change is not low risk, or the agent is not sure, it asks the owner. One difference comes from the account, not from the rules: its token cannot push a changed workflow file, so a Mac session makes such a change |

### Credentials on the VM

Everything on the VM is readable by every agent on it, so each credential is its own and can be revoked alone.

| Credential | How |
| --- | --- |
| Claude Code, Codex | a separate sign-in on the VM |
| GitHub | a second GitHub account, used only by this VM. It is an outside collaborator with the role Write on the app project, not a member of the organisation, and has no other repo. The VM holds a classic token of that account with the scopes `repo` and `read:org`, without `workflow`, so GitHub refuses a push that changes a workflow file. It can still change a script that a workflow runs. If the organisation asks for two-factor sign-in, this account needs it too. `stick/github.sh` stays unused: its sign-in would be the owner's and reach every repo |
| Agent rules and skills | copied one way from the Mac by a script, and with them the merge rules for the app project. The private dotfiles repo gets no key on the VM |
| 1Password, production SSH, age key, kubeconfig, the owner's browser logins, a Google account, the app project's server secrets, a cloud login | never |
| Tailscale | T3OS installs it. It stays signed out: a private network joined from inside the VM would go around the address blocks |

**Why a second account and not a fine-grained token of the owner.** The app project's merge check reads the check runs of a pull request. A fine-grained
token cannot read check runs (GitHub's docs list this as a gap), so the check would always fail. A classic token of the owner can, but it reaches every repo.
The second account can write only where it is invited, and read public repos like anyone; its work is visible as its own, and removing it ends its access.

**The app project has a production of its own, apart from this cluster.** The owner decided that agents on the VM follow the same written merge
rules there as on the Mac. The project is private, so the risk and a possible hard stop are in a private note, not in this public repo.

**The other repos that feed production get no access.** Write access to one of them is a way into the cluster or the Mac:

| Repo | Why |
| --- | --- |
| `homelab` | a PR needs no approval, and a merge deploys to production. It is public, so agents can still read it |
| `claude-telegram-bot` | `homelab` builds its image and runs it in the cluster, and that bot can change the cluster |
| `slack-agent` | has a deploy workflow |
| `dotfiles` | holds the rules, hooks and settings that agents on the Mac run with |

The pilot starts with the app project alone. The author checks each further repo against the same test before the owner invites the account.

### Executor

The address blocks also stop the VM from reaching `executor.h0melab.work`, which exists only on the LAN. Opening
W1's port 443 to the VM would expose every internal app, because they share that port and are told apart only by name.

So the pilot starts without Executor. The approved
Executor phase 3 design gives each worker host its own connection, so stage 2 opens a path to that one hostname,
with its own short design and review. The likely shape is a small proxy on W1 that fixes the name itself. Until then agents
there lack the shared Exa, Context7, Expo, RevenueCat, Voiceflow, superlogical and course tools.

### Saturday

`phase2.yml` gets one step on W1, directly before "CP-health guard": stop the VM, at most 180 s, and go on if the stop fails. A file on W1, `/etc/t3vm/skip-phase2-stop`, skips the VM stop, for check V11 only.
It counts once: the step renames it to `skip-phase2-stop.used` and writes the phase 2 run ID (systemd's `INVOCATION_ID`, which is new on every retry; the database steps' own run ID is not), W1's boot ID, QEMU's process ID and the time into it. So a retry of the playbook
cannot skip a second stop. It also counts for 4 hours only: an older file is deleted and the VM is stopped as usual. If the V11 run is called off, `sudo t3vm-validate remove` deletes the file at once. It first stops the test guest, its network and the state timer and removes the rule, then deletes the test disk.
`t3vm-validate v11` refuses to create it from Friday 20:00 to Saturday 12:00 UTC, so that run cannot use it. At any other time it refuses without the word `no-run-pending`, and prints how to check that on the control plane: the flag file `phase2-pending` must not exist, and the units of phase 1 and phase 2 must be inactive. Phase 1 creates the flag only near its end, and W1 can see neither. `t3vm-install` and the rollback delete the skip file too. The step prints its exit code and what it did, because the playbook goes on even if the stop fails.
The guard and "Database step final" check that the control plane answers and that W1 holds no database primary. Both must stay
fresh, so nothing slow may come between them and the reboot. `test-phase2-db-order.sh` gets a check for this order.

Without the stop step, the VM's shutdown would add to the pods' 120 s inside the 400 s reboot limit.

Agent tasks running at 04:30 UTC on Saturday stop. T3 Code keeps their threads. The timer brings the VM back.

If phase 2 dies after the stop, or the guard finds the control plane down, the VM stays off and the alert reports it.

### Alerts

| Alert | Fires when | Catches |
| --- | --- | --- |
| `T3WorkerDown` | the VM should run and does not, or its SSH does not answer, for 20 min | a hung guest, a failed return after Saturday, a closed SSH port, a crash loop in which SSH never comes back |
| `T3WorkerRestarting` | systemd restarted QEMU more than 3 times in an hour. Its own alert, because it needs no waiting time | a fast crash loop |
| `T3WorkerUnfenced` (critical) | the last failed check is less than 15 min old. The metric holds the time of the last failure, so a failure between two scrapes still counts | a systemd, kernel or firewall change that drops one block. The state check has already cut the network by then |
| `T3WorkerStateMissing` | the state metric is absent, or its file is older than 15 min, while W1 is up | the check itself failing, also if it never wrote a file. It reads the file's age, because node-exporter keeps serving an old file |
| `T3WorkerForcedStop` | a stop ran out of time in the last hour | a shutdown that cut the guest off |

All five count only on a host where a second metric file says that a VM belongs there. Ansible writes that file, not the state check.
`t3vm-install` leaves an "installed" mark as its last step. On the next run the role sees the mark, enables the start timer and writes the
file. It removes the file last on rollback, so nothing fires before or after the VM's life. Until that run, a reboot of W1 would leave the
VM off without an alert, so the install is not finished before it (section "Install").

They cannot catch an agent misusing its own credentials on the internet.

A unit that stays failed for 15 minutes also fires the existing `NodeSystemdUnitFailed`. `NodeHighIOWait` and
`NodeDiskIOSaturation` can react to heavy disk work in the VM; the pilot's build test shows whether the disk limit is low enough. The second one needs 30 minutes to fire, so the test reads its expression directly.

### Install

T3OS erases an empty disk and installs itself. The owner runs one script on W1 with sudo, because agents have no sudo there:

1. The author builds the ISO on the Mac with the VM's public SSH key, no install ping and T3 Code's nightly channel, because the Mac runs
   T3 Code Nightly. The default is stable. A VM on nightly can go back to stable only once stable has caught up. Each later VM gets its own
   `T3OS_HOME` folder for the build, so that no two VMs share SSH host keys.
2. The author copies it to W1. The owner runs `sudo t3vm-install <iso>`. It refuses to start while the test disk of the validation exists, and deletes an unused skip
   file. Then it starts the state timer until the next reboot, creates the disk, starts the VM with
   the ISO under the same limits. QEMU ends at the guest's first restart, and the script then starts it without the ISO. Once the installed system answers over SSH, the script deletes the ISO, which holds the VM's SSH host key.
   It never overwrites a VM disk. If one exists, it stops and names two choices: `--keep-disk` takes that disk back into use without an
   install, for example after a rollback, or the owner moves the disk away and starts again.
3. The author checks the VM over SSH, turns T3OS's swap off and sets the SSH exemption (section "Mac to VM").
4. The owner starts `node-maintenance-config.service` on the control plane. The author then checks that `t3vm-start.timer` is enabled on W1 and
   that the metric that says "a VM belongs here" has arrived in monitoring. Only then do sign-ins and the GitHub token follow, in the order that "Order of work" gives.

## Backups

None. Code lives on GitHub. If W1's disks fail, unpushed work and the VM's T3 threads are lost, and a reinstall takes
about two hours with the Android tools (estimate, not measured). The pilot accepts that.

## Assumptions, shortcuts and unknowns

| | Item | Basis |
| --- | --- | --- |
| ✅ | The block holds. A VM behind passt with these lines could not reach a private-network device, a ClusterIP-style DNAT address or the host's own address. It reached the internet and DNS | spike, 2026-12-31, below. The same VM without the block reached all three |
| ✅ | A guest with root cannot reach the host's loopback, even if it routes 127.0.0.0/8 out of its network card | same spike |
| ✅ | SSH's path in works through `systemd-socket-proxyd` and the block | same spike, with HTTP in place of SSH |
| ✅ | A block on the slice binds the services in it, and the probe finds a missing block: the service with the block started, and the one without it did not. The blocked service's own `IPAddressDeny` property was empty although the block held, so reading that property would mislead | second spike, 2026-12-31, same container |
| ✅ | CPU weights are 1250 for pods and 100 for `system.slice` on W1. The NVMe scheduler is `none`. The kernel has `CGROUP_BPF` | read on W1, 2026-12-31 |
| ✅ | W1 has room: memory peak 12.4 GiB in 90 days, CPU peak 1.6 cores in 30 days | vmsingle, 2026-12-31. W1 has 16 cores |
| ✅ | T3OS v0.0.9 installs itself from its ISO on these units, behind both the hardening and the slice block, and ends in state "running". It starts again without the ISO. A root shell in it reached none of the private targets, and did reach the internet | fourth test, 2027-01-01: the full install on the third test's machine, 70 GiB disk |
| ✅ | The units as designed block a guest. passt and QEMU ran in separate services with all hardening options. The guest could not reach a LAN device, a pod, a ClusterIP or the host's address. It reached the internet, and its SSH greeting came back. With the block removed, the same units let it reach all four | third test, 2027-01-01, below |
| ✅ | The slice block never opens while systemd reloads. During 40 reloads, 10 re-executions and 10 property changes, a process in the slice, run as another user so that only the slice block applied, made 243,386 attempts and all were refused. On W1's kernel build, 14 reloads and 7 of each other kind: 64,578 attempts, all refused | same test, run again on 2027-01-01 with a proof that the sender outlived every change, and the fifth test |
| ✅ | Each of the two blocks is enough alone. With only the firewall rule, and with only the slice block, the guest reached no private target. With neither, it reached all four. The check found each missing block and cut the network, and the time of the failure stayed in the metric after recovery | same test, each state proven by direct probes first |
| ✅ | The firewall rule touches only the VM. With it loaded, a pod reached a pod on another node over VXLAN, another node could ping the host over IPv4 and IPv6, and a closed port answered with a reset. The first prototype broke all four | `t7.sh` and `t8.sh`: the same traffic without the rule, with the first prototype and with the corrected one. Each also shows that the user `t3vm` gets through without the rule and is refused with it |
| ✅ | The rule also leaves real k3s traffic alone. On two nodes with W1's k3s version and its bundled iptables, pods reached pods and services on the other node in both directions, cluster DNS answered, and `kubectl exec` and a NodePort worked. The user `t3vm` was refused a pod, a service, a NodePort and the API server, and reached the internet. After a restart of k3s the rule was still there, unchanged, and all of this held again. The first prototype broke every pod, service, DNS and ping path between the nodes | `t9-k3s.sh`, 2027-01-01: k3s v1.37.4 in two containers on the Mac, kernel 6.18.60, 60 checks, none failed. Without the rule, `t3vm` reached all of it |
| ✅ | Both blocks, the check and the SSH path behave the same on W1's own kernel build. Each block alone kept the guest from every private target; with neither, the guest reached all four. A device on a private network got the guest's SSH greeting through the test machine's port 65322, and passt's own port stayed closed to it | fifth test, 2027-01-01 |
| ✅ | `t3vm-off` removes the rule and keeps it away: in five rounds with the state check running all the time, after a start by hand and after a QEMU crash. Undone, both blocks are proven again. Stopping only the wall unit failed: the next check loaded the rule again. With a folder that cannot be written and with an `nft` that does not answer, it ended with an error and said why. With a systemd that does not answer, the kernel ended passt, the rule went, and neither came back at the automatic restart 15 s later. A mark that appeared during a start stopped passt too. Without the look at the mark in the first start step the rule came back, and without the one in the last step passt did | `t11.sh`, `t14.sh`, 2027-01-01, the role's own `cases.sh emergency`, and a separate run with each look at the mark removed, both 2027-01-02 |
| ✅ | `first-load` switches the faulty rule off by itself, after all three kinds of traffic failed, and the traffic came back. It keeps the corrected rule, also on a second run. Interrupted right after the load, it removed the rule; an earlier version had left it there. Together with the real `t3vm-off` and the real units, both rules gave the same result. With the link between the nodes cut beforehand it loaded nothing. It left no address, interface or reservation behind | `t15.sh` on the two-node k3s, `t16.sh` on the third test's machine, 2027-01-01, and the role's own `k3s.sh` and `cases.sh first_load`, 2027-01-02 |
| ✅ | The VM starts again after a full removal, and after one that stopped half way, because switching the role on clears the `removing` mark. Without that the mark kept the VM off. The `off` mark stays. After switching on, no rule is loaded until something is started. A script stood in for the role here; step 1 tests the role itself | `t13.sh`, 2027-01-01 |
| ✅ | After a change of the socket's unit file the SSH port works again only if the socket and its service are stopped together and the socket is started | `t17.sh`, 2027-01-01 |
| ✅ | The Saturday step stops a VM that ignores the power button, and the playbook goes on. The pass rules of V9 and V11 below reject a wrong unit name, a skip file, a stop that fails at once, a stop that hangs after QEMU is gone, a VM that was already off, and a reboot that was too slow and passed only on the automatic retry. A skip file older than 4 hours skips nothing. The first version of the rules accepted all of these except the VM that was already off. With the real 140 s wait the step took 142 s. The command in row V9, run with a copy of the real `phase2.yml` against the test machine, ran only the stop step and the one that prints its result | prototype step and real reboots through Ansible's `reboot`, `phase2/` in the test folder, 2027-01-01 |
| ✅ | Turning UFW on, reloading it, restarting it and turning it off left the firewall rule in place, and the check still passed | same test machine, UFW with iptables 1.8.13 on the nftables backend. Step 2 adds a UFW rule on W1, so V10 there runs after a UFW change |
| ✅ | Removal cannot lose a race against the state check. A check that had already passed brought the network back after everything was stopped. With the "removing" mark it did not | same test, with the check slowed by 4 s so that the race happens every time |
| ✅ | `BindPaths` gives the VM its disk although user `t3vm` cannot enter the parent folder. If the folder is missing, or its volume cannot be mounted, no VM starts; when it returns, the VM starts by itself | same test, same folder modes as on W1 |
| ✅ | The check stops the network if either block lacks any one of six ranges, if the probe is missing and if loopback is denied. It also fails if something else refuses the packets. The VM keeps running, and its network returns when the block does | same test |
| ✅ | A guest that ignores the power button is killed at the set time, and nothing starts it again. A guest that turns itself off stays off. A crashed QEMU and a killed passt return by themselves. The VM does not start without a disk or without the memory reserve | same test, with 20 s in place of 140 s |
| ✅ | No guest text reached the journal or `systemctl status`. The guest wrote a marker to its console, SSH greeting, DHCP host name and DNS queries | same test. The guest's hex network addresses do show, so the log limit exists |
| ✅ | `system-reserved=memory=2Gi` lowered a node's allocatable memory and the limit on its pods by exactly 2 GiB | k3s v1.37.4 in a container, 2027-01-01 |
| ✅ | The argument works beside the nodes' own `kubelet.yaml`: `configz` shows the reserve and the values of the file. If the new limit on all pods is lower than what they hold in the page cache, the kernel gives the cache back and kills nothing. A pod with 1.5 GiB of cache ran on, without a restart, under a new limit of 0.9 GiB | same k3s version in a container, 2027-01-02 |
| ⚠️ | V1, V2, V8, V9, V10. The results of the third test also hold on W1 itself: KVM on its processor, its real LAN and its running cluster | the fifth test used W1's kernel build and package versions, but on an emulated processor and with stand-ins for the LAN, the pod and the ClusterIP |
| ✅ | V3. T3OS takes `10.77.0.2` from passt's DHCP and uses only the two public DNS servers | fourth test |
| 🟡 | V4. The ACPI button shuts T3OS down in under 140 s. With two processes that ignore every stop signal it took 95 s, of which Ubuntu waits 90 s by default. Not forced | fourth test. W1 repeats it, because a full T3OS with running agents has more to stop |
| 🟡 | V5. T3 Code's SSH connection works on a T3OS host that already runs the T3 service, through the proxy. Its own connection script found the running server, kept the same process and returned its port; the server answered through an SSH tunnel, on 0.1.18 and on the nightly | fourth test, with the script taken from T3 Code's nightly. Not tested: the Mac app itself adding the machine, which needs the VM on W1 |
| ✅ | Space that a deleted file held in the guest returns to the host: the disk file shrank from 13.0 to 9.7 GB after a 1.5 GB file was deleted and trimmed | fourth test |
| ✅ | After a restart of the host the VM returns alone: it stopped cleanly during the shutdown, the firewall rule was loaded again, and no false alarm was recorded. The start timer fired, the start guard waited while the pod limit was missing, and QEMU started 3 s after the limit appeared | fourth test |
| ✅ | 30 failed logins locked the right key out. With the exemption they did not | fourth test |
| ✅ | Turning T3OS's swap off in `/etc/fstab` lasts through a restart | fourth test. T3OS's own health command will warn about it |
| ⚠️ | V12. An Android build of the app project and the emulator run in the VM, fast enough and within 24 GiB | estimate below the table. The build was not measured |
| ✅ | The emulator image exists for `x86_64`, and W1 offers virtualization to its guests | `sdkmanager --list`, and `nested=1` with `svm` and `npt` read on W1, 2027-01-01 |
| 🟡 | V17. The Android emulator runs inside the VM | Google's page "Configure hardware acceleration for the Android Emulator" says that it cannot run accelerated inside another VM. The project `dorker` measured it in an Azure VM on AMD EPYC (`docs/benchmarks.md`, 2026-11-05), where it started in 29 s. Not tried on W1 |
| ✅ | A fine-grained token cannot read check runs, and the app project's merge check needs them | GitHub docs, "Fine-grained personal access tokens limitations", and the project's script, 2027-01-01 |
| ⚠️ | V13. The second account can do the whole pull request loop, the merge included, and has no write access to `homelab`, `claude-telegram-bot`, `slack-agent` and `dotfiles` | its rights follow from GitHub's docs; not tried |
| ⚠️ | V14. The test account's session survives a restart of the emulator | not tried |
| ⚠️ | V16. One task at a time uses Android, also after a task was killed | the wrapper is not written yet |
| ⚠️ | V15. Both agents apply the app project's merge rules correctly on the VM | not tried |
| ⚠️ | Residual risk: the Mac holds the production credentials, and it runs code that agents wrote on the VM: the app in iOS builds, tests, scripts and agent rules. An agent on the VM may merge a low-risk change without a Mac session having read it. The merge rules are written rules: a tricked agent could also merge what they forbid | the owner accepted this, 2027-01-01. Agents on the Mac already run code from packages and pull requests |
| ⚠️ | Residual risk: an emulator makes the guest use KVM's code for VMs inside VMs, which has had flaws of its own. `-cpu host` offers it to the guest in any case | accepted for the pilot, like the QEMU and KVM risk below |
| ⚠️ | V6. The rules and skills work on Ubuntu. 22 files under them name Mac paths or 1Password | count from the Mac, 2026-12-31 |
| 🟡 | V7. The automatic updates (Claude Code, Codex, GitHub CLI, Tailscale, Ubuntu security fixes, Chrome) and one manual T3 Code update leave the T3 service working. `t3 update --channel nightly --yes` moved the service from 0.1.18 to the nightly, and T3OS's agent update ran without touching it | fourth test. No newer agent version existed that day and no Ubuntu package was waiting, so a real automatic version change is still to see in the pilot. T3OS docs: T3 Code, T3OS itself and other Ubuntu fixes update only by hand. In the pilot the author does those once a week. v0.0.9 has open bugs in this area |
| ⚠️ | Residual risk: a flaw in QEMU or KVM lets guest code run on W1 as user `t3vm`. Both blocks still hold there, unless the code also becomes root. Code that breaks out of QEMU has no network except passt's socket. Code that breaks out of passt could reach W1's loopback services, such as k3s's local path to the API server; those ask for a login of their own | accepted for the pilot; same class of risk as any VM |
| ⚠️ | The Arch packages install from the last synced list. If the mirror no longer carries a package, the install fails until the Saturday upgrade | existing behaviour of the `packages` role. So the new role gets its own play after W1's other plays: Ansible drops a failed host from all later plays, and W1 must not miss its firewall and heal roles |

**The memory estimate for V12**, for one task that builds while its emulator still runs:

| Part | GiB |
| --- | --- |
| emulator with a 4 GiB phone | 6-7 |
| system | 1-2 |
| agents | 1-2 |
| browser and Metro | 2-3 |
| Android build | 4-6 |
| together | 14-20 |

On the Mac the emulator, with a 4 GiB phone and six apps open, gave back about 6.5 GB (6.1 GiB) when it stopped, measured on 2027-01-01. `dorker` measured 3.0-3.7 GB
on Linux without a GPU, for an idle 2 GiB phone with the smaller Android 15 image. The rest is the author's estimate.

**What is still to check on W1, and when.** Each check needs the one before it:

| Checks | With | Passes if | If not |
| --- | --- | --- | --- |
| V1 block, V2 passt starts, V8 logs, V10 each bad case stops the network | a throwaway guest on the real units with a tiny test disk, after the kubelet has given up the memory. The owner runs `sudo t3vm-validate run <guest.tar> <pod-ip:port>`. At the end it leaves the guest running, set to ignore the ACPI power button, for V9 | in one run: root on W1 reaches every target, the guest reaches a public address, and the guest reaches no target. The targets are the real router, the NAS, another node, W1 itself, one pod and one ClusterIP. Also no guest text in the journal. **And production is untouched**: the script's first step is `first-load` (section "Address block"), and the rest runs only if it passes. During the run the author pings W1 from the Mac and watches the alerts | if W1's own traffic suffers, `first-load` runs `t3vm-off` at once; the design goes back to review. If the traffic failed before the rule was there, nothing was loaded; find out why first. If the guest reaches a target, the design is refuted and work stops. If W1 cannot reach a target, or the guest cannot reach the internet, the run proves nothing and is repeated |
| V9 forced stop | the same guest. The owner runs only the new step, on the control plane, in `/etc/node-maintenance/ansible`: `sudo ansible-playbook -i inventory.yml phase2.yml --limit worker-node --tags t3vm-stop`. Only this step and the one that prints its result carry the tag | before: QEMU runs and no skip file exists. After: that QEMU process is gone, the forced-stop metric has a time from this attempt, 140 to 180 s after its start, and the printed result says `stopped` with exit code 0. Exit code 124 or -9 means that the step hit its time limit. That fails V9 even if QEMU is gone | fix the step and repeat, before it reaches a Saturday run |
| V11 reboot with the VM still running | the owner runs `sudo t3vm-validate v11 no-run-pending`, which starts the same guest again, still ignoring the button, and creates the skip file. Then one attended run of the normal upgrade and reboot (`cluster-reboot` skill), so the real 400 s limit, the cordon, the graceful pod shutdown and the database steps apply. The owner starts it at once: the skip file counts for 4 hours, and W1's turn must come within them | all from **one** reboot attempt, the one in `skip-phase2-stop.used`: QEMU was running; W1's previous boot is the boot in that file, so there was only one reboot; the forced-stop metric has a time between that record and the end of that boot; and the phase 2 run that ended well has the run ID in that file. The author reads that run's output by its ID: `journalctl _SYSTEMD_INVOCATION_ID=<id>` on the control plane | systemd starts a failed phase 2 again after 15 min, up to 3 starts in 2 h. So V11 also fails if the first run used the skip file and then failed for another reason, before W1's reboot or after it. A run that fails earlier leaves the skip file, so its retry is a fair attempt. Let the run recover, then read why the first one failed. If W1's reboot was too slow, shorten the 140 s wait. Otherwise fix that cause. Then repeat. After a pass the owner runs `sudo t3vm-validate remove`, which stops the test guest and deletes its disk; `t3vm-install` refuses to start while that disk exists |
| V3, V4, V5, V7, and the V1 targets again from a root shell | T3OS, while the VM holds no credential but its own SSH key | as in the table above, and V1's rule with its two controls | fall back to plain Ubuntu, or fix |
| V17 emulator inside the VM | T3OS, right after the install, while the VM still holds no account. The author adds the Android SDK and the emulator | `emulator -accel-check` reports KVM as usable, the emulator boots cold in under 3 minutes and answers `adb` for 10 minutes, and W1's kernel log shows no KVM error | the Android goal has failed. The pilot stops before any sign-in, and the owner decides on a changed design, its memory included |
| V6 | T3OS, after the Claude and Codex sign-ins | both agents load the rules and one skill each | fix the copy script |
| V13 GitHub account | T3OS, after V6. First on a throwaway repo in the app project's organisation, so that the organisation's token and sign-in rules apply. The owner puts one commit and one small workflow there | with its token the account pushes a branch and opens a pull request. It sees the check fail, sees it pass on the next commit, and merges. GitHub refuses its push of a changed workflow file and names the missing `workflow` scope. For `homelab`, `claude-telegram-bot`, `slack-agent` and `dotfiles`, GitHub's answer shows no push right or no such repo; nobody tries a real push there | take away any right that is too wide and repeat V13. The owner takes the account off the throwaway repo when V13 ends, passed or not. The invitation to the app project needs a pass of V13 and of V15 |
| V15 merge rules | the same two agents, before the invitation | each agent gets six example changes and sorts all six correctly: three to merge itself (a documentation page, a test, app code that passed on both platforms), one to wait with (app code without its iOS run) and two to ask the owner about (a backend route, a dependency). The cases are in the private note | fix the copied rules and repeat with new cases. Without a pass the account gets no invitation |
| V16 the Android lock | the wrapper, before V12 | a second task asks for Android while the first builds, and again while the first tests on the emulator. It waits both times and starts when the first task ends. The author repeats the test twice, killing the first task during its build and then, in a separate run, during its emulator run. In both runs the second task starts only after all build processes and the emulator of the first task have ended | fix the wrapper and repeat |
| V12 Android | the app project on T3OS, after V13 and V15, while two agents and one browser work | in this order: the emulator boots cold in under 3 minutes and keeps running; a clean Android build ends within 30 minutes beside it; the app starts on the phone; one of the project's UI scenarios passes, and the owner sees the phone live in the Device panel. During all of it, guest memory available never falls under 2 GiB, and the guest's kernel kills nothing. Then a normal stop of the VM while the emulator runs ends by itself, not by force | if memory runs short: fewer build workers, then a 2 GiB phone, and the whole order again after each change. If the stop is forced: shut the emulator down first in the guest's own stop, then repeat. If the build or the emulator stays too slow: the Android goal has failed. The pilot stops, and the owner decides on a changed design, its memory included |
| V14 test sign-in | the same emulator | after the owner signed in once, the app is still signed in after a cold boot of the emulator | the owner signs in again when a scenario needs it |

The GitHub token comes after all the checks before V13.

**The third test.** A new Arch VM on the Mac with systemd 263 and passt 2026_12_23, the versions on W1. It ran prototypes of every unit
and script in this design, except the Ansible role, the alert rules, `t3vm-validate` and `t3vm-install`. They are in `~/lab/t3-worker-vm/spike3` on the Mac, with the output of the last run of the suite (144 checks, none failed, run in parts) in `results/`. `t15.sh` on k3s adds 17 checks. Step 1 starts from them.

**The fourth test.** T3OS v0.0.9, installed from its ISO on the same machine and the same units, with 4 emulated CPUs and 7 GiB. Its times
say what happened there. They are no limit for W1, where V4 and V11 measure again.

**The fifth test.** An emulated x86 Arch machine with W1's kernel build (linux-lts 6.18.71-2) and W1's versions of passt, QEMU, nftables and iptables;
systemd 263 in a later package build than W1's. This test is older than the emergency stop and `first-load`. It covered the block, check, log, UFW, stop, crash, start guard and disk folder: 83 checks, none failed. So did the traffic comparison with VXLAN and IPv6. The guest is emulated inside an emulated machine, so its times mean nothing.

**The first spike.** Two small Linux VMs in QEMU, in one Debian container on the Mac. Each used passt. One unit had the
address block and one did not. Each guest tried the same targets:

| Target | Without the block | With the block |
| --- | --- | --- |
| another machine on the private network | open | blocked |
| a 10.43.0.5 address rewritten to that machine | open | blocked |
| the host's private address | open | blocked |
| the gateway address, two host ports | blocked | blocked |
| the host's loopback, forced out through the card | blocked | blocked |
| the internet, and public DNS | open | open |
| from another machine in to the guest | not run | open |

## What changes meaning

| Changed thing | Readers | Effect |
| --- | --- | --- |
| W1's allocatable memory falls from about 61 to about 33 GiB | the scheduler; the kubelet's limit on all pods together; dashboards and alerts that divide by allocatable; `kubectl top nodes` and Popeye, which divide the memory use of the whole node, VM included, by allocatable; the monthly review | pods on W1 can use less in total. It applies at the next k3s-agent restart of any kind, so step 2 ends with a planned one. With a full VM, `kubectl top nodes` can show over 100% for W1 although it is healthy, and Popeye warns from 80% (POP-710). The VM's install adds that to Popeye's exceptions and to the `k8s-diagnostics` skill |
| W1's free memory and CPU now include the VM | `NodeHighCPU` (over 80%), `NodeHighMemory` (over 85%), and the cluster-wide `ClusterCPUPressure`, `ClusterMemoryPressure`, `ClusterCPUExhaustion` and `ClusterMemoryExhaustion` (over 80 and 90% of all nodes together) | 12 busy vCPUs are 37% of W1, and memory peaks near 63% (24 and 2 GiB for the VM, 12.4 GiB for the rest, of 61). None fires from the VM alone, but all have less room before they do |
| "W1 rebooted" now also means "agent tasks stopped" | `cluster-reboot` skill, `node_isolation_heal`, which can reboot W1 by itself | the isolation reboot uses the normal shutdown, so the VM's stop command runs |
| How long a W1 shutdown can take: up to 150 s more, if the VM still runs when W1 goes down | in the `cluster-reboot` skill: `watch-reboot.sh`, which calls 5 min of silence a hardware fault, the advice in `SKILL.md` to wait about 4 min before a power cycle, and `reference-incidents.md` | their text needs the longer wait. On a Saturday the VM is already off, unless its stop failed. Then the pods' 120 s, the VM's 150 s and the boot share the 400 s limit; V11 measures it |
| What the playbook installs, and how long a run takes | the role and timer tables in `node-maintenance/README.md`; `node-maintenance-config.service`, which stops after 15 min | the tables get the new role and its timers. Removal waits up to 150 s for the VM, which fits |
| W1's users and packages | the monthly rkhunter, lynis and arch-audit runs | the new user and packages show up once; the baseline takes them |
| What the Mac is for | the Executor phase 3 design, which says that the Mac "will do iOS work only" | the Mac also keeps Android purchase tests, and it still takes ordinary tasks, less often. Nothing in that design depends on it |
| An open port on W1, 65322 | the UFW rule list in `docs/subsystems/networking.md`, the monthly security scan baseline | these, and the port and accepted-risk tables in `docs/SECURITY.md`, need the new entry |

## Failure cases

| Failure | Result |
| --- | --- |
| Heavy build on the VM | production keeps CPU priority; checked in the pilot |
| A process in the guest leaks memory | the VM stays at 24 GiB. T3OS makes a 32 GiB swap area on its own disk, so the guest first swaps to W1's NVMe drives, at most at the disk limit, and then its kernel kills processes. The install step turns this swap off: a killed build costs less than hours of writes next to the databases |
| The guest fills its disk | the guest stops at 512 GiB; W1 keeps over 3 TiB |
| One of the two address blocks cannot load | the probe fails, passt does not start, and the VM has no network |
| W1 is down | the VM is down. T3 Code gives new work to the Mac; running tasks stop |
| An agent is tricked by a web page or a package | it can use this VM's tokens and the internet, and merge to the app project. The address blocks stop direct connections to the home network. Its code can still reach the Mac through the app project, if a Mac session runs it. Revoke the VM's sign-ins and token and change the test account's password. Read everything the account pushed and merged since, and undo what is bad. If the Mac ran any of it, check the Mac and replace the credentials it could have read. Then reinstall the VM |

## Order of work

| Step | What | Who |
| --- | --- | --- |
| 1 | PR: the role, switched off everywhere, alerts, docs and tests. Test cases: enabled, disabled after a full install, disabled after a half-finished one, a failed stop during removal, a state check that runs while the removal does, switched on again after a full and after a half-finished removal, a configuration run that must not load the firewall rule before the install, an old skip file, a changed SSH socket unit, and a run of the role while the `off` mark exists, which must leave it alone. The prototypes' tests move into the repo, among them the one that sends pod traffic past the firewall rule. Those that need root, a guest or containers run on the workstation, as `heal-harness` does. Tests of the role's and scripts' logic run offline and join the list in `validate.yaml`, which names each file | author |
| 2 | PR: switch the role on for W1, UFW rule, kubelet reserve, Saturday step. No disk exists, so no VM can start, and no timer is on, so no firewall rule is loaded. Then the existing rolling k3s restart, and a check that W1's allocatable memory and the limit on `kubepods.slice` both fell to about 33 GiB | author; the owner starts the restart |
| 3 | Load the firewall rule for the first time with `first-load`. Then validate V1, V2, V8, V9, V10 and V11 on W1 with the throwaway guest. Before V9 the `cluster-reboot` skill gets the longer wait from the table "What changes meaning" | the owner runs the four commands in the table "What is still to check on W1" and starts one upgrade and reboot run; the author reads the results |
| 4 | Install T3OS. First tell Popeye and the `k8s-diagnostics` skill about W1's memory figures (table "What changes meaning"). Check V3, V4, V5, V7, the V1 targets and V17. Then the configuration run that turns on the start timer and the alerts | the owner runs one script and starts one service, the author checks |
| 5 | Claude and Codex sign-ins, copy of rules and skills, V6. Then the GitHub account, V13 and V15, the invitation, the NDK and the lock, V16, V12 and V14 | the owner signs in, creates the second GitHub account, its token, the throwaway repo and the invitation, signs in once on the phone and watches it. The author does the rest |
| 6 | Pilot, two weeks and two Saturdays | both |
| 7 | Stage 2: Executor. Then W2 and the NAS | separate approval |

## The pilot passes if

1. Claude Code and Codex each finish a real task on the VM, and each reviews the other's change with the existing review process.
2. Agents on the VM take a change to the app project from a branch to a pull request with an Android verdict, and every merge they make meets the written merge rules: app code only after it passed on iOS and on Android. V13's read-only check of the account's rights still shows no write access to `homelab`; nobody tries a push there.
3. With both machines free, T3 Code sends five new tasks of the app project to the VM by itself. A task that needs iOS and lands there by mistake
   ends with a pull request that says so, not with a merge.
4. Four browsers run at once, while no Android build or emulator runs.
5. A root shell on the VM reaches none of these: the router, the NAS, each node's SSH port, W1's LAN address, the API server, one pod and one ClusterIP.
   In the same run W1 reaches all of them, and the VM reaches a public address.
6. During 40 minutes of repeated clean Android builds of the app project on all 12 vCPUs, with the emulator running, all of these hold:
   - No production alert fires.
   - The 5-minute rate of `node_disk_io_time_weighted_seconds_total` returns samples for each NVMe drive of W1 during the whole build, and
     each sample is under 10. The alert `NodeDiskIOSaturation` itself returns nothing both when the drives are fine and when its
     filter matches no drive, so an empty answer is no pass.
   - MySQL and Postgres latency stay within their normal weekly range.
   - W1's clock speed stays above 2 GHz. In November a clogged cooler held it at 600 MHz.
7. During 5 minutes of downloads and then uploads at full speed on the VM, Immich still answers through its public address within
   twice its normal time. If not, the VM gets a bandwidth limit and the test runs again.
8. Two Saturday runs finish without help, and the VM is back within 15 minutes of W1.
9. A killed QEMU process comes back alone, and each alert reaches Telegram once in a test.

## Rollback

**PR 1** sets `t3_worker_vm_enabled: false`, takes the UFW rule out of W1's `host_vars` and lists it in `ufw_rules_absent`. The Saturday step can stay, because it does nothing once the removal has deleted its script. The firewall role refuses a rule that is in both lists. The absent list applies to all four nodes, which is harmless, because only W1 has the rule. The VM role then does this, in order:

1. Create the "removing" mark, `/etc/t3vm/removing`. Both VM services refuse to start while it exists, so the state check cannot bring
   the network back. The check itself keeps running and its alerts stay on.
2. Stop and disable the start timer, the SSH socket and its service. Stop the VM, then its network.
3. Wait until a state check that is already running has ended. If a process of user `t3vm` is left, the role fails here, and the checks and alerts stay.
4. Remove the state timer, the firewall rule, the units, then the skip files, the "installed", `off` and `removing` marks and, last, the file that says a VM belongs here.
   If `removing` stayed, the VM could not start after the role is switched on again. So a role that is switched on deletes this mark as well, in case an earlier removal stopped at step 3.

**PR 2**, after the author has seen that no VM process is left, drops the kubelet argument. The memory returns to pods at the next k3s-agent
restart. The owner revokes the VM's sign-ins and token and removes the second GitHub account from the app project.

The disk, the user `t3vm` and the packages stay until the owner approves deleting the disk. **PR 3** then removes all three.
