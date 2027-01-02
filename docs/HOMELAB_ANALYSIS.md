# System Overview

A snapshot of what runs in the cluster and how it's postured. For *why* it's built this way see [ARCHITECTURE.md](ARCHITECTURE.md); for the change log see [HOMELAB_HISTORY.md](HOMELAB_HISTORY.md); for per-subsystem structure see [subsystems/](subsystems/).

**Cluster:** K3s `v1.37.4+k3s1` (pinned as `k3s_version` in `node-maintenance/ansible/group_vars/all.yml`; Renovate bumps it and the rolling restart installs it), single-environment **production** (no staging — a merge to `main` deploys straight to prod), 4 Arch Linux nodes (1 control-plane + 2 workers + 1 GPU-worker VM `immich-vm` on the NAS, joined 2026-07-10, dedicated to Immich via a NoSchedule taint since 2026-09-06), static IPv4 (see [networking § LAN](subsystems/networking.md#lan)).

## Platform facts

- **17** applications across **29** namespaces in git
- NetworkPolicy: 52 raw manifests in git; the cluster has more, because charts and the shared DNS component add some — default-deny posture; presence enforced by Kyverno
- **13** Kyverno CEL `ValidatingPolicy` resources (policies.kyverno.io/v1) — **all Deny-enforcing**, sole policy engine since 2026-07-12 (kyverno.io/v1 ClusterPolicies deleted after 8-day parity soak; live admission attribution proven per-policy for the 12 cluster-wide ones; `blocky-restricted`'s evidence is the lab and an offline Kyverno CLI run). `require-networkpolicy` matches controllers directly with autogen off (autogen rewrites void top-level-metadata checks)
- **55** SOPS-encrypted Secrets in git — no plaintext secret in Git
- **12** HelmReleases (live = git) — drift detection enabled, with targeted timeouts; rollback on all but immich, which retries a failed upgrade (RetryOnFailure) because rollback cannot reverse its DB migrations
- **3** PriorityClasses (critical / standard / batch) — every workload sets one except `rustdesk`, `warp-beacon` and the `intel-gpu-plugin` DaemonSet (live, 2026-09-28)
- Monthly image-CVE scan: the `trivy-scan` CronJob, on the 1st at 08:00 UTC (replaced the always-on trivy-operator 2026-07-14)
- **PSS:** 11 namespaces `restricted`, 10 `baseline`, 7 `privileged` (each justified — GPU, hostPath, host-network, Blocky's hostPort 53)

## Applications

The 17 apps, with namespace, storage, database, SSO and external access, are listed in [subsystems/apps.md](subsystems/apps.md). The claude-telegram bot's RBAC boundary, set 2026-08-06 (`apps/claude-telegram/rbac.yaml`):

| Access | Scope |
|---|---|
| read | cluster-wide |
| delete | `pods`, `replicasets`, PolicyReports, ClusterPolicyReports |
| `pods/exec` | 13 namespaces, listed in `infrastructure/configs/claude-telegram-rbac/rolebindings.yaml`: app namespaces where the bot has needed exec, plus `loki`. Never its own or `monitoring`. Egress is not the boundary |
| `services/proxy` `get` | `monitoring`: vmsingle, vmalert and Alertmanager only |
| Job create and delete | `popeye` only |
| workload patch | none |
| node SSH | the read-only `agent-diag` forced command |

## Databases

| Engine | Replicas | HA | Proxy | Key apps |
|---|---|---|---|---|
| PostgreSQL (CloudNativePG) | 2 | Streaming replication | PgBouncer for Linkwarden, Mealie and Paperless; Immich, Authentik and Blocky connect directly | Authentik, Blocky, Immich, Linkwarden, Mealie, Paperless |
| MySQL (Percona) | 2 | Async replication | HAProxy | Home Assistant, Uptime Kuma, PriceBuddy |
| Redis (OT-operator) | 1 master + 1 replica + 3 Sentinels | Sentinel quorum (2 of 3) | Static master Service (Sentinel-elected) | Paperless, Immich, Blocky |
| CouchDB | 2 | Active-active | — | Obsidian sync |

DB role name = app name. Postgres roles and databases come from CNPG (`managed.roles` in `cluster.yaml`, `Database` CRs). Percona has no user CRD: MySQL users come from SQL (`docs/disaster-recovery/mysql-create-dbs.sql` on a rebuild). Never drop a database by hand or force-delete a DB pod.

## Backups

- Per-engine logical dumps overnight: Postgres 03:00, CouchDB 03:05, PVCs 03:10, MySQL 03:15. The NAS keeps **30 days**; the nodes run no local age sweep.
- 03:30 replication CronJob on worker-node → NAS (rsync daemon :50555, 30-day history, 500 GB cap). W2 today-only safety leg removed 2026-07-17.
- **Immich library** (weekly, Sun 03:00 UTC): `immich-backup` on **worker-node-2** pulls the NAS-resident library (rsync `personal_folder` module) → tar+sha on W2 + push to the NAS `akhozya-pool1` pool = 2 physical copies on different filesystems, keep-2 each. (W1 `immich-library` PVC decommissioned 2026-07-14, commit `a32f6ef8`.)
- Replication validates all 16 artifacts every night (3 DB dumps, 13 PVC archives: SHA-256 + tar + size + age). If one type fails, the other types still reach the NAS, the failed type stays on worker-node, and the Job fails. `PVC_EXPECTED=13` in backup-replication must match `CRITICAL_PVCS` in pvc-backup. backup-replication and pvc-backup run once, with no retry (`54b4069a`, `dca36ccf`). Telegram alerts go out on failure only.

## Monitoring

- **VictoriaMetrics** — VMSingle + VMAgent + VMAlert + VMOperator. Measured 2026-10-02:

  | Measure | Value | Source |
  |---|---|---|
  | Active series | ~162k | `vm_cache_entries{type="storage/hour_metric_ids"}`, series that received a sample in the last hour |
  | vmsingle memory | ~889 MiB | container working set, `kubectl top pod -n monitoring --containers` |

  Operator chart pinned ≥0.67.1 — 0.67.0 omitted a `networkpolicies` grant operator v0.74.0 needs on every reconcile, and without it the operator parks silently while looking healthy (2026-07-31, commit `63c456a2`). Do not pin back to 0.67.0.
- **kube-prometheus-stack** — runs for Grafana, Alertmanager, kube-state-metrics and node-exporter only. `prometheus.enabled: false` and every VM prometheus-converter is off, so the chart's ServiceMonitors are inert and vmagent scrapes through the hand-written VMServiceScrapes in `monitoring/configs/`. Chart 90.0.0 refuses to render if an enabled control-plane component keeps its default `serviceMonitor.authorization` (2026-09-07, commit `b46d0803`).
- **node-exporter** — collectors beyond the defaults:

  | Collector | Reads | Kept series | Alerts |
  |---|---|---|---|
  | textfile | heal watchdogs, UFW state, node-maintenance runs, db-switchover stops and phase 2 database outcomes, the NAS hardening and Blocky fallback probes, Telegram delivery, the worker VM's state | all | heal, Ufw*, `NodeHealWatchdogStale`, `NodeMaintenanceDBSwitchoverStopped`, `NodeMaintenanceDBSwitchoverUnfinished`, `NAS*` (except `NASLibraryMountMissing`), `BlockyFallback*`, `BlockyIPv6DNSBypass`, `NodeMaintenanceTelegramNotifyFailed`, `T3Worker*` (silent until a node has a worker VM) |
  | systemd (since 2026-10-02) | service, timer, socket, path and target units (the default excludes mount, automount, device, scope and slice) from the host's system bus, through the chart's read-only `/host/root` mount (`DBUS_SYSTEM_BUS_ADDRESS`); no extra hostPath | unit-state series for `state="failed"` only (timer, unit-count and version series stay): about 1.2k series across 4 nodes, against up to about 6k unfiltered | `NodeSystemdUnitFailed`, `NodeSystemdCollectorFailed` |
- **Grafana** — dashboards, OIDC login.
- **Loki + Grafana Alloy** — log aggregation (DaemonSet).
- **Alertmanager** — Telegram alerts.
- **Executor reaches two LAN-only names for its Home Assistant and mirroir apps** — CoreDNS answers `ha.h0melab.work` and `iphone.h0melab.work` with Traefik's ClusterIP. Executor's egress allows Traefik's pods on 443. Its env lists the two origins. Details: "Network" in `apps/executor/README.md`.
- **Executor account alerts** — the CronJob `executor-account-health` (since 2026-12-27; every 5 minutes since 2027-01-01, Exa hourly, Context7 every 6 hours) probes each of Executor's eight monitored apps and pushes to the Uptime Kuma push monitors `executor: <app>`. If a monitor stays down for 5 minutes, after a `down` push or after its heartbeat (1200 s; Exa 5400 s; Context7 23400 s) passes with no push, `UptimeKumaMonitorDown` fires. A failed run fires `JobFailed`. Both summaries point at the "When an alert fires" table in `apps/executor/README.md`.
- **Executor and `TraefikHighLatency`** — the owner took Executor out of the latency alert on 2027-01-01. Its tool calls wait on outside APIs. In the preceding 30 days, `TraefikHighLatency` fired 5 times for Executor, each with 1-5 requests over 1.2 s among 10-62 in the window. If Executor stalls, the account-health push monitors still alert.
- **Popeye** — weekly cluster-hygiene scan.
- **Kyverno** — `KyvernoAdmissionControllerDown` availability alert. No alert summarizes policy violations.

## External access

- **Cloudflare Tunnel** fronts the internet-reachable apps (Authentik, CouchDB, Audiobookshelf, Linkwarden, Stirling-PDF, Mealie, Paperless, Immich) — outbound-initiated, so the router opens zero inbound ports.
- **Internal:** Blocky serves LAN-client DNS; Traefik terminates internal ingress. Cluster DNS is a `coredns-ha` DaemonSet behind `10.43.0.10`: one pod on each node except `immich-vm`, whose taint it does not tolerate.
- **Domain:** `h0melab.work` (TLS via cert-manager DNS-01).
- **WARP device profiles:** Zero Trust managed-network beacon at `192.168.1.129:18443` (LAN-only TLS endpoint, `apps/rustdesk/beacon-*`) auto-switches every enrolled device — home = "Home LAN - direct" (tunnel nothing), away = Default (tunneled `.129/32` for remote RustDesk).

## Storage

- worker-node: 4.22 TB LVM (2 NVMe SSDs) — hosts the bulk of app PVCs.
- worker-node-2: 863 GB extra storage.
- NAS: 15 TB pool, as recorded on 2026-07-13 (the 500 GB figure above is a soft limit inside the replication job, not a quota) — `zl-nas`, ZettLab/zettOS (Debian 12) at `192.168.1.136`. Out-of-cluster backup sink; admin SSH on `:56634` (keys only, sudo password-gated; the ZettOS firewall accepts new connections on LAN2 only from the Mac, the control plane, worker-node and worker-node-2). Every 5 minutes the CP's `nas_watch` probe checks the SSH login methods, tests four closed TCP ports and pings the NAS over IPv6. It cannot check which other hosts can reach SSH. The appliance itself is not a K3s node and not in ansible/k3s scope (the `immich-vm` K3s worker is a VM hosted on it). The pool is an md RAID 6 of six HDDs behind a read-write bcache SSD cache, an md RAID 1 of two Samsung 990 PRO 1 TB drives on firmware 8B2QJXD7. A NAS timer lowers the cache's dirty-data target and raises its lowest flush rate; [`scripts/nas/bcache-writeback-tune/README.md`](../scripts/nas/bcache-writeback-tune/README.md) has the values and the check. Zettlab advises no cache until a ZettOS release fixes the storage-service defect behind the 2026-11-26 to 2026-12-01 pool outage. After each ZettOS update, run the check in that README: `nas_watch` cannot see the timer.
  - **Shutdown panic.** If immich-vm has started since the last boot, a shutdown from software ends in a kernel panic, and the NAS reboots 3 s after it. `weston`, which draws the front LCD, still holds the iGPU's framebuffer when the VM takes the iGPU.
  - The operator keeps the LCD and accepts the panic (2026-12-04).
  - **Memory.** 31 GiB usable. immich-vm holds a fixed 9 GiB of it (12 GiB until 2026-12-31), because the GPU passthrough pins the VM's memory. The `immich-vm-heal` CronJob logs the NAS's available memory every 5 minutes, and the Loki rule `NASMemoryLow` alerts under 3 GiB.
  - To move the NAS, shut it down, then unplug it as soon as its lights and fans go off. After `systemctl halt`, the operator saw the NAS power on 5–10 s after its lights went out.

Storage is node-local (`local-path-provisioner`) — no distributed storage layer by choice; durability comes from the backup chain, not replicated volumes.

## Maintenance

The cluster is reviewed monthly (security scans, policy reports, alert/backup/cert health, dependency freshness). The review also refreshes the public copy of the cluster skills in [agents/](../agents/README.md) with `scripts/sync-agents.sh --update`. [HOMELAB_HISTORY.md](HOMELAB_HISTORY.md) holds the last three months of changes; every change is a commit, so `git log` is the full audit trail.

Worker self-heal watchdogs: `clusterip_heal` (post-reboot kube-proxy DNAT wedge → k3s-agent restart) and `node_isolation_heal` (CP-isolation ladder — k3s-agent restart at 6 min, staggered self-reboot 15/23 min as last resort; **ACTIVE** since 2026-07-23 after a 13-day dry-run soak). Their k3s-agent restarts are flock-serialized via a shared cooldown; phase2 maintenance reboots set a worker-local hold so orchestrated reboots never count as isolation.

worker-node is getting a VM for T3 Code. Since 2027-01-02 its role `t3_worker_vm` is on there, but no VM exists yet. After the first K3s restart since then, the kubelet on worker-node keeps 28 GiB for the VM and the system, and pods can use about 33 GiB. Design and next steps: [the design's "Order of work"](superpowers/specs/2026-12-31-t3-worker-vm-design.md#order-of-work). Operation: [runbooks/t3-worker-vm.md](runbooks/t3-worker-vm.md).

### Upcoming deadlines

[SECRETS_ROTATION.md](SECRETS_ROTATION.md) is authoritative for rotation details. Recurring timers (sync 10 min, drift-heal 03:00 and 15:00, weekly update Sat, security scan 1st) are not listed.

| Due | Item |
|---|---|
| unscheduled | Deferred: monitoring-ns Traefik middleware fork (necessary namespaced duplication — low priority); offsite backup (owner decision — accepted, documented-only); a first-start drill of the control plane; a rename of the sshd drop-in; an update of worker-node's I226-V NIC firmware, now 2.17 (the operator agreed on 2026-11-30 to do it after the cable test; read the NIC's eTrack ID first to choose the image) |
| 2027-01 (monthly review) | Monthly restore drill: MySQL (skill `backup-restore-drill`). PostgreSQL passed on 2026-12-22 |
| 2027-01 (monthly, by the operator) | Run `.backup/secrets-backup.sh` and move the archive to 1Password. The last archive is from 2026-12-22 22:57 UTC. Archives made from 2026-11-09 until the script fix of 2026-12-22 (PR #1863) lack `blocky-credentials`. The archive of 2026-12-22 predates the version of the script that stops at a Secret it cannot read, so compare its file list with the script, or make a new archive |
| Each monthly review until done | Check that a k3s minor PR waits for Dashboard approval; no release has tested this yet. If `gh api 'repos/k3s-io/k3s/git/matching-refs/tags/v1.38.' --jq '[.[].ref] - [.[].ref \| select(contains("-rc"))] \| length'` prints 0, k3s has no 1.38 release yet: keep this row. Otherwise `gh issue view 32 -R AKhozya/homelab --json body --jq .body \| grep -A3 -i '^## Pending Approval'` must list the k3s update, and no open k3s PR may exist before you tick it. Then follow the `k3s-upgrade` skill (release notes first) and delete this row |
| 2027-02 (monthly review) | Delete the n8n skip in the PostgreSQL restore loop of `docs/disaster-recovery/README.md`. The last archive that holds an n8n dump leaves the NAS by about 2027-01-25 |
| Each monthly review | Authentik's sign-in must not ask for a password. Upgrades re-create the password step's binding, and blueprint `40-remove-password-binding` keeps the step switched off. Run the check in [authentik-passkey-rollback.md](runbooks/authentik-passkey-rollback.md#check-that-the-password-step-is-off) |
| Each monthly review | IPv6 (on since 2026-11-15): in the eero app the IPv6 firewall rule list is empty and UPnP is off. `blocky_fallback_ra_rdnss{state="fallback_only"}` is 1. The CP's `<private range>::53` address is the eero's IPv6 DNS primary |
| Each monthly review until done | Ask the operator whether to plan the dual-stack rebuild this month. The operator deferred it on 2026-12-03. K3s cannot add dual-stack to a running cluster, so dual-stack needs a rebuild. The five preparatory PRs (#1617, #1623, #1627, #1628, #1667) have merged. The cut-over waits for decision 11: 14 quiet days in a row on the CP link. Count only full UTC days that monitoring covers, and check each carrier change on the CP's `enp3s0` against the CP's boots. If a change falls outside a boot, or a day lacks coverage, the count starts again. `NodeNetworkLinkFlapping` fires only above 4 changes in 10 minutes, so a silent alert does not prove a quiet day. The CP link meets the 14-day requirement: from 2026-12-01 through 2026-12-21 every full day has at least 1438 of 1440 samples, and each carrier change falls in a boot (2026-12-05, 12-12, 12-13 and 12-19). Check the days since then again before the cut-over. The next step is the rebuild plan: brainstorm, then a written plan. This repo ignores the plan's inputs. The private repo `AKhozya/homelab-rebuild-research` holds a copy. Before each monthly review, run its `sync.sh` on the operator's Mac. If the sync changes any files, commit and push those changes in the private repo. The inputs:<br>main tree `docs/plans/`: `2026-11-17-k3s-dual-stack.md` (decisions), `2026-11-19-dual-stack-lab.md` (lab; Task 9 lists the production blockers), `2026-11-24-dual-stack-pre-rebuild-design.md`<br>`~/lab/out/`: `results.md`, `production-drafts.md`, `patches/`<br>Time the copy from the NAS and each database restore before choosing the window |
| Next change that restarts MySQL | Remove the three `BOOTSTRAP_*_TIMEOUT` env vars from `infrastructure/configs/databases/mysql/cluster.yaml`. They do nothing from crVersion 1.3.0. The comment there says why. Removing them alone restarts MySQL |
| 2027-01-03 | Read the Traefik access log for `executor.h0melab.work` since 2026-12-27: lines exist, and none has status 429 from `traefik-rate-limit-standard` (300 a minute per IP). The Mac's calls to all eight Executor apps now share one IP |
| 2027-11-19 | `cloudflare-tunnel-mgmt-token` expires at Cloudflare; rotate before then |
| 2027-12-27 | Executor's Voiceflow key `executor-homelab` expires. Replace it before then: "Where things live" in `apps/executor/README.md` |
| 2027-03-31 | 180-day secret rotation — every row in SECRETS_ROTATION.md that shows 2027-03-31 (the 2026-10-02 batch). Follow [SECRETS_ROTATION.md](SECRETS_ROTATION.md). Blocky's PostgreSQL user keeps its own date (2027-06-20) |
