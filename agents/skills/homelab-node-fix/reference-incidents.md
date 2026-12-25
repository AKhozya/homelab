# Homelab Node Fix — incident playbooks

Per-symptom recovery recipes + the why, behind SKILL.md's symptom→section routing table.

## UFW drift heal (worker nodes — incident pattern)

When `UfwDisabled` alert fires (typical on `worker-node` after reboot or ip6tables module drift), the 3-layer recovery sequence is:

**Before reverting anything**: check the cascade. The "alert still firing" after heal is often not UFW — it's VMAgent stuck. See `/monitoring-check` § "VMAgent stuck remoteWrite". Pattern: heal succeeds (`ENABLED=yes`, probe healthy), local metric file = 1, but alert keeps firing because vmagent's Go DNS resolver cached a failed CoreDNS lookup during the UFW chain rebuild window. Fix = `~/.agents/skills/_shared/restart-workload.sh monitoring app.kubernetes.io/name=vmagent`. Cheap, safe.

Also expect a ~3-5 min state-metric staleness window during heal: textfile is rewritten only every 60s, then VMAgent scrape + VMSingle ingest + 5m `for:` window in the rule = up to ~7 min before alert clears even when everything's healthy.

1. **Verify ip6tables module loaded** (UFW depends on it; module drift after kernel update breaks UFW):
   ```bash
   ssh -p 65300 akhozya@worker-node "lsmod | grep -E 'ip6_tables|iptable'"
   ssh -p 65300 -t akhozya@worker-node "sudo modprobe ip6_tables iptable_filter iptable_nat"
   ```
2. **Wait for k3s to be ready before re-enabling UFW** (UFW rule load races k3s iptables setup):
   ```bash
   ssh -p 65300 akhozya@worker-node "systemctl is-active k3s-agent && echo READY"
   ```
3. **Re-enable + verify**:
   ```bash
   ssh -p 65300 -t akhozya@worker-node "sudo ufw --force enable && sudo ufw status verbose"
   ```

**Persistent fix — ALREADY SHIPPED (do not re-build):** the v3 stack covers this class — L1 modules-load.d, L2 k3s-wait-ready, L3 ufw-heal-post-k3s, L4 `firewall_preflight` role (memory `gotchas.md` § UFW). Later hardening: `ufw reload` gated on `repaired>0` (`ff2b486b`, 2026-07-10 — unconditional reload dropped W2's k3s tunnel, memory `gotcha_ufw_reload_node_isolation`) + `node_isolation_heal` watchdog. The manual steps above remain the break-glass when the stack itself is down.

## Pam_faillock recovery (when sudo gets locked out)

Default Arch PAM: `deny=3 unlock_time=600` per user. 3 failed sudo attempts → 10 min lock. Each new attempt during lock RESETS the timer.

Diagnose (no sudo needed):
```bash
ssh -p 65300 <user>@<node> "faillock --user <user>"
```

**Recovery options (fastest first):**

1. **Bypass via CP + ansible** (zero wait — uses node-maintenance NOPASSWD on workers):
```bash
ssh -p 65300 -t akhozya@gmk-k3s-control-plane \
  "sudo ansible <node> -i /etc/node-maintenance/ansible/inventory.yml -m shell -a 'faillock --user <user> --reset' --become"
```
One sudo prompt — on CP (akhozya@CP). CP and worker faillock are independent files (`/run/faillock/<user>`), so CP sudo is unaffected by worker lock.

2. **Wait for auto-unlock** (~10 min from last fail). Don't retry sudo during window — resets timer.

3. **Console reset** (physical or BMC): boot to root, `faillock --user <user> --reset`. Last resort.

**Anti-patterns:**
- ❌ `sudo -k && sudo ...` in script via `!` prefix — no TTY → silent fail → 3 strikes → lockout
- ❌ Pasting wrong sudo password 3x in a row — instant lockout
- ✅ The user, never an agent, sends the correct password from 1Password: `SKILL.md` § Sudo has the command

## Rolling reboot fallout (2026-05-24 incident)

Rebooting nodes too fast (next rebooted before previous fully `Ready`) or in bulk surfaces three traps. All three hit at once on 2026-05-24.

**1. kube-proxy ClusterIP wedge — symptom looks cluster-side, fix is node-side.**
Worker kube-proxy fails to (re)program service iptables after a too-tight rolling reboot. Diagnosis tell: CP `:6443` returns 401 (API healthy) BUT in-cluster `ClusterIP 10.43.0.1:443` times out → pods crashloop on connection refused/timeout. Fix = restart the agent (give user, needs sudo):
```bash
ssh -p 65300 -t akhozya@worker-node "sudo systemctl restart k3s-agent"
```
Prevention: space reboots until each node is fully `Ready`, not just `uptime > 2min`. Full detail: [[gotcha_k3s_reboot_ordering]].

**1b. CNI portmap masquerade wedge — host-netns probes are BLIND to it (2026-05-30).** Distinct from 1: here kube-proxy is fine (`10.43.0.1:443`→401, `:10256`→200, `verify-clusterip.sh` reads GREEN) yet pod→ClusterIP/DNS is dead cluster-wide (CoreDNS `0/1`, mass crashloop on DNS i/o timeout). Cause: UFW boots disabled → `ufw-heal` `flush-all` runs `iptables -t nat -F POSTROUTING`, deleting `-j CNI-HOSTPORT-MASQ`; flannel + kube-proxy re-add their jumps, **portmap does not** (k8s#93091). Diagnosis tell (ROOT, no host-netns probe works): `sudo iptables -t nat -S POSTROUTING | grep CNI-HOSTPORT-MASQ` → missing = wedged. Same fix (`sudo systemctl restart k3s-agent` rebuilds CNI chains). Now AUTO-HEALED: phase2 PLAY 1 nat-jump gate + `ufw-heal` phase-G (worker-only). Full detail: [[gotcha_k3s_reboot_ordering]].

**2. NVMe device names are non-deterministic across reboots.**
`/dev/nvme0n1` ↔ `/dev/nvme1n1` enumeration flips on PCIe probe order. NEVER pin a raw `/dev/nvmeXn1pY` in ansible `host_vars` (swap_path, mounts) — it silently breaks after a reboot and tempts a "fix" that just flips the number back (W1 swap flip-flopped twice before `7709760c` fixed it). Use the stable symlink: `/dev/disk/by-uuid/<uuid>` (the verify task `readlink -f` resolves it to the current device). LVM paths (`/dev/<vg>/<lv>`) and file paths (`/swapfile`) are already stable.

**3. `node-maintenance-sync failed (exit=1)` is usually a CASCADE, not a git problem.**
The sync service runs an initial drift-heal (`node-maintenance-config.service`) after `git pull`. If that drift-heal fails, sync reports `exit=1` even though `git pull` succeeded. So read the config service's log first, not git. The playbook output goes to this file, not to the journal:
```bash
ssh -p 65300 akhozya@gmk-k3s-control-plane "grep -iE 'fatal|failed=|PLAY RECAP|TASK \[' /var/log/node-maintenance/config-latest.log | tail -60"
```
Each run overwrites that file. `config-archive/` beside it keeps the earlier runs. The real failing task name is in there (e.g. `Verify swap active`). The deployed ansible copy lives at `/etc/node-maintenance/ansible/` (rsync'd by install.sh) and can lag the repo if a prior sync aborted — a stale rendered value in an alert (`path=/swapfile`) can come from that lag.

## Staged / single-node node-config changes (DNS, NIC, anything load-bearing)

Proven 2026-06-04.

Both services act on **ALL hosts**:

| Service | What it runs |
|---|---|
| `node-maintenance-config.service` | `node-config.yml` across all hosts (push from the CP via SSH) |
| `node-maintenance-sync.service` | `sync-from-git.sh`: if HEAD differs from the applied SHA, it runs `install.sh --sync-only`, then `systemctl start --wait node-maintenance-config.service` — a full all-host configuration run (~5 min, blocking) |

If `main` differs from the last SHA the sync applied, either the 10-minute timer or a manual sync can apply the change to all 4 nodes at once. To change one node at a time, follow these steps. Steps 2, 4, 5 and 6 need root on the CP, so give the user the commands. Finish before Saturday 04:30 UTC. If the weekly timer misses that time, restoring it in step 6 can start the maintenance and reboot the CP.

1. Commit the change in the worktree. Do not merge it yet. Note the current `main`: `git fetch origin main && git rev-parse origin/main`. Step 3 calls it `<old-main>`.
2. Stop the timers so the auto-heal can't race, then check that nothing is running:
   ```bash
   systemctl stop node-maintenance.timer node-maintenance-sync.timer node-maintenance-config.timer
   systemctl is-active node-maintenance{,-sync,-config}.timer node-maintenance-{sync,config,phase1,phase2,rolling-restart}.service
   ls /var/lib/node-maintenance/phase2-pending
   ```
   | If the output shows | Then |
   |---|---|
   | a timer that is `active` | run the whole block again. A sync that was already running can start `node-maintenance-config.timer` again (`install.sh --sync-only` enables it) |
   | a service that is `active`, `activating` or `deactivating` | wait until it has finished, then run the whole block again |
   | the file `phase2-pending` | a weekly maintenance run has not finished. Do not start. Restore the timers and resolve that run first (`/cluster-reboot`) |
   | 8 lines, each `inactive` or `failed`, and `No such file or directory` for `phase2-pending` | go on with step 3 |

   `systemctl mask` FAILS — the units are real files in `/etc/systemd/system/`: "File already exists". A stopped timer starts again if the CP reboots. If that happens before step 6, run step 2 again, then check which nodes already have the change.
3. Merge the change: `~/.agents/skills/_shared/merge-worktree.sh <branch>`. Do not rely on its exit code alone. In the worktree, look at what reached `main`:
   ```bash
   git fetch origin main &&
     echo "A: your version against main" && git diff --stat <branch> origin/main -- <the files you changed> &&
     echo "B: main now against main in step 1" && git diff --stat <old-main> origin/main -- <the files you changed> &&
     echo COMPARED
   ```
   | If | Then |
   |---|---|
   | the last line is not `COMPARED` | a command failed, so A and B prove nothing. Keep the timers stopped and run the block again |
   | A is empty | `main` holds your version. Go on with step 4 |
   | B is empty | nothing of the change is on `main`. Fix the cause and merge again, or close the PR so that nobody merges it later. After you close it, run the block again. If B is still empty, go to step 6 |
   | both show files | `main` holds an earlier version of your change or someone else's edit. Read both diffs without `--stat`. Keep the timers stopped until you know which. Then merge the rest, or abandon the change (step 6) |

4. Update the CP checkout WITHOUT triggering a heal. Do NOT run `install.sh --sync-only`: it runs `systemctl enable --now node-maintenance-config.timer`, which enables and starts the timer stopped in step 2. If that timer missed a 03:00/15:00 run, `Persistent=true` makes it start the all-host configuration run at once:
   ```bash
   export GIT_SSH_COMMAND="ssh -i /root/.ssh/homelab-deploy -o IdentitiesOnly=yes -o UserKnownHostsFile=/etc/node-maintenance/github_known_hosts -o StrictHostKeyChecking=yes -o BatchMode=yes"
   git -C /var/lib/node-maintenance/homelab fetch --depth=50 origin main &&
     git -C /var/lib/node-maintenance/homelab reset --hard origin/main &&
     rsync -a --delete /var/lib/node-maintenance/homelab/node-maintenance/ansible/ /etc/node-maintenance/ansible/ &&
     git -C /var/lib/node-maintenance/homelab log -1 --oneline && echo INSTALLED
   ```
   GitHub sometimes refuses the deploy key for a short time. If the last line is not `INSTALLED`, run the block again. Compare the printed SHA with `git rev-parse origin/main` on the Mac after a fetch.
   (plain `git fetch` as root fails `Permission denied (publickey)` — needs that deploy-key `GIT_SSH_COMMAND`. Clone lives at `/var/lib/node-maintenance/homelab`; installed copy at `/etc/node-maintenance/ansible`.)
5. Apply per node, verify between each: `cd /etc/node-maintenance/ansible && ansible-playbook -D -i inventory.yml node-config.yml --limit <node> --tags <tag>` (prefix with `--check` for a dry-run first). Tag your new tasks so `--tags` scopes to just your change (skips firewall/etc). Before each check, compare the deployed files' hashes with the tree you intend to test. Memory `project_maintenance_schedules` has the 2026-10-02 case.
6. Restore the timers, but only in one of these states, because an all-host run can start at once:

   | State | Before you restore the timers |
   |---|---|
   | every node has the change and passes your check | nothing more |
   | nothing of the change is on `main`, and its PR is closed | nothing more |
   | you abandon a change that is on `main` | do the list below, in order |

   To abandon a change that is on `main`:
   1. Merge a revert. The timers stay stopped.
   2. Run step 4 again until it prints `INSTALLED` with the SHA of the revert or a later one.
   3. Repair each node that already had the change, and check it.

   Then restore the timers:
   ```bash
   systemctl enable --now node-maintenance.timer node-maintenance-sync.timer node-maintenance-config.timer
   ```

Proven 2026-06-04 (DNS decoupling): `install.sh --sync-only` then started the config run itself, so it ran a full all-host heal that bypassed the intended staged W2→W1→CP rollout. Since `4aa51ae5` (2026-08-07), `install.sh --sync-only` no longer starts the config run. If HEAD differs from the applied SHA, the sync service starts the config run after `install.sh --sync-only`. See `[[gotcha_k3s_reboot_ordering]]`.

## Drift-heal vs pacman race (2026-05-22, commit e4d06fda)

Concurrent `pacman -Syu` (manual OR `yay -Syu` inside same ansible-playbook) that upgrades `ansible-core` mid-flight breaks the playbook: action plugins reload from new core (e.g. `copy.py` passing `templar=` kwarg) while `ConfigManager` singleton stays on old import → `unexpected keyword argument 'templar'` TypeError. Co-symptom: `cannot import name 'VaultDecryptionContext' from 'ansible._internal._yaml._dumper'` kills `ansible.builtin.core` filter set.

Two guards are in place. You do not normally change them:

| Service | Guard | What you see |
|---|---|---|
| drift-heal (`node-maintenance-config.service`) | a second `ExecCondition=/bin/sh -c '[ ! -e /var/lib/pacman/db.lck ]'` skips the run while pacman holds its lock | `systemctl status node-maintenance-config.service` shows the ExecCondition line. The next run is at 03:00 or 15:00 UTC, or after a sync that applies a new SHA |
| phase1 (`node-maintenance-phase1.service`) | it runs the full repo upgrade (`pacman -Syu`) as its own step, outside any ansible process, so python and ansible upgrade together before the playbook starts. The playbook's preflight runs before that step, and again with the whole playbook after it | if the `pacman -Syu` step fails with a lock error, another pacman is running. Let it finish, then start phase1 again |

Do not add `pacman -Sy ansible ansible-core` to phase1. That is a partial upgrade, and the unit file records it as rejected.

Don't pin/downgrade ansible packages — Arch rolling. Race is timing, not version. See [[gotchas]] memory entry "Ansible mid-play runtime upgrade race".

## Monthly security scan — post-pacman noise filter

After pacman upgrade, rkhunter flags property changes as warnings. Expected drift — refresh baseline:

```bash
ssh -p 65300 -t akhozya@gmk-k3s-control-plane "sudo rkhunter --propupd"
```

Filter list (skip in alerts): see `security_scan_gotchas.md` memory. Common false positives after pacman: `/usr/bin/<binary>` property changes, prelinking timestamps, package version bumps.

## Pacman mirror 404 on install

**Force mirror DB refresh** (after 404 on install — see incident 2026-05-14):
```bash
bash ~/.agents/skills/_shared/pacman-cache-refresh.sh gmk-k3s-control-plane
```
Wraps `sudo pacman -Syy` via `ssh -t` — user enters password live.

## Faillock helper

Faillock helper: `~/.agents/skills/_shared/faillock-via-cp.sh <worker-node|worker-node-2|immich-vm> [akhozya|z3us]` — resets pam_faillock for the locked user via CP-hosted ansible (worker NOPASSWD bypass; user enters the CP sudo password once).
