# Node Maintenance

This folder keeps the four K3s nodes configured and updated. Ansible does the work. Timers on the
control plane (CP) drive the update, the drift-heal and the sync; each node runs its own security
scan timer:

| Job | When (UTC) | What it does |
|---|---|---|
| Weekly update | Saturday 04:30 (`node-maintenance.timer`) | Phase 1 updates and reboots the CP. On boot, phase 2 updates and reboots the two physical workers one at a time. Then it updates `immich-vm` and cold-cycles it: a graceful poweroff, after which the NAS watchdog starts the VM again. It never reboots `immich-vm` from inside the guest. If `db_switchover_phase2` is on, phase 2 also moves the database primaries off each physical worker before its reboot ([below](#database-steps-in-phase-2-db-switchover-phase2sh)). If a T3 worker VM runs on W1, phase 2 stops it before the last checks. Phase 2 then cleans up and writes one PASS or FAIL line per node to `/var/log/node-maintenance/post-reboot-check.txt` (`log_martians` and the static default route), plus one `FAIL db` line per database worker left unfinished. If phase 2 succeeds, it asks the Telegram bot to read that file first and then review the alerts. |
| Drift-heal | daily 03:00 and 15:00 (`node-maintenance-config.timer`), and after every sync that pulls a new `main` | Puts each node back to the state `ansible/node-config.yml` declares |
| Sync | every 10 minutes (`node-maintenance-sync.timer`) | Pulls `main` onto the CP and installs changed playbooks and units |
| Security scan | the 1st of each month, 04:00 plus up to an hour's random delay | lynis and rkhunter on each node |

### Which timers run where

`install.sh` installs the first row; the playbook's roles install or enable the rest:

| Timer | Runs on |
|---|---|
| `node-maintenance-sync`, `node-maintenance-config`, `node-maintenance`: pull `main` and run the playbook | the CP only |
| `clusterip-heal-cp-watchdog`, `nas-hardening-probe`, `blocky-fallback-probe` | the CP only |
| `node-maintenance-security-scan`, `ufw-heal-watchdog`, `ufw-state-metric`, `k3s-image-gc` | every node |
| OS timers `fstrim`, `logrotate`, `paccache`, `reflector` | every node |
| `clusterip-heal-watchdog` | W1, W2, immich-vm |
| `t3vm-state`, `t3vm-start` | W1, if its worker VM is installed ([runbook](../docs/runbooks/t3-worker-vm.md)) |
| `node-isolation-heal-watchdog` | W1, W2. Not on immich-vm, on purpose: its last step is an in-guest reboot, which crashes the NAS host |
| `immich-gpu-heal-watchdog` | immich-vm only |

Telegram messages reuse the `backup-replication/backup-telegram` bot.

## Drift-heal (Ansible)

`ansible/node-config.yml` declares each node's configuration. It runs from the CP against all four
nodes and applies these roles in order:

| Role | Nodes | What it manages |
|---|---|---|
| `packages` | all | pacman base packages, per-host CPU microcode, per-host GPU stack |
| `base_config` | all | logrotate, journald limits, sudoers, the `node-maintenance` user, fstrim and paccache timers, the reflector mirrorlist config and its weekly timer, and the shared shell library (below) |
| `k3s_config` | all | writes `/etc/rancher/k3s/config.yaml`, templated per group and host, and the K3s drop-in `20-iptables-mode.conf` (`IPTABLES_MODE=nft`). The role runs `systemctl daemon-reload` on every run. At the next K3s start, systemd passes `IPTABLES_MODE=nft` to K3s. K3s reads `config.yaml` when it starts. The role never restarts K3s. |
| `k3s_image_gc` | all | a weekly `crictl rmi --prune` |
| `firewall_preflight` | all | settles the packet filter, turns UFW back on if the config says `ENABLED=yes` but UFW reports inactive, and runs sanity checks before any firewall change; it runs again before the workers-only roles |
| `firewall` | all | UFW policies, base, group and host rules, and route rules. It only adds rules and never resets; see [SECURITY.md](../docs/SECURITY.md#node-firewall) |
| `hardening` | all | the sshd drop-in, sysctls, `kubelet.yaml`, the systemd watchdog and timeouts, K3s service drop-ins, resolved (LLMNR off), NVMe and SATA udev and modprobe rules, CPU and NVMe tmpfiles |
| `nic_tuning` | the three physical nodes (each host's `nic_tuning_iface`; `immich-vm` has none) | turns EEE (Energy-Efficient Ethernet) off through `nic-tune@.service`, and on the CP also forces the Intel I226-V NIC to 1 Gbps; it removes the old `igc-tune@` unit |
| `security_scan` | all | the monthly scan timer and script |
| `ad_hoc` | on demand | tasks run only by tag, such as firmware (see below) |
| `immich_gpu_node` | `immich-vm` | the GPU node's heal script, watchdog units, sysctl and kernel-command-line guards, and the local-path bind mount |
| `clusterip_heal` | workers | a watchdog: if a probe through a ClusterIP fails (a stuck DNAT rule after a reboot), it restarts `k3s-agent`. If the API server does not answer the worker on the CP's own address either, the CP or the network to it is down, so the watchdog logs that and restarts nothing. Journal tag `clusterip-heal`. |
| `node_isolation_heal` | the two physical workers | if a worker loses the CP, it first restarts `k3s-agent`, then reboots itself on a staggered timer. Active since 2026-07-23. |
| `clusterip_heal_cp` | CP | a watchdog that calls the API server's ClusterIP from inside the CoreDNS pod's network namespace and restarts K3s with `timeout 120` if the probe confirms a wedge (rc 1). The conditions before a restart (two route checks, the resync wait, the second probe, the count save and the evidence) are in the [networking condition table](../docs/subsystems/networking.md#ufw-firewall-post-reboot-drift-gotcha). The role writes `LAN_IFACE` to `/etc/default/clusterip-heal-cp`. Journal tag `clusterip-heal-cp`. |
| `nas_watch` | CP | watches the NAS's SSH and firewall hardening |
| `db_switchover` | CP | installs `db-switchover.sh` and the phase 2 driver `db-switchover-phase2.sh` (see [below](#database-switchover-db-switchoversh)) |
| `blocky_fallback` | CP | runs a second Blocky DNS server under systemd on 192.168.1.127:53, outside Kubernetes, for the eero's secondary DNS. Its config comes from `apps/blocky/config.yml`; `blocky validate` gates each change. |
| `t3_worker_vm` | the two physical workers, in the last play | a VM for T3 Code. If `t3_worker_vm_enabled` is true, as for W1, the role installs the units. It starts them only after an operator has installed a VM. If the switch is false, the role only removes what an earlier run installed, and is silent on a clean node. Nothing runs after it, so its failure costs no other role. It does not run if an earlier play loses all its hosts, such as a play of the CP or of `immich-vm`. [Runbook](../docs/runbooks/t3-worker-vm.md) |

| Setting | Value |
|---|---|
| Log | `/var/log/node-maintenance/config-latest.log`. The unit rewrites it each run; its `ExecStopPost` copies each run to `config-archive/` and keeps the 50 newest. |
| Telegram | If the run fails, Telegram sends a failure alert. If the run succeeds with changes, Telegram sends a change report. If the run succeeds with no changes, Telegram sends no message. A rescued download attempt alone does not trigger a failure alert |
| Reading the log | read the `PLAY RECAP` first. If a host shows `failed=0`, `unreachable=0` and at least one rescue, check the task name above each of its `fatal:` lines. For that host, `Download <filename>` identifies an attempt that `tasks/get-url-retry.yml` retries |

Run it by hand:

```bash
sudo systemctl start node-maintenance-config.service
# Check last run
sudo tail -n 80 /var/log/node-maintenance/config-latest.log
# Dry-run (no changes):
sudo /usr/local/sbin/node-maintenance-lock.sh wait -- ansible-playbook --check -D -i /etc/node-maintenance/ansible/inventory.yml \
  /etc/node-maintenance/ansible/node-config.yml
```

Run only some tags, for debugging:

```bash
sudo /usr/local/sbin/node-maintenance-lock.sh wait -- ansible-playbook --tags logrotate -D \
  -i /etc/node-maintenance/ansible/inventory.yml \
  /etc/node-maintenance/ansible/node-config.yml
```

**To change a node:** edit the role's file or template under `ansible/roles/<role>/`, then merge it to `main`
through a PR. The CP's sync timer pulls the change, runs `install.sh --sync-only`, then runs
`node-maintenance-config.service`, which applies it. Telegram reports what changed.

### Shared shell library

`base_config` installs `roles/base_config/files/node-script-lib.sh` as
`/usr/local/lib/node-maintenance/node-script-lib.sh`. It runs before every role that installs a
script that sources it.

| Function | Used by | What it does |
|---|---|---|
| `textfile_write PATH` | the 4 heal watchdogs, `firewall-preflight.sh`, `ufw-state-metric.sh` | writes a node-exporter metric atomically, mode 0644; returns 1 on failure, and the callers ignore that |
| `state_write PATH FIELD...` | the 4 heal watchdogs | writes a one-line state file atomically, mode 0600; returns 1 on failure. If the save before a restart or reboot fails, the watchdog skips that action |
| `ufw_chains_hash` | `firewall-preflight.sh`, `k3s-wait-ready.sh`, `ufw-heal-post-k3s.sh` | hashes the ufw chains only, the settle signal |
| `ufw_repair_lock SECONDS` | `firewall-preflight.sh`, `ufw-preheal.sh`, `ufw-heal-post-k3s.sh` | waits for the lock that lets only one of them change the firewall |
| `ufw_reload`, `ufw_pin_enabled` | `ufw-preheal.sh`, `ufw-heal-post-k3s.sh` | reloads UFW and records a reload that is still due; after a failure it writes `ENABLED=yes` back |
| `ufw_create_missing_chains` | `ufw-preheal.sh`, `ufw-heal-post-k3s.sh` | creates each chain that UFW's rules files declare and the kernel lacks, and prints it. The new chain is empty until a `ufw reload` |
| `ufw_drop_created_chains` | `ufw-preheal.sh`, `ufw-heal-post-k3s.sh` | after a failed reload, deletes those chains if they are still empty: with empty chains, `ufw status` reports active |

If the library is missing or lacks a function a script needs, that script logs `cannot load …`
and exits 1. Where that shows:

| Script | What reports it |
|---|---|
| the 4 heal watchdogs | the failed unit (`NodeSystemdUnitFailed`) and the stale metric file (`NodeHealWatchdogStale`) |
| `k3s-wait-ready.sh` | the failed unit; `ufw-heal-post-k3s.service` then skips at boot, as `/run/k3s-ready` is missing |
| `ufw-heal-post-k3s.sh` | `ufw-heal-watchdog.service`, from its timer. The boot unit is skipped: see the `k3s-wait-ready.sh` row |
| `firewall-preflight.sh`, `ufw-preheal.sh` | the Ansible task fails the host, so the run's failure notice fires and the host skips its later plays |

| Test | Runs where | Command |
|---|---|---|
| library unit tests | CI (`node-script-tests`) and the workstation | `bash node-maintenance/lib/tests/test-node-script-lib.sh` |
| Telegram retry timing, message content and delivery metrics | CI (`node-script-tests`) and the workstation | `bash node-maintenance/lib/tests/test-telegram-notify.sh` |
| whole-script harness: every changed script in stubbed scenarios, compared byte for byte with the last accepted recorded output | the workstation (Docker, privileged) | `node-maintenance/lib/tests/heal-harness/run-all.sh check` |
| worker VM: address lists, refusals, the order of the removal and what the role starts, with stand-ins for systemd and nftables | CI (`node-script-tests`) and the workstation | `bash node-maintenance/ansible/roles/t3_worker_vm/tests/test-offline.sh` |
| worker VM: W1's settings, the memory reserve, the firewall port and the stop step in `phase2.yml` | CI (`node-script-tests`) and the workstation | `bash node-maintenance/ansible/roles/t3_worker_vm/tests/test-wiring.sh` |
| worker VM on a real machine and on a real k3s | the workstation, with a throwaway VM and Docker | [tests/lab/README.md](ansible/roles/t3_worker_vm/tests/lab/README.md) |
| k3s version verdict: which version moves the rolling restart allows | CI (`node-script-tests`) and the workstation | `bash node-maintenance/ansible/tests/test-k3s-version-verdict.sh` |
| GitHub release downloads (`tasks/get-url-retry.yml`): 3 retries 5, 10 and 20 s apart, against a fake server that answers GitHub's `618 jwt:expired` | CI (`node-script-tests`) and the workstation | `bash node-maintenance/ansible/tests/test-get-url-retry.sh` |

### Rolling restart of K3s

Drift-heal does not restart K3s to apply a change to `config.yaml` or `kubelet.yaml`, so such a
change waits until you apply it. This unit restarts K3s on all four nodes, one at a time. It checks that each node is Ready
and reports the two values named below. It does not compare other settings, such as a memory reserve:

```bash
sudo systemctl start node-maintenance-rolling-restart.service
sudo tail -n 80 /var/log/node-maintenance/rolling-restart-latest.log
```

The CP goes first, then each worker. `serial: 1` means at most one node is down at a time. Before it
moves to the next node, the run checks through `configz` that the node reports the expected
`nodeLeaseDurationSeconds` and `nodeStatusReportFrequency`, and stops if it does not; this guards
against K3s bugs that dropped those fields in the past. Telegram reports a failure. It took 2.5
minutes on 2026-10-07, plus up to 15 minutes waiting for the lock.

A dry run restarts nothing and still checks each node's live `configz`. Hold the lock while it runs:

```bash
sudo /usr/local/sbin/node-maintenance-lock.sh wait -- ansible-playbook --check \
  -i /etc/node-maintenance/ansible/inventory.yml /etc/node-maintenance/ansible/rolling-restart-k3s.yml
```

### K3s version

`k3s_version` in `ansible/group_vars/all.yml` names the K3s version every node runs. Renovate opens
a PR when K3s publishes a release (`renovate.json`, dependency `k3s-io/k3s`):

| Update | Renovate | After the merge |
|---|---|---|
| patch, or a `+k3sN` rebuild | a PR 3 days after the release | the upgrade runs with no operator action |
| minor | a PR only after the owner ticks it on the Dependency Dashboard; read the release notes first | the same as a patch |

After the merge, the sync pulls `main` and a later play of the drift-heal compares each node's
`kubeletVersion` with `k3s_version` and applies the same checks as step 1 below. If the result is
an allowed upgrade, it starts the rolling restart and Telegram reports the change. If the checks
reject the move, the drift-heal fails and alerts instead. The rolling restart then:

1. checks the move once on the CP (`tasks/k3s-version-verdict.yml`) and refuses it before touching
   any node if it skips a minor, changes the major, downgrades, or the API's nodes differ from the
   inventory;
2. downloads the binary once to `/var/cache/node-maintenance/k3s/`, checks its sha256 against the
   release's `sha256sum-amd64.txt`, and deletes the cached binaries of other versions;
3. on each node, CP first, swaps the binary in immediately before that node's restart and keeps the
   old one as `/usr/local/bin/k3s.prev`, then waits for the node to report `k3s_version`, Ready, and
   a heartbeat newer than the restart.

The playbook never stages the binary ahead of the restart: the weekly reboot and the heal
watchdogs also restart K3s, and would activate a staged binary on that node alone. If every node
already runs `k3s_version`, as in a config-only restart, the playbook downloads and swaps nothing.

| Case | What to do |
|---|---|
| a refused version | the drift-heal fails and its Telegram alert names the verdict; fix `k3s_version` in git |
| a failed run | the next drift-heal starts it again until every node runs `k3s_version` |
| patch rollback | revert the PR, then, holding the lock, run the playbook with `-e k3s_allow_downgrade=true` (command in the header of `rolling-restart-k3s.yml`) |
| minor rollback | not supported: Kubernetes does not support a control-plane downgrade. Restore from backup (`docs/disaster-recovery/README.md`) |

### On-demand tasks

Every `ad_hoc` task carries the `never` tag, so the scheduled runs skip it. Run one with `-t <tag>`:

```bash
# List pending firmware updates (metadata refresh + get-updates, no apply)
sudo /usr/local/sbin/node-maintenance-lock.sh wait -- ansible-playbook -t firmware -i /etc/node-maintenance/ansible/inventory.yml \
  /etc/node-maintenance/ansible/node-config.yml --limit worker-node

# Apply firmware updates on a specific host (never reboots: an update that needs a restart waits for the next reboot)
sudo /usr/local/sbin/node-maintenance-lock.sh wait -- ansible-playbook -t firmware -e ad_hoc_firmware_apply=true \
  -i /etc/node-maintenance/ansible/inventory.yml \
  /etc/node-maintenance/ansible/node-config.yml --limit worker-node
```

### One-off commands outside Ansible

| Command, on the node | Use |
|---|---|
| `sudo pacman -S --needed fwupd && sudo fwupdmgr refresh --force && sudo fwupdmgr update` | the interactive fallback for the `firmware` tag above, if no Mac is available |

---

## Database switchover (`db-switchover.sh`)

The `db_switchover` role installs `/etc/node-maintenance/bin/db-switchover.sh` on the CP. Before a worker reboot, the script can move the MySQL primary off that worker and check that Postgres is ready. If `db_switchover_phase2` is on, phase 2 calls it for each physical worker through `db-switchover-phase2.sh` ([below](#database-steps-in-phase-2-db-switchover-phase2sh)). If the switch is off, only a person runs `mysql-move` and the checks. The role still runs `publish-metric` on every run, switch on or off. Run every command with `sudo` and its full path, for example `sudo /etc/node-maintenance/bin/db-switchover.sh report`: nothing in this repo puts `/etc/node-maintenance/bin` on a `PATH`.

| Command | What it does |
|---|---|
| `report` | shows the state of both databases and any stop marker |
| `mysql-check <worker>` | exits 0 if its checks pass and the MySQL primary is off `<worker>` |
| `mysql-move <worker>` | if the MySQL primary is on `<worker>` and the safety checks pass, moves it to the other pod. It refuses during a maintenance run, and if orchestrator already has the primary in downtime |
| `pg-ready <worker>` | waits until the Postgres pair is healthy |
| `pg-check <worker>`, `pg-wait <worker>` | check once, or wait, until the Postgres pair is healthy and its primary is off `<worker>` |
| `clear-stop <run-id>` | removes a stop marker |

The script's header lists the exit codes. If a command exits 2, stderr holds the reason.

If a command exits 20 or 21, a person must look. The reason is on stderr, and usually in `/var/log/node-maintenance/db-switchover/runs/<run-id>.log`. Use `report` to list stop markers. Fix the cause, then run `clear-stop <run-id>`. A later `mysql-move` that completes a takeover also removes old markers.

### How a move avoids losing writes

A takeover first makes the old primary read-only. Orchestrator repairs a read-only primary within about 1 s. During a takeover, that repair makes the old primary writable again. A transaction committed there in that moment never reaches the new primary, and the takeover still reports success ([openark/orchestrator#1457](https://github.com/openark/orchestrator/issues/1457)). If the old primary's pod restarts, the operator refuses to let it rejoin: `local data is ahead of the primary`. This happened on 2026-12-24.

| Step | What `mysql-move` does |
|---|---|
| before the takeover | puts the old primary in orchestrator downtime for `DBSW_TAKEOVER_WAIT` plus 180 s, 240 s by default. Orchestrator does not repair a server in downtime. The Percona operator does the same in its own switchovers |
| after the takeover | checks that the new primary has every transaction of the old one (postcondition 7). If it does not, or the check cannot read the answer, the move stops with exit 20 before the worker reboots |

The script lets the downtime expire. If the primary dies during the downtime, orchestrator does not fail over until the downtime ends.

If the stop names postcondition 7, do not restart the old primary's pod or reboot its node yet. Follow `db-operations` skill, `reference-ops.md` § MySQL replica ahead of the primary. It also covers a comparison that could not be read (`postcondition 7 not checked`).

### Planned takeovers in orchestrator's recovery list

Orchestrator has written each of the four `mysql-move` takeovers up to 2026-12-13 into its recovery list as a recovery, `DeadMaster` or `NoWriteableMasterStructureWarning`. Each record has started within 1 s of its takeover's start. Since the downtime step above, a `NoWriteableMasterStructureWarning` record during a move means that the repair ran in spite of the downtime. To read the list, run this from a workstation; the password stays inside the pod:

```bash
kubectl -n databases exec main-mysql-orc-0 -c orchestrator -- bash -c 'p=$(<"/etc/orchestrator/orchestrator-users-secret/orchestrator") || exit 1; exec curl -s --fail -u "orchestrator:$p" "http://127.0.0.1:3000/api/audit-recovery/alias/main-mysql.databases"'
```

A recovery is a planned takeover only if all the lines below exist for it. Otherwise treat it as a real failover.

| File on the CP | Line |
|---|---|
| `/var/log/node-maintenance/db-switchover/runs/<run-id>.log` | two `step=takeover` lines of one move: `note="takeover bound_at=…"` when the takeover starts, and `note="the takeover through <orc pod> exited with status 0 after <N>s"` when it succeeds. The recovery must start no earlier than 1 s before the start line and no later than 1 s after the success line. A start line without the success line proves nothing, and the same step also logs each failure |
| `/var/log/node-maintenance/db-switchover/results/<run-id>.log` | a `result=moved` line with `db=mysql` and the same `run=` and `worker=` |

## Database steps in phase 2 (`db-switchover-phase2.sh`)

| Fact | Detail |
|---|---|
| Switch | `db_switchover_phase2` in `ansible/group_vars/all.yml`. If it is `false`, phase 2 calls no database step. Phase 2 still writes the outcome metric file, with no series, so turning the switch off clears an old alert |
| Installation | the `db_switchover` role installs the driver as `/etc/node-maintenance/bin/db-switchover-phase2.sh` on the CP |
| Execution | Phase 2 runs the driver on the CP three times per physical worker, through `ansible/tasks/db-switchover-phase2.yml`. `immich-vm` runs no database and gets no database step |
| By hand | run `status` and `clear-unfinished` with `sudo` |

The run ID is `nm-<mtime of the phase2-pending flag>`. Every retry of one run keeps the flag, so it keeps the run ID. A run that starts without the flag has no run ID. If the switch is on, the driver then refuses the first step with exit 2. That exit counts as a stop. The metric labels the run `no-run-id`.

### The three steps

| Step | Where in PLAY 1 | What it does |
|---|---|---|
| `pre` | after the SSH check, before the cordon | checks that Postgres is ready (`pg-ready`), then moves the MySQL primary off the worker (`mysql-move`). Starts a 900 s window for `pre` and `post-cordon` |
| `post-cordon` | right after the cordon | CNPG switches the Postgres primary over when its node is cordoned. This step waits for that switchover and a healthy cluster (`pg-wait`) |
| `final` | after the CP `/readyz` guard, before the reboot | checks that neither primary is on the worker (`mysql-check`, `pg-check`). The step retries once only if each check returned success or `primary-on-worker`, at least one returned `primary-on-worker`, and the state file shows that this run cordoned the worker. The retry uncordons the worker. It moves MySQL only if the MySQL check returned `primary-on-worker`. It then cordons the worker again, so that CNPG switches Postgres over. It waits for that switchover only if the Postgres check returned `primary-on-worker`. It then runs the CP `/readyz` guard again; if the guard fails, the step aborts (exit 30). Then it runs both checks again. Uses its own 600 s window |

Each step first reads this run's stop. If this run's `STOP` file or the script's stop marker for this run exists, the step ends `blocked` and calls nothing.

A skip means that phase 2 did not upgrade or reboot the worker on its last attempt. The worker's `FAIL db <worker> skipped` line in the post-reboot report gives the reason, and so does the worker's last verdict other than `blocked` in the driver log. If the report shows `database-outcome-unwritten`, read the driver log. `status <run>` prints the last verdict of any kind, so after a later blocked attempt it shows the blocked reason. A skip can follow a MySQL move: `pre` moves MySQL, then `post-cordon` can skip at its wait for Postgres (`pg-wait`). `report` shows where each primary is.

A reason from the `final` step can start with a label from the driver's `step_final`:

| Label | Names |
|---|---|
| `F2` to `F4` | the decisions after the first pair of checks |
| `R1` to `R6` | the steps of the retry |

A stop means that something failed after a MySQL move may have started.

### Verdicts

The driver appends one verdict line per step to its log: `<time> run=<id> worker=<w> step=<step> verdict=<v> moves="<db>:<from>><to> …" reason="<text>"`.

| Verdict | Exit | phase 2 then |
|---|---|---|
| `proceed` | 0 | goes on with this worker |
| `skip` (`pre`, `post-cordon`) | 10 | does not upgrade or reboot the worker, and goes on with the next one |
| `awaiting-reboot` (`final`) | 10 | phase 2 attempted the upgrade but did not reboot the worker; phase 2 goes on with the next one |
| `stop` | 20 | reboots no further node in this run and sends a CRITICAL Telegram message. The driver writes the run's `STOP` file |
| `blocked` | 22 | the same as `stop`; an earlier stop of this run blocks the step |
| `abort` (`final`) | 30 | fails the play, as the CP `/readyz` guard does: `phase2-pending` stays and systemd retries |
| anything else, or no exit status | — | the same as `stop` |

After a skip, an `awaiting-reboot`, a stop or a blocked step in `post-cordon` or `final`, the driver tries to uncordon the worker if its state file shows that this run cordoned it. If the uncordon fails, the verdict reason ends with "uncordon failed: the worker stays cordoned or cannot be read". `pre` never cordons, so it never uncordons. After an abort the driver leaves the cordon.

A skip or a stop still ends the run as a success if the remaining tasks succeed. The Telegram summary then says INCOMPLETE and lists the database workers left unfinished.

If the driver cannot read its state file, it does not know whether this run cordoned the worker, so it leaves the cordon. The log then shows `state-unreadable` at `post-cordon`, or the note "the cordon counts as not owned" at `final`. Uncordon the worker by hand only after you confirm that this run cordoned it: the phase 2 journal shows the "Cordon node" task for it, and the node was schedulable before the run.

### Outcomes and alerts

After the workers, PLAY 2 gives each database worker one outcome from this run's evidence: done markers, the run's `STOP` file, the stop of the current attempt, and the driver log. The first matching row wins.

| Outcome | Evidence | Alert | What to do |
|---|---|---|---|
| none | a done marker newer than the flag: the worker was rebooted | — | — |
| `stopped` | the run stopped at this worker. If the evidence names no worker, the outcome goes to worker `unknown` | `NodeMaintenanceDBSwitchoverStopped`, critical, after 10 minutes | `status <run>` and `db-switchover.sh report`; the verdict line in `status` says if the driver could not uncordon the worker, and `kubectl get node <worker>` shows whether it is schedulable; repair (`mysql-fix-primary.sh` from the `db-operations` skill if the MySQL primary is read-only; [the steps above](#how-a-move-avoids-losing-writes) if the stop names postcondition 7); `db-switchover.sh clear-stop <run>` if `report` lists a marker for the run; then `clear-unfinished <worker> <run>`. For worker `unknown`, first find the worker with `status <run>` and the phase 2 journal |
| `skipped` | the last verdict other than `blocked` is `skip` | `NodeMaintenanceDBSwitchoverUnfinished`, warning, after 5 minutes | `db-switchover.sh report`; move the primary off the worker (`db-primary-pin` skill); reboot it; then `clear-unfinished <worker> <run>`. Or wait for next Saturday's run, which tries the worker again |
| `awaiting-reboot` | the last verdict other than `blocked` is `awaiting-reboot` | the same warning | as `skipped` |
| `not-processed` | the run stopped, and this worker has no verdict in it other than `blocked`. If the stop's origin is unknown, the stopped worker can be this one | the same warning | repair the stop first, then as `skipped` |
| `no-outcome` | anything else, for example an interrupted attempt | the same warning | read the phase 2 journal and `status <run>`, then as `skipped` |

Each outcome reaches three places:

| Place | Form |
|---|---|
| `/var/log/node-maintenance/post-reboot-check.txt` | `FAIL db <worker> <outcome> step=<step> reason=<reason>`. If phase 2 could not write the lines of this run, the report says `FAIL db - unknown step=- reason=database-outcome-unwritten` |
| the Telegram summary | `DB unfinished: <worker> <outcome> <reason>`, plus `DB moves:` per worker |
| `/var/lib/node_exporter/textfile/node_maintenance_db_switchover_phase2.prom` | `node_maintenance_db_switchover_unfinished{worker,outcome,run} 1`. Each run rewrites the whole file, so the next run clears the old series |

`NodeMaintenanceDBSwitchoverStopped` also fires on `node_maintenance_db_switchover_stop_active` if no stopped phase 2 record exists, for example after a standalone `mysql-move`. That metric is 1 if a stop marker exists or if `db-switchover.sh` cannot list its marker directory; the alert text covers both cases. The alert descriptions hold the full commands. Neither alert is in `silence_alertnames`.

The bot's prompt reads the report first. If the report has a `FAIL db` line, or if it is missing or from another run, the bot changes nothing in the `databases` namespace. It still reviews the other alerts.

### Commands

| Command | What it does |
|---|---|
| `db-switchover-phase2.sh status [<run>]` | prints the run's `STOP` file (or `stop: none`), the last verdict line per worker, and each metric line marked `this run` or `other run`. Without a run ID it reads the newest run |
| `db-switchover-phase2.sh clear-unfinished <worker> <run>` | removes one metric line after the repair. It waits up to 60 s for the maintenance lock. Exit 4: maintenance is running; exit 3: no line matches |
| `db-switchover.sh clear-stop <run>` | removes the script's stop marker for the run ([above](#database-switchover-db-switchoversh)) |

`clear-stop` and `clear-unfinished` leave the run's `STOP` file in place. It stays until `pre` prunes run directories older than 56 days ([Files](#files)). It blocks only the retries of that run; the next run has a new run ID.

### Files

| Path | Holds |
|---|---|
| `/var/log/node-maintenance/db-switchover/phase2/<run id>.log` | the driver's note and verdict lines |
| `/var/log/node-maintenance/db-switchover/runs/<run id>.log` | the step lines of `db-switchover.sh` |
| `/var/log/node-maintenance/db-switchover/results/<run id>.log` | the moves and stops that `db-switchover.sh` recorded |
| `/var/lib/node-maintenance/db-switchover-phase2/<run id>/` | one state file per worker, `STOP`, and `db-lines` (the report's database lines) |
| `/var/lib/node-maintenance/db-switchover-stop/<run id>` | the script's stop marker |
| `/var/lib/node_exporter/textfile/node_maintenance_db_switchover_stop.prom` | `node_maintenance_db_switchover_stop_active` |

`pre` deletes driver logs and run directories older than 56 days.

## Monthly security scan

Each node runs the scan on its own; nothing coordinates them.

| Item | Value |
|---|---|
| Schedule | the 1st of each month, 04:00 UTC, plus up to an hour's random delay (`RandomizedDelaySec=3600`) |
| Units | `node-maintenance-security-scan.timer` starts `node-maintenance-security-scan.service` |
| Script | `/usr/local/sbin/node-maintenance-security-scan.sh`; its source is `ansible/roles/security_scan/files/security-scan.sh` |
| Tools | `lynis audit system --quick`, `rkhunter --check --sk --rwo --nocolors`, `arch-audit --color never --show-cve` (installed packages with known CVEs, from security.archlinux.org) |
| Summary log | `/var/log/node-maintenance/security-scan-YYYY-MM.log`, kept 12 months, `root:adm` 0640 |
| Full logs | `/var/log/lynis.log` and `/var/log/rkhunter.log`, kept 6 months. `/var/log/lynis-report.dat`: only the latest |
| Alerts | Telegram if lynis, rkhunter or arch-audit is missing or does not finish (the unit's `ExecStopPost`). The monthly review reads the findings. |

The timer keeps `Persistent=false`: if a node is down at the scheduled time, it skips that month's
scan. Each node's stamp file still dates from July 2026, so `Persistent=true` would start a
catch-up scan on the next restart of the timer.

Run it by hand:

```bash
sudo systemctl start node-maintenance-security-scan.service
# Watch progress
journalctl -fu node-maintenance-security-scan.service
# Read latest summary
sudo cat /var/log/node-maintenance/security-scan-$(date -u +%Y-%m).log
```

If you change `security-scan.sh`, the CP syncs it, and the `security_scan` role deploys it to all
four nodes on the next drift-heal run.

---

## Install (once)

1. On the CP:
   ```bash
   sudo bash /path/to/repo/node-maintenance/install.sh
   ```
2. `install.sh` writes `/tmp/install-worker-ready.sh` (`install-worker.sh` with the CP's public key
   filled in) and prints the commands that copy and run it on worker-node and worker-node-2. Run
   the same on `immich-vm`, which the printed commands omit: the inventory reaches it as the
   `node-maintenance` user too.
3. Check:
   ```bash
   sudo -u node-maintenance ssh -p 65300 -i /var/lib/node-maintenance/.ssh/id_ed25519 \
     -o UserKnownHostsFile=/etc/node-maintenance/known_hosts \
     node-maintenance@192.168.1.129 true
   ```

## Syncing changes

### Automatic, every 10 minutes

`node-maintenance-sync.timer` on the CP runs every 10 minutes:

| Step | Action |
|---|---|
| 1 | `git fetch` and `reset --hard origin/main` in `/var/lib/node-maintenance/homelab` |
| 2 | If HEAD changed, `install.sh --sync-only` (systemd daemon-reload and file permissions), then drift-heal |
| 3 | Telegram on failure (`ExecStopPost`) |

Check it with `systemctl list-timers node-maintenance-sync.timer` and
`journalctl -u node-maintenance-sync.service`.

### By hand, if it is urgent

```bash
ssh -p 65300 -t akhozya@gmk-k3s-control-plane \
  'sudo systemctl start node-maintenance-sync.service && sudo journalctl -u node-maintenance-sync.service -n 30 --no-pager'
```

### Deploy key (once; enables the automatic sync)

The sync uses its own read-only GitHub deploy key at `/root/.ssh/homelab-deploy`:

```bash
# 1. Generate key on CP
ssh -p 65300 -t akhozya@gmk-k3s-control-plane \
  "sudo ssh-keygen -t ed25519 -f /root/.ssh/homelab-deploy -N '' -C 'homelab-deploy@gmk-k3s-control-plane' \
   && sudo cat /root/.ssh/homelab-deploy.pub"

# 2. GitHub repo Settings → Deploy keys → Add deploy key
#    - Title: "gmk-k3s-control-plane sync"
#    - Paste pubkey
#    - Leave "Allow write access" UNCHECKED (read-only)

# 3. Enable timer
ssh -p 65300 -t akhozya@gmk-k3s-control-plane \
  "sudo systemctl enable --now node-maintenance-sync.timer && sudo systemctl start node-maintenance-sync.service"
```

`docs/SECRETS_ROTATION.md` tracks its rotation as `homelab-deploy`.

## Day to day

```bash
# Next scheduled run
systemctl list-timers node-maintenance.timer

# Last run status
journalctl -u node-maintenance-phase1.service -u node-maintenance-phase2.service -n 200

# Manual full run (off-schedule)
sudo systemctl start node-maintenance-phase1.service

# Skip this week's run
sudo systemctl stop node-maintenance.timer      # re-enable later: start

# Dry run — worker-node, no changes
cd /etc/node-maintenance/ansible
sudo /usr/local/sbin/node-maintenance-lock.sh wait -- ansible-playbook -i inventory.yml phase2.yml --check --diff --limit worker-node

# View log
ls /var/log/node-maintenance/
less /var/log/node-maintenance/phase2-18-04-2026.log
```

## Retries

Tasks that can fail for a moment on an outside service carry `until`, `retries` and `delay`, so a
brief failure does not need a manual re-run. Examples: pacman mirrors, LVFS firmware metadata, or
`ip6tables` races with kube-router or fail2ban, where `ufw status verbose` returns "ERROR: problem
running ip6tables".

| Task | Retries | Delay | Why |
|------------|---------|-------|-----|
| `ansible.builtin.package` (pacman) | 3 | 30s | mirror 5xx or DNS errors, `/var/lib/pacman/db.lck`, GPG timeout |
| `community.general.ufw` | 10 | 20s | brief `ip6tables` races with kube-router and fail2ban |
| `fwupdmgr update` (firmware apply) | 3 | 20s | LVFS server 5xx during fetch or verify |
| `systemd-resolved` restart handler | 2 | 5s | DNS churn during CP reboots |
| `git fetch` in `lib/sync-from-git.sh` (not ansible) | 3 | 5s, 30s, 60s | GitHub briefly refuses the deploy key ("Permission denied (publickey)") |

These are **not** retried, so they fail at once:

| Task | Why |
|---|---|
| `sshd -t` config check | it must catch real config errors |
| Preflight checks (`/readyz`, Flux Kustomization Ready, backup active) | a failure means stop |
| Local `copy`, `file` and `lineinfile` | the writes are atomic, so a failure is a real bug |

### Time limits (systemd `TimeoutStartSec`)

| Unit | Limit | Why |
|------|-------|-----------|
| `node-maintenance-sync.service` | 20min | wraps the config playbook (at most 15 min), the git sync and `install.sh` |
| `node-maintenance-config.service` | 15min | the playbook's time limit, with worst-case retries across all roles |
| `node-maintenance-phase1.service` | 30min | the CP's update and reboot |
| `node-maintenance-phase2.service` | 90min | the two physical workers, one at a time, each updated and rebooted with pauses to settle, then `immich-vm` |
| `node-maintenance-rolling-restart.service` | 40min | up to 15 min waiting for the lock, then each node's Ready wait and pause |

### UFW repair at boot (`ufw-heal-post-k3s.service`)

On every boot, `/usr/local/sbin/ufw-heal-post-k3s.sh` runs once. The table lists its phases in the order they run:

| Phase | Action |
|---|---|
| A | Wait until a hash of the UFW chains stays the same for three 5 s windows. Give up waiting after 90 s and go on. |
| C | Create each chain that the UFW rules files declare and the kernel lacks. The chain is empty until the next reload |
| B | Wait up to 30 s for kube-proxy's IPv4 mangle canary, then `ufw reload`, up to three attempts. If a reload fails or reports that it skipped (`skipping reload`, `not enabled`), write `ENABLED=yes` back to `ufw.conf` and delete phase C's empty chains |
| B, after a failed reload | Only if `ufw status` says `Status: inactive`, recover with `ufw-init flush-all` and `ufw --force enable` |
| E | If phase B reloaded or recovered UFW, skip phase E: a second reload can race K3s's iptables writes at boot, fail, and leave UFW inactive. If every phase B attempt failed, wait up to 30 s for the same canary and reload again |
| D | Check that `ufw-logging-deny`, `ufw6-logging-deny`, `ufw-user-input` and `ufw6-user-input` exist |
| G | If recovery ran `flush-all`, restore the portmap CNI entry rules (hostPort traffic), which only a pod start would re-add |
| H | If recovery ran `flush-all`, poll for up to 75 s every jump a kube-proxy full sync adds from a built-in chain: 14 per family (`filter` `INPUT`, `FORWARD` and `OUTPUT`, `nat` `PREROUTING`, `OUTPUT` and `POSTROUTING`). Phase H checks IPv4 always, and IPv6 only if IPv6's mangle `KUBE-PROXY-CANARY` or `nat` `KUBE-SERVICES` chain exists; if neither does, success covers IPv4 alone, and the journal says `no IPv6 kube-proxy markers observed`. If a read confirms a missing jump and more than 10 s remain both in the 75 s and before the script deadline, phase H can delete that family's mangle canary to request a kube-proxy full sync: at most 3 deletes per family, each at least 15 s after the previous one. At each delete, phase H writes the time to `/run/ufw-heal-kube-proxy-resync` before it waits. The CP's `clusterip_heal_cp` reads that stamp. If work time remains after the 75 s, phase H checks the jumps once more without deleting a canary. If time runs out before phase H reads a family after its last delete, the alert reports that family's recovery as unverified |
| F | Check that `ufw status` says `Status: active`; anything else, `ENABLED=no` included, exits non-zero |

`ufw-heal-watchdog.timer` runs the same script every 5 minutes with `--watchdog`, which skips phase A:

| If the watchdog finds | It |
|---|---|
| UFW active, the four phase D chains present, and no reload due | exits 0 and logs nothing |
| anything else, in two reads 5 s apart | runs the phases from C |
| that UFW does not report inactive, and a reload failed less than 30 min ago | exits 1 without a repair, so a fault that no reload fixes does not cost a series of reloads every 5 min |
| that UFW does not report inactive, no reload is due, and phase C found no missing chain | skips the reload (B and E), because a needless `ufw reload` can cut a node off the network. Phases D and F report the fault |

A reload is due if `/run/ufw-reload-due` exists: from the moment a script creates a chain or starts a reload
until a reload succeeds. The file holds the uptime of the last failed reload, or 0. The healer, `ufw-preheal.sh` and the recovery in
`firewall-preflight.sh` take the lock `/run/ufw-repair.lock`, so only one of them changes the firewall at a time.

The watchdog also turns UFW back on after a manual `ufw disable`. To keep UFW off while you debug, first run
`sudo systemctl stop ufw-heal-watchdog.timer`. The next drift-heal run still turns UFW and the timer on again.

The script limits each wait, `ufw status` read and `iptables` call to a work budget, and sets time aside to report a failure:

| Unit | `TimeoutStartSec` | Script deadline | Time from script deadline to unit timeout |
|---|---|---|---|
| `ufw-heal-post-k3s.service` (boot) | 300 s | 285 s | 15 s |
| `ufw-heal-watchdog.service` | 180 s | 165 s | 15 s |

`ufw reload` and `ufw enable` have no timeout of their own; if one is slow, systemd can stop the unit at its timeout. If phase G or H fails, one Telegram alert names each failed phase and its reason.

Logs: `journalctl -t ufw-heal`, with a marker per phase. It replaced `ufw-reload-after-k3s.service`,
which only slept 15 s and reloaded, and so often ran before kube-router had finished.

### UFW health metrics (`ufw-state-metric.timer`)

Every 60 s it writes three gauges for the node-exporter textfile collector
(`/var/lib/node_exporter/textfile/ufw_state.prom`):

| Gauge | Meaning |
|---|---|
| `ufw_enabled{node}` | the config says `ENABLED=yes` (1) or `no` (0) |
| `ufw_service_active{node}` | `systemctl is-active ufw.service` |
| `ufw_chains_healthy{node}` | the probe chains exist in the kernel |

Alerts, in the `firewall-alerts` group of the `homelab-alerts` VMRule:

| Alert | Fires when |
|---|---|
| `UfwDisabled` (critical, 5m) | the config is switched off |
| `UfwServiceInactive` (critical, 5m) | the systemd unit has stopped |
| `UfwChainsUnhealthy` (critical, 5m) | a probe chain is missing, so UFW's rules loaded only in part. `ufw-heal-watchdog.timer` checks the same chains every 5 minutes and reloads UFW; drift-heal also repairs it before its firewall step. The alert clears once a reload succeeds. If the reload fails, `ufw-heal-watchdog.service` fails: read `journalctl -t ufw-heal`. |

## Recovery

### Phase 2 failed and left its flag

```bash
journalctl -u node-maintenance-phase2.service -n 500
# Fix root cause (cordoned node, failed flux kustomization, etc.)
kubectl uncordon <node>
flux reconcile kustomization <name>
# When cluster healthy:
sudo rm /var/lib/node-maintenance/phase2-pending
```

### A node stuck cordoned and unreachable

```bash
# Physical/IPMI console recovery, then:
kubectl uncordon <node>
sudo rm /var/lib/node-maintenance/phase2-pending
```

### Roll back a package

```bash
ssh -p 65300 <worker> 'sudo pacman -U /var/cache/pacman/pkg/<pkg>-<prev-version>.pkg.tar.zst'
```

## Install and SSH key rotation (from the Mac; the CP has no age key)

SOPS decrypts only on the Mac. The plain key reaches the CP through an SSH pipe and stays in
`/tmp` only until `install.sh` copies and shreds it. `docs/SECRETS_ROTATION.md` tracks it as
`node-maintenance-ssh`.

### First install

```bash
# On Mac: decrypt SSH key → stream to CP
sops --decrypt --extract '["stringData"]["ssh-private-key"]' \
  node-maintenance/secrets/ssh-key.sops.yaml \
  | ssh -p 65300 akhozya@gmk-k3s-control-plane \
      'cat > /tmp/node-maintenance-ssh-key && chmod 600 /tmp/node-maintenance-ssh-key'

# Copy install folder to CP (if not already)
scp -P 65300 -r node-maintenance akhozya@gmk-k3s-control-plane:

# On CP: run install
ssh -p 65300 akhozya@gmk-k3s-control-plane
sudo bash ~/node-maintenance/install.sh
# Follow printed instructions to scp + run install-worker.sh on both workers, then on immich-vm
```

`install.sh` shreds `/tmp/node-maintenance-ssh-key` after it copies it to
`/var/lib/node-maintenance/.ssh/id_ed25519`.

### Rotation (yearly)

```bash
# 1. On Mac: generate fresh keypair
ssh-keygen -t ed25519 -f /tmp/new_key -N "" -C "node-maintenance@gmk-k3s-control-plane"

# 2. Wrap as SOPS Secret YAML:
cat > /tmp/new-secret.yaml <<EOF
apiVersion: v1
kind: Secret
metadata:
    name: node-maintenance-ssh
    namespace: node-maintenance-not-deployed
type: Opaque
stringData:
    ssh-private-key: |
$(sed 's/^/        /' /tmp/new_key)
EOF

# 3. Encrypt + commit new key version
sops --encrypt /tmp/new-secret.yaml > node-maintenance/secrets/ssh-key.sops.yaml
git add node-maintenance/secrets/ssh-key.sops.yaml
git commit -m "Rotate node-maintenance-ssh (YYYY-MM-DD)"
agents/skills/_shared/merge-worktree.sh "$(git branch --show-current)"   # a PR; run in a worktree

# 4. Add the new pub key next to the old one on all three workers
cat /tmp/new_key.pub
ssh -p 65300 akhozya@worker-node "echo '<PASTE_PUB_KEY>' | sudo tee -a /var/lib/node-maintenance/.ssh/authorized_keys"
ssh -p 65300 z3us@worker-node-2 "echo '<PASTE_PUB_KEY>' | sudo tee -a /var/lib/node-maintenance/.ssh/authorized_keys"
ssh -p 65300 akhozya@immich-vm "echo '<PASTE_PUB_KEY>' | sudo tee -a /var/lib/node-maintenance/.ssh/authorized_keys"

# 5. Stream new private to CP + re-run install.sh
# The staged key must replace the installed key before step 6 can test it.
cat /tmp/new_key | ssh -p 65300 akhozya@gmk-k3s-control-plane \
  'cat > /tmp/node-maintenance-ssh-key && chmod 600 /tmp/node-maintenance-ssh-key'
ssh -p 65300 akhozya@gmk-k3s-control-plane "sudo bash ~/node-maintenance/install.sh"

# 6. Verify CP → every worker with the NEW key.
#    If any line fails, stop and leave the old pub key in place. The CP now holds only the
#    new private key, so fix that worker's authorized_keys over your own SSH account
#    (as in step 4), then re-run this step.
for ip in 192.168.1.129 192.168.1.126 192.168.1.231; do
  ssh -p 65300 akhozya@gmk-k3s-control-plane "sudo -u node-maintenance ssh -p 65300 -i /var/lib/node-maintenance/.ssh/id_ed25519 -o IdentitiesOnly=yes -o BatchMode=yes -o UserKnownHostsFile=/etc/node-maintenance/known_hosts node-maintenance@$ip true" && echo "$ip ok"
done

# 7. If all three print ok, remove the OLD pub key from each worker's
#    /var/lib/node-maintenance/.ssh/authorized_keys (manual edit)

# 8. Shred temp files on Mac
gshred -u /tmp/new_key /tmp/new_key.pub /tmp/new-secret.yaml

# 9. Update docs/SECRETS_ROTATION.md with new rotation date
```
