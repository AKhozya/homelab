# Homelab History

The engineering record for the cluster: review findings, incidents and finished work. It keeps the last three months of dated entries, newest first. A new entry goes at the top, and each monthly review deletes the entries older than three months. Git keeps every deleted entry, so `git log -p -- docs/HOMELAB_HISTORY.md` is the full record.

**Active status:** [HOMELAB_ANALYSIS.md](./HOMELAB_ANALYSIS.md) · **Design rationale:** [ARCHITECTURE.md](./ARCHITECTURE.md) · **Coverage:** the last three months below; the Milestones table summarises October 2025 onward.

## Milestones

| Window | Milestone |
|---|---|
| Oct 2025 | Security hardening pass — PostgreSQL NetworkPolicies, Kyverno policy phases 1–3, SOPS secret encryption, Cloudflare Tunnel, HA for critical components |
| Nov–Dec 2025 | SSO across the app fleet (Authentik OIDC), backup validation (SHA-256), monitoring HA (Prometheus/Alertmanager 2-replica) |
| Q1 2026 | Node maintenance as ansible roles, Authentik passkey-first auth, Blocky DNS migration, Redis Sentinel HA |
| Q2 2026 | DNS decoupling + coredns-ha DaemonSet, CNPG anti-flap hardening, per-app CSP rollout, Flux bootstrap flatten |
| Q3 2026 | immich-vm joins as a GPU worker, Kyverno moves to CEL ValidatingPolicies, trivy-operator becomes a monthly CronJob, ultrareview fix batches, node heal watchdogs, RustDesk and the WARP beacon |

The table summarises the months before the dated entries below.

## Changelog

### 2027-01-02 — worker-node is prepared for its T3 Code worker VM

The second step of [the design](superpowers/specs/2026-12-31-t3-worker-vm-design.md). No VM exists yet.

| Part | Change |
|---|---|
| role `t3_worker_vm` | on for worker-node. It installs QEMU, passt, the units and the scripts, and starts nothing |
| memory | after its next K3s restart, the kubelet on worker-node keeps 28 GiB away from pods. They can then use about 33 GiB instead of 61 |
| firewall | port 65322 is open from the LAN on worker-node. Nothing listens there yet |
| weekly reboot | phase 2 stops the VM before the last checks, for at most 180 s, and goes on if the stop fails |

### 2027-01-02 — The role for a T3 Code worker VM is in the repo, switched off

The owner approved [the design](superpowers/specs/2026-12-31-t3-worker-vm-design.md) of a VM on worker-node in which coding agents work. This is its first step. The role changes nothing on a node: on the two physical workers a configuration run now looks for leftovers of it. On 2027-01-01 neither worker had any of its files, units, processes or user.

| Part | Detail |
|---|---|
| role `t3_worker_vm` | units for QEMU and passt under a user of their own, two independent blocks between the guest and every private address, a check of both each minute, an emergency stop, and a removal. If the removal stops half way, the next run resumes it. It deletes only the role's own files |
| alerts | the group `t3-worker-vm-alerts`. It stays silent until a node says that a VM belongs there |
| tests | offline in CI; on a throwaway VM and a two-node k3s on the workstation |
| next | the switch for worker-node, with its firewall port, memory reserve and Saturday step. It waits for the owner |

### 2027-01-01 — The bot's Claude Code ignores a project's BASH_ENV

A project's `.claude/settings.json` can set `BASH_ENV` in its `env` block. Claude Code runs hook commands through bash, and bash runs the file that `BASH_ENV` names before each hook. So a trusted project could skip any hook that bash runs. A throwaway project on the Mac proved it: the file ran before 9 hooks and helpers.

Managed settings outrank project settings and merge `env` one variable at a time. A managed file that sets `BASH_ENV` and `ENV` to empty strings prevents project settings from overriding either variable:

| Machine | File | Status |
|---|---|---|
| claude-telegram pod | `apps/claude-telegram/managed-settings.json`, mounted at `/etc/claude-code/managed-settings.json` in `chezmoi-init` and `claude-telegram`, the two containers that run `claude` | this change |
| the Mac | `~/.config/claude-managed/` in dotfiles, installed with sudo | separate change |
| T3 worker VMs | the setup inside each VM (the `t3_worker_vm` role configures only the host) | noted for that later step, not started |

### 2027-01-01 — CI reports two ways a script hides a failed command

A search of 30 days of review findings showed one mistake more than any other in this repo's scripts: a command fails, and the script goes on. Two forms of it now fail CI through ast-grep rules in `scripts/ci/ast-grep/`.

| Rule | Incidents in December | Found in the repo |
|---|---|---|
| `mapfile-hides-failure` | 5 | 9 places, now with `wait "$!" \|\| exit`. `check-init-resources.sh` also dropped its `2>/dev/null \|\| true`, so it no longer passes after a failed `grep` |
| `errexit-off-in-condition` | 5 | none |

### 2026-12-31 — immich-vm goes from 12 to 9 GiB, and Loki rules watch the NAS's memory

The owner wants room on the NAS for a second VM of 8 GiB. The highest reading of immich-vm's use in 90 days was 5.3 GiB; five of those days have no data. The NAS cannot take unused memory back from the running VM: GPU passthrough pins all of it, and QEMU then ignores the balloon.

| Limit | Detail |
|---|---|
| no swap in the guest | the pod limits (server 5 GiB, machine learning 7 GiB) add up to 3 GiB more than the VM. Before, they equalled it. If machine learning holds all three model families (about 5.6 GiB, measured 2026-09-07) while the server is at its peak (2.9 GiB), the guest runs out |
| alerts | `NodeHighMemory` for the guest over 85%; new Loki rules `NASMemoryLow` and `NASMemoryReadingMissing` for the NAS |

### 2026-12-29 — Executor serves five MCP servers, with hourly account alerts

Claude Code, Codex and Percy now reach Exa, Context7, Voiceflow, agentic-coding-school and superlogical through Executor (design `3ee2fd45`, #1936; spike results and owner decisions `bb596802`, #1945). Context7 replaced docfork. The Mac's direct registrations of these servers are gone. On 2026-12-30 the owner turned off the last two plugin routes on the Mac (dotfiles `474d3497`). Claude Code blocks the Exa plugin's MCP server and keeps its skills. Codex turns off its Context7 plugin. The Mac now reaches all five servers only through Executor.

| Part | Merge |
|---|---|
| tooling: `check-connection.mjs` reads every page of a connection's tool list, runs only the allowed tools named in `--call`, and checks that one tool outside the grant is refused | `8ac0e9d7` (#1944) |
| Exa through Executor first on the Mac; Claude Code signs in with "All tools" | `45ad6f37` (#1946) |
| Voiceflow by personal key (Voiceflow refused Executor's OAuth callback); Percy gets 294 of its tools, without billing or project and workspace deletes | `68258038` (#1948) |
| agentic-coding-school and superlogical by the owner's OAuth sign-in; Percy gets all their tools | `c87d05b5` (#1949) |
| Context7 replaces docfork; Percy gets its two read tools | `84d54121` (#1950) |
| account alerts: the CronJob `executor-account-health` probes each app hourly through the `monitor` bot and pushes to the Uptime Kuma monitors `executor: <app>` | design `2f14b10a` (#1951), `e5430e2f` (#1953) |
| drills: a missed run, a failed grant save and a deleted saved grant raised alerts or recovered as the README says; the owner waived the wrong-key drill | #1954–#1960, `1f5841b4` (#1963), #1970 |

The alert summaries and the Job's failure lines name the README's "When an alert fires" table. Two limits remain. For a wrong key, a spike showed only that the upstream call refuses it; no alert has fired for one. Nobody has seen the OAuth apps' `down` path, because neither service lets the owner revoke one client's grant; the owner accepted that gap.

### 2026-12-26 — CI checks its own workflows with zizmor

The `shell lint` job runs zizmor 1.33.1 on `.github/`. The first scan reported 2 high and 15 medium findings.

| Item | Change |
|---|---|
| Checkouts | 14 of 15 no longer leave the job's token in the git config. The bot image build still needs it to push a tag |
| `GITHUB_PATH` writes in the two composite actions | false alarms, the 2 high findings: they add a constant path. Each has an ignore comment |
| `flux-update.yaml` | its `GITHUB_TOKEN` can only read. The PR comes from `FLUX_UPDATE_TOKEN`, as before |

### 2026-12-26 — A check of the tunnel routes, faster node tests

- **Tunnel routes:** a pre-commit hook refuses a commit if the two route lists in `cloudflared-config-secret.yaml` differ.
- **Node test harness:** `run-all.sh` runs two scenarios at once.

### 2026-12-26 — Validate fetches its schemas with git and retries refused downloads

From 2026-12-24 to 2026-12-26, 31 of 98 Validate runs had a failed job. One failure was real.

| Cause | Runs | Change |
|---|---|---|
| `raw.githubusercontent.com` refused kubeconform's schema requests | 28 | one job fetches both schema repositories with git and checks all seven roots from disk |
| `ghcr.io` answered 429 to the immich chart pull | 2 | the check pulls the chart first, in up to three attempts, and renders the file |

The tool downloads from GitHub releases now retry too. If the schema repository lacks the Kubernetes version, the job now fails. Before, kubeconform skipped every built-in kind and the job passed.

### 2026-12-26 — Monthly security scan lists packages with known CVEs

The scan on the 1st of each month runs `arch-audit` after lynis and rkhunter.

| Item | Behaviour |
|---|---|
| List | the monthly summary log names each installed package with a known CVE. If an update fixes it, the line says `Update to at least` |
| Vulnerable packages found | no alert: the monthly review reads the list |
| Advisories cannot be read | three tries, each with a 60 s limit, then the scan fails and sends a Telegram message |

### 2026-12-25 — Authentik sign-in without a password again

Sign-in asked for a password again, then for a passkey or a TOTP code. The upgrade to Authentik 2026.11.0 on 2026-12-03 applied `default-brand.yaml`, which also applies the default sign-in flow. In a local copy, that creates the password step again.

| Item | Change |
|---|---|
| Password step | blueprint 40 no longer deletes the step's binding. It adds a policy that always skips the step, and the default flow does not touch that policy |
| Account without a passkey or TOTP | sign-in is refused. Before, sign-in offered to enrol a passkey, so without the password step a username alone was enough to do that, for example for Authentik's built-in `AnonymousUser`. On 2026-12-25 that account had no device and no sign-in on record |
| Docs | the email recovery flow does not sign anyone in. If the passkey and TOTP are both lost, a one-time link from the cluster does |

### 2026-12-25 — Audit of the repo: seven groups of fixes

An audit looked for leftover code and wrong facts. The owner approved the first seven groups of its ranked list.

| Group | Change |
|---|---|
| Alerts | the namespace quota and StatefulSet alerts could never fire, and the out-of-memory alert stayed on. Two repeated alerts are gone |
| Recovery instructions | the Authentik lock-out runbook, the config rollback and the secrets restore follow an order that works |
| Apps and network | HomeHub, Mealie and Paperless stop the old pod before they start the new one, because two pods must not share one volume. The CouchDB chart's NetworkPolicy, which let every pod reach the database, is gone |
| Check scripts | the shared skill scripts no longer report success for a check that did not run |
| Backups | a failed CouchDB or Immich run no longer leaves data that nothing deletes |
| Nodes | fixes to the heal watchdogs and the firewall role |
| Comments and docs | facts that no longer hold, in about 40 files |

### 2026-12-25 — Three setup Jobs are gone

A setup Job creates the first admin of an app. Kubernetes deleted each finished Job after 24 hours, and Flux then created it again, so these three ran every day.

| Item | Change |
|---|---|
| Immich | `IMMICH_ALLOW_SETUP: "false"` replaces `immich-admin-setup`. On an empty v4.0.1 it refuses the admin sign-up and the restore page, and an existing account still logs in |
| Home Assistant, Uptime Kuma | their setup Jobs are gone. Both apps are on the LAN only, and a restore brings their accounts back. The owner keeps both passwords in 1Password |
| Secrets | `immich-admin-credentials`, `home-assistant-admin-credentials` and `uptime-kuma-admin` are gone from the cluster and from the backup scripts. Git history keeps the encrypted files |

### 2026-12-25 — Cloudflare routes: a warning if they differ from Git, and a tunnel that starts without the API

| Item | Change |
|---|---|
| Hourly job | if the routes at Cloudflare differ from Git, the run of `cloudflared-route-sync` fails, so `JobFailed` warns every hour until they match. Before, it logged the difference and reported success. The job never writes |
| Tunnel start | if Cloudflare's API does not accept the routes, the init container retries temporary failures up to three times. Then cloudflared starts with the routes stored at Cloudflare, and the Loki alert `CloudflareRoutesNotSent` warns. Before, the pod did not start |
| Migration | the init container remains the only writer. Steps 2-6 of the plan of 2026-11-18, which give that role to the job, are not done |

### 2026-12-25 — Fixes and cuts from the repo-wide clean-up audit

An audit of every tracked file looked for code and text that does no work. These changes came first; each is its own PR.

| Item | Change |
|---|---|
| PostgreSQL rebuild | `postInitTemplateSQL` in `cluster.yaml` named the extension `uuid-ossp` without quotes, which is a syntax error, so a cluster built from Git would have stopped at its first start. The line had never run, because the live cluster is older than it. No other file in the repo names the extension, so the line is gone |
| Bot sync | the sync sidecar reset the bot's homelab checkout to `origin/main` even if it held commits that were never pushed. It now only fast-forwards: Git keeps local commits, and refuses if the two histories diverge. At pod start, the init container first puts such commits on a branch `unpushed-<time>`, and skips its reset if Git cannot create the branch |
| Secret backup | 24 exports in `secrets-backup.sh` ignored every `kubectl` error, so an archive could lack a Secret while the script reported success. Now a failed export stops the run, and so does a JSON export that is not a Secret. A failed run removes its plaintext files, and the files are readable by their owner only |
| SOPS check | it accepted a Secret if one value was encrypted. Now it tests each value: if one is neither empty nor null, it must start with the SOPS marker |
| Dashboards | the seven Grafana boards in `monitoring/configs/grafana-dashboards/` are gone (16,647 lines). The operator does not use them. Four pointed at a data source that no longer exists. The Blocky board and the boards of the kube-prometheus-stack chart stay |
| `agents/` | the public copy no longer holds tests, or the three skills that are not about this cluster (`chezmoi-sync`, `catch-up`, `context-layer-architect`). Dotfiles keeps all of them |

### 2026-12-24 — Lost MySQL write during a planned move, and its fix

The reboot run moved the MySQL primary from `main-mysql-mysql-1` to `main-mysql-mysql-0`. The move reported success, but one heartbeat row stayed only on the old primary. After its node rebooted, that pod crash-looped with `local data is ahead of the primary`, and phase 2 skipped `worker-node-2`.

| Item | Detail |
|---|---|
| Cause | orchestrator's 1 s repair loop (`RecoverNonWriteableMaster`, on by default in the operator) made the old primary writable again during the takeover: openark/orchestrator#1457 |
| Repair | an agent replayed the missing row on the primary under its original GTID, with the operator's approval. The replica then rejoined |
| Fix | `mysql-move` puts the old primary in orchestrator downtime before the takeover, as the Percona operator does in its own switchovers. After the takeover it checks that the new primary has every transaction of the old one, and stops before the reboot if not. See `node-maintenance/README.md` § How a move avoids losing writes |
| Proof | in a local copy (Percona Server 8.4.13-13.1, orchestrator 3.2.6-19, a write every 50 ms), 24 of 44 moves without the downtime lost a write or failed, and 0 of 38 with it |

### 2026-12-24 — n8n removed

The operator no longer uses n8n. All three of its workflows were inactive and its execution table was empty.

| Item | Result |
|---|---|
| App | this change deletes `apps/n8n/`, and Flux then deletes the namespace. That deletes the PVC and its data too: `prune: disabled` on the PVC stops only Flux, not the namespace deletion |
| Database | CNPG dropped the `n8n` database and role through `ensure: absent` (PR #1892). The drop first failed with `being accessed by other users`, because PgBouncer still held idle connections. A later CNPG retry succeeded. A second PR then removed both entries and the `n8n-db-user` Secret. If one PR removed the entries at once, CNPG would leave the database and the role behind |
| External access | the tunnel hostname is out of both keys of `cloudflared-config-secret.yaml`. A cloudflared pod needs a restart to send the new routes to Cloudflare, because its init container does the PUT |
| Backups | `CRITICAL_PVCS` and `PVC_EXPECTED` go from 14 to 13 together. Older archives that hold n8n data leave the NAS with the 30-day sweep. Until then the PostgreSQL restore loop in the DR runbook skips `n8n.dump`, because its database no longer exists |
| Secret backup | `.backup/secrets-backup.sh` stops if `.backup/secrets/` already exists, so a leftover directory cannot carry old n8n secrets into a new archive |
| Node maintenance | the phase 2 Telegram summary no longer has an `n8n Ready:` line |
| CI fixtures | mealie's Deployment, Job and kustomization and obsidian's `init-script.yaml` replace the stored n8n files |

### 2026-12-22 — Monthly restore drill: PostgreSQL

The first recorded monthly drill. All seven databases of `postgres_20261222_030001.tar.gz` restored with no `pg_restore` error.

| Item | Result |
|---|---|
| Dump | read from the NAS over SSH, 82 MB. SHA-256 `0b0ef437e8fa75aab5bffa8aacfa5677932a029db1042b76cf228c8d27ce2235` matches the file beside it |
| Where | a throwaway container on the Mac with no network, image `ghcr.io/cloudnative-pg/postgresql:18.7-standard-trixie`, not a scratch namespace: the Claude Code rules deny `kubectl delete namespace`, so an agent could not remove one |
| Time | 29 s, with all seven restores running at once |
| Freshness | the newest rows of blocky, n8n and authentik are from 02:59 to 03:00 UTC, the start of the dump |

| Database | Rows restored | Rows live, about 20 h later | Difference |
|---|---|---|---|
| authentik | 409111 | 407403 | task log, tasks and sessions |
| blocky | 585150 | 554957 | the query log |
| immich | 296572 | 296581 | the memories tables |
| linkwarden | 112 | 115 | 3 migrations. The Linkwarden 2.18.0 deployment followed the dump. The live database has 2 more tables |
| mealie | 31 | 31 | none |
| n8n | 26678 | 33938 | mostly scheduled tasks. The n8n 3.7.4 deployment followed the dump. The live database has 5 more tables |
| paperless | 29110 | 29268 | the task table |

Two settings of the scratch server matter. The first try lacked them and failed:

| Missing setting | Failure |
|---|---|
| `initdb -E UTF8` | linkwarden: `collation "pg_catalog.und-x-icu" for encoding "SQL_ASCII" does not exist` |
| `docker run --shm-size 1g` | immich: the build of `clip_index` ran out of shared memory |

The drill restored without owners and grants, so it does not test the roles.

**NAS access from the Mac:** 1Password holds the login key, but `~/.ssh/config` still pointed at a file. The config now uses the 1Password agent.

| NAS array | Members | Activity | Mismatches |
|---|---|---|---|
| `md127` (RAID 6, the disks) | 6 of 6 up | idle | 0 |
| `md126` (RAID 1, the SSD cache) | 2 of 2 up | idle | 0 |

### 2026-12-22 — Monthly review: the secrets restore would have stopped at Blocky, the last overdue password rotates, trivy retries each image

**The secrets restore was broken since 2026-11-09.** `cc95b610` renamed Blocky's Secret from `blocky-config` to `blocky-credentials`, and the scripts in `.backup/` kept the old name.

| Step | What happened with the old scripts (run against a stub `kubectl`) |
|---|---|
| backup | the export failed with a warning, and the shell redirect left an empty `blocky-config.json` in the archive |
| restore | `kubectl apply` failed on the empty file, and `set -e` stopped the script. The Secrets of claude-telegram, PriceBuddy, CouchDB, backup-replication and the Cloudflare tunnel config never came back |
| fix | both scripts use `blocky-credentials` and delete empty exports. A restore of an old archive now finishes too |

An archive made between 2026-11-09 and this fix lacks Blocky's credentials. Flux restores them from SOPS.

| Item | Result |
|---|---|
| `blocky-db-user` password | rotated 17 days late (`b0c92de3`, PR #1861). Both Blocky pods logged in to PostgreSQL after their restart |
| worker-node-2's network file | ansible now writes it from `static_ipv4` (PR #1862), so no node has a hand-made one |
| trivy scan | the first pod failed after 85 images, because ghcr.io answered `TOOMANYREQUESTS` for one of them, and the Job repeated the whole scan. The CronJob now makes up to three attempts per image |
| k3s Renovate rule | the docs promised a 3-day wait for a patch, but no rule set it: PRs #1414, #1664 and #1807 opened within about a day. `renovate.json` now sets the wait |
| n8n without the statement-timeout workaround | closed: 30 days of logs hold no statement timeout, and no container restarted |
| static IPv4 at boot | closed: after the 2026-12-19 reboot all four nodes had `proto static` default routes |
| dual-stack rebuild | the CP link met the 14-day requirement. The rebuild stays deferred until the owner decides |
| CI | `test-notify.sh` existed but no job ran it; `node-script-tests` runs it now |
| monthly restore drill | done the same evening: see the PostgreSQL drill entry above |
| monthly secrets archive | done the same evening. 1Password holds the archive. The agent confirmed that both SHA-256 hashes matched, then deleted the local file. The script no longer asks for `main-postgres-superuser`, a Secret that `enableSuperuserAccess: false` rules out |

| Sweep | Result |
|---|---|
| Security scans | 0 rootkits on 4 nodes. The three physical nodes list 8 more changed files than in November. On worker-node they belong to the `kmod` and `sudo` package updates |
| Kyverno | 13 policies, all Deny; 2834 pass, 0 fail |
| Alerts | only Watchdog |
| Certificates | all Ready; the earliest expiry is 2027-01-29 |
| Backups | all 6 CronJobs on schedule; the NAS holds all 17 artifacts of 2026-12-22 |
| Databases | PostgreSQL and MySQL primaries on worker-node; the Redis sentinels agree on one master |
| Image CVEs (fixable) | CRITICAL 115, HIGH 2974 over 85 images (November: 84 and 1382 over 79). 46 of the CRITICALs sit in the PriceBuddy scraper `v1.0.1`, whose Ubuntu 22.04 base dates from 2026-09-25; upstream has no newer tag |
| Popeye | A (90) |
| k3s | 1.38 has release candidates only, so the Dashboard-approval row stays |

Three read-only passes over docs, comments and skills found stale statements; this change corrects them. HISTORY now starts at 2026-09-26; the Q3 2026 Milestones row covers the entries that this review removes.

### 2026-12-21 — Audiobookshelf 3.0.0 needs a writable client build and wasm

Renovate's bump to 3.0.0 (#1837, `c85e6910`) crash-looped the new pod from 2026-12-20 22:28 UTC, and `PodCrashLooping` fired. The 2.39.0 pod kept serving, because a rolling update with one replica keeps the old pod until the new one is Ready.

| Item | Detail |
|---|---|
| Cause | v3 serves a new Next.js web client. At each start it rewrites the base-path placeholder in `/app/client-react/.next`, and the image expects that folder to be writable. Kyverno requires a read-only root filesystem, so the rewrite failed with `ENOENT: mkdir '/app/client-react/.next/abs-base-path-snapshot'` |
| Fix (#1838, `0082bd93`) | An init container from the same image copies `.next` into an emptyDir (1Gi) that the server mounts over `.next`. It empties the emptyDir first: a copy over a rewritten build restores the placeholder while `abs-base-path.json` still says the rewrite is done. Both image tags must stay equal |
| CSP | The v3 comic reader compiles `unrar.wasm`. On the live page, `csp-inline-enforced` blocked `WebAssembly.compile()` with a `CompileError`. `csp-permissive-enforced` allows WebAssembly, so the ingress moves to that tier. Nobody has opened a real comic, EPUB or PDF yet: the library holds only mp3 files |
| Strategy | `Recreate`: a rolling update ran the old and new pods against one SQLite file at once |
| Other breaking change | v3 removes the legacy user API token. Clients that used one must log in again or use an API key. Nothing in this repo used one |
| Checked | Startup log `Next client basePath is "/audiobookshelf"`; `.next` is 35 MB; memory about 85 MiB of 512 MiB; no database migration |

### 2026-12-19 — immich chart 0.14.0 moves the library volume, so the upgrade fails

The chart 0.14.0 upgrade (#1833, `13d7dd22`) failed from 22:18 UTC, and `FluxResourceNotReady` fired. The failure came before Helm changed anything, so the 0.13.4 release kept running with server and machine learning v4.0.0.

| Item | Detail |
|---|---|
| Cause | Chart 0.14.0 adds a `cache` volume to the server and lists it before `data`. The postRenderer replaced volume 0 with the NAS hostPath, after a `test` that volume 0 is `data`. That `test` failed, as intended, and stopped the upgrade |
| Fix | `server.persistence.data` in the chart values now sets the hostPath by name, and the postRenderer no longer touches the library volume. `globalMounts` must name `/data`. If it is missing, the chart mounts the library at `/var/lib/immich-library` |
| Schema check | The release turns it back on. Chart 0.14.0 bundles its schema, and Helm 4.3.3 accepts it with our values |
| Machine learning URL | The release no longer sets `IMMICH_MACHINE_LEARNING_URL`. Immich v4 deprecates it, and the chart sets its replacement, `IMMICH_CONFIG_MACHINE_LEARNING_URLS`, to the same address |
| CI | `helm-render` passed on #1833, because it rendered the chart without the release's postRenderers. It now applies them for every release, and fails on the manifest that #1833 merged |

### 2026-12-17 — K3s and Executor upgrades, Telegram delivery and cert-manager installation

| Component | Operational effect |
|---|---|
| K3s (#1807, `dd5bd6cb`) | All four nodes run `v1.37.4+k3s1`. CI uses 1.37.4 for schema checks and Helm rendering. The number of skipped schemas stayed the same in each of the seven builds. |
| Executor (#1811, `835a23c1`) | The owner approved the direct upgrade to beta.94. The [upgrade record](../apps/executor/README.md#upgrade) lists the Exa check and recovery limits. |
| Telegram | The control plane logged curl exit 35 at 18:35 UTC. The notifier now retries that TLS handshake failure once. It reports the result of the last attempt. |
| cert-manager | Kyverno rejected the post-install Job in a server dry run. The same check passed with CPU and memory limits. The three rendered Deployments stayed identical. |

### 2026-12-17 — immich drops the IMMICH_HOST override

| Item | Detail |
|---|---|
| Override | v3.4.3 starts its own metrics server ([immich-app/immich#33480](https://github.com/immich-app/immich/pull/33480)), so the metrics ports answer with the default host again. `IMMICH_HOST: "0.0.0.0"`, added on 2026-11-19, is gone |
| Startup warning `The function "user_search" exists but should be removed` | not an immich fault, and immich needs no change. CloudNativePG 1.25.0 creates `public.user_search` in every database for PgBouncer. CloudNativePG 1.31.0 maintains only the copy in the `postgres` database and leaves the old copies in place. The pooler queries the `postgres` copy (`auth_dbname = postgres`). Whether to drop the old copies is a separate decision. Only `postgres` and `cnpg_pooler_pgbouncer` may execute the copy in the immich database |

### 2026-12-16 — immich upgrades fail on Helm 4.3.3, so its schema check goes off

The upgrade to immich v3.4.3 (#1801, `a38e1a9f`) failed from 21:33 UTC. `FluxResourceNotReady` fired for it. The pods kept running server v3.4.2 and machine learning v3.4.1.

| Item | Detail |
|---|---|
| Cause | Flux 2.10.2 (`6671d486`) brought helm-controller 1.7.3 with Helm 4.3.3. That Helm refuses a `values.schema.json` that points at a remote file, and immich chart 0.13.4 has one. On 2026-12-16, `helm show chart` reports 0.13.4 as the newest chart. [immich-charts#428](https://github.com/immich-app/immich-charts/issues/428) is open |
| Fix | `disableSchemaValidation: true` for install and upgrade, one of the two remedies in the helm-controller 1.7.3 changelog |
| Check | Helm 4.3.3 reproduces the error with the check on. With the check off it renders the same output as Helm 4.3.1 with the check on, so the current values pass the schema |
| CI | `helm-render` now skips a chart's schema if its release sets both flags. Without that, the job fails on immich as soon as the GitHub runner has Helm 4.3.3, and then no PR can merge. A local run with 4.3.3 showed that failure for immich only, out of 12 charts |
| Not chosen | a copy of the chart with the schema built in: about 176 files in this repo, and Renovate would no longer update the chart |

### 2026-12-16 — Executor moves from beta.84 to beta.92

The owner merged Renovate's PR #1794 (`72ddd8e1`) at 13:51 UTC, and the new pod was Ready at 13:53. The pin had stayed at beta.84 because of upstream issue #2666, where a direct call to an app's own tool fails in Claude Code.

| Item | Result |
|---|---|
| #2666, in throwaway containers | the call fails on beta.87 (Claude Code 2.1.348) and works on beta.92 (Claude Code and Codex 0.177.4). [Reported upstream](https://github.com/UsefulSoftwareCo/executor/issues/2666#issuecomment-7773116243); the issue is still open |
| Copy before the upgrade | the volume's files, read from the running pod to the Mac at 13:50 UTC. SQLite's integrity check passed on all six databases. Executor was not started from it |
| Pod | no restarts and no error lines in the log; 593Mi of memory five minutes after the start |
| Clients | Claude Code and Codex list the same four Exa tools, and Percy lists its two. Exa searches from Claude Code and Percy returned results. No client had to sign in again |
| Going back to beta.84 | a rebuild (`apps/executor/README.md`). The old image alone is not enough: beta.92 removes tables and columns that beta.84 uses (read in source). Clients can have changed their grants since the copy, so putting it back could restore a grant that someone revoked later |

### 2026-12-13 — the Executor rebuild drill passes

A throwaway Executor on Rancher Desktop passed the quarterly drill in the `backup-restore-drill` skill. The drill built it from `main` at `54b193a8` (beta.84) and followed only `apps/executor/drill/README.md` and `apps/executor/README.md`. The instance ran from about 22:45 to 22:47 UTC. The drill changed nothing in production. The person who runs the homelab took no step in it.

| Item | Result |
|---|---|
| Owner setup | `self-host/setup` 200, the pod turned Ready, and the owner's sign-in returned a session |
| NetworkPolicy | the probe from `default` was refused; with the allow rule, the control returned `{"status":"ok"}` |
| Guard on | the new pod turned Ready with `ALLOW_NO_OWNER=false`, `owner-guard` logged nothing, and the owner still signed in |
| State | the Exa app deployed from Git with `deploy-app.mjs`, the Exa key from 1Password, groups `owners` and `bots`, Exa shared with both, and a bot account made through an invitation |
| Connections | `mac` and the bot's connection, each created with a fresh UUID as its `id` |
| Check | `check-connection.mjs` on the bot's connection printed `PASS`. Refresh-token revoke 200, access-token revoke 400, as on 2026-12-12 |
| Torn down | the drill's token deleted (then 401), then the namespace |
| Gaps fixed | `drill/README.md` gains the API calls for the dashboard-only steps (token, invitation, groups) and a corrected port-forward note. Rebuild step 9 now says that a UUID works as the ID |

### 2026-12-13 — Percy uses the Executor MCP gateway

Percy's Worker (`slack-agent`) reaches Executor through the Workers VPC Service `executor` and calls Exa only through the `percy` connection. Percy's PR #38, in its own repo, holds the Worker change. This repo's part is the docs merge `ae7e1605` (#1770).

| Item | State |
|---|---|
| Cloudflare | Percy's deploy token has Connectivity Directory: Bind. The Worker has one VPC binding, `MCP_GATEWAY` -> `executor` |
| Sign-in | the owner approved Percy's device sign-in as `PercyBot` at 16:43 UTC. The Worker renews the token. A search at 17:44 logged a renewal |
| Check: searches | four Slack searches each call `tools.exa.web_search_exa` through the gateway |
| Check: Activity | on 2026-12-13, Executor's Activity page lists only `web_search_exa` calls by `PercyBot` |
| Check: tool surface | the gateway's search finds no `feedback` or `apps` tool |
| Check: binding | the README's binding check prints `-> executor` |
| Removed | Percy's own Exa key: the Worker secret `EXA_API_KEY`, and the key itself at Exa. Only Percy held it |
| Open: renewal | from 2027-01-12, a weekly check that the sign-in still renews past its first 30 days |
| Open: drill | the rebuild drill on an isolated instance |

### 2026-12-13 — the first phase 2 run with the database steps on passed

At the operator's request, an agent started run `nm-1797172409` with `trigger-reboot.sh` at 14:32 UTC and watched it until phase 2 ended at 15:03. phase 2 ended with `Result=success` and `failed=0` on every host. The operator accepted the run on 2026-12-13, and the switch `db_switchover_phase2` stays `true`.

| Check | Result |
|---|---|
| driver verdicts | `proceed` at `pre`, `post-cordon` and `final` on both workers |
| MySQL | `mysql-move` moved the primary off each worker before its cordon: worker-node in 55 s, worker-node-2 in 53 s |
| Postgres | CNPG logged `SwitchingOver` after the cordon of worker-node-2, the worker that held the primary; no failover |
| stops | `node_maintenance_db_switchover_stop_active` 0, no `FAIL db` line |
| n8n | outcome A of the liveness runbook (`docs/runbooks/n8n-liveness-proof.md`, deleted 2026-12-24), on a second baseline. The drain of worker-node evicted the first baseline pod at 14:42:28, so the agent took the baseline again for its replacement at 14:45:41, before the Postgres switchover. Readiness probes failed from 14:49:42. The pod was not Ready from 14:49:52 to 14:49:57. It recovered with the same container and 0 restarts. The kubelet restart path stays unproven |

In all four takeovers so far, orchestrator wrote a recovery into `/api/audit-recovery` within 1 s of the takeover's start. The [node-maintenance README](../node-maintenance/README.md#planned-takeovers-in-orchestrators-recovery-list) says how to tell these records from a real failover.

| Recovery start (UTC) | Record | Takeover |
|---|---|---|
| 2026-12-11 23:37:23 | `DeadMaster` | run `proof-20261211`, worker-node |
| 2026-12-11 23:46:19 | `DeadMaster` | run `proof-20261211`, worker-node-2 |
| 2026-12-13 14:40:58 | `NoWriteableMasterStructureWarning` | run `nm-1797172409`, worker-node |
| 2026-12-13 14:48:39 | `DeadMaster` | run `nm-1797172409`, worker-node-2 |

### 2026-12-13 — ast-grep comes from PyPI; CI tool pins wait 3 days

On 2026-12-12 ast-grep re-tagged 0.51.4 and replaced its GitHub release zip, after Renovate PR #1760 had pinned the first zip's digest. After #1760 merged, `shell lint` failed its checksum on `main` and on every PR.

| Change | Why |
|---|---|
| CI installs `ast-grep-cli` from `.github/ci/ast-grep-requirements.txt` with `pip install --require-hashes` | PyPI never lets a published file be replaced, so a re-tag upstream cannot break the pin |
| Renovate's `minimumReleaseAge` is 3 days for every pin under `.github/` and in `.pre-commit-config.yaml` | upstream gets time to pull or re-tag a bad release before a PR pins it |
| the VictoriaMetrics group waits 3 days too | `VMUTILS_VERSION` in `validate.yaml` must move in the same PR as the images |

### 2026-12-12 — phase 2 can move the database primaries before each worker reboot

phase 2 can now call `db-switchover-phase2.sh` at three points per physical worker: `pre`, `post-cordon` and `final` ([README](../node-maintenance/README.md#database-steps-in-phase-2-db-switchover-phase2sh)). The branch merged with the switch `db_switchover_phase2` set to `false`. A separate one-line change turns it on for the first attended run, a manual run that the operator starts.

| Commit | Change |
|---|---|
| `a90cb8bf` | the driver `db-switchover-phase2.sh` and its offline test |
| `b8313ea6` | the phase 2 wiring behind the switch: the stop guard, one outcome per database worker, the `FAIL db` report lines, the outcome metric file and the summary lines |
| this entry's commit | the alerts `NodeMaintenanceDBSwitchoverStopped` (critical) and `NodeMaintenanceDBSwitchoverUnfinished` (warning), the bot prompt that reads the report first, and the docs |

With the switch off, the change does three things:

- the bot prompt reads the report before it reviews the alerts;
- phase 2 writes the outcome metric file with no series;
- phase 2 sets the run ID fact.

### 2026-12-12 — Executor MCP gateway in production

[Executor](https://executor.sh) `2.0.0-beta.84` runs in namespace `executor` as one MCP endpoint for Claude Code and Codex on the Mac, and later for Percy. The design is `docs/superpowers/specs/2026-12-11-executor-mcp-gateway-design.md`; the operating steps are `apps/executor/README.md`.

| Merge | What it shipped |
|---|---|
| `454a603f` (#1732), `1b6c105a` (#1733) | the design, and the owner's choice of no nightly backup |
| `4757ce87` (#1738) | namespace, ServiceAccount, NetworkPolicy with no ingress rule |
| `1143aea8` (#1739) | Secret, PVC, Deployment with the owner guard open, Service; owner setup by `curl` through a port-forward |
| `ff87aaf0` (#1740) | the owner guard on |
| `a6db083f` (#1741) | Ingress, Certificate, and the ingress and egress rules for Traefik, cloudflared and Uptime Kuma |
| `8d7bfbe8` (#1742), `f7dcb5e3` (#1743) | readiness sidecar CPU limit 500m (CPUThrottlingHigh at 50m); memory limit 4Gi |
| `11427b5d` (#1746) | the Exa app, `deploy-app.mjs`, `check-connection.mjs` with tests in CI, the drill overlay, the Renovate rule |
| `8bc909ca` (#1753) | resource governance; `secrets-restore.sh` creates the namespace before Flux bootstrap |

| Item | State |
|---|---|
| Outside Git | the Exa app shared with groups `owners` and `bots`; connections `mac` (owner) and `percy` (`PercyBot`, two Exa tools); the Workers VPC Service `executor`; Uptime Kuma monitor `Executor` |
| Checks passed | Claude Code and Codex call Exa through `mac`; both pass the approve and decline checks with `elicitation_mode=browser`; `check-connection.mjs` passes on `percy` |
| Not done | Percy's Worker; the rebuild drill on an isolated instance |

### 2026-12-11 — `db_switchover` role added

The role installs [`db-switchover.sh`](../node-maintenance/README.md#database-switchover-db-switchoversh) on the CP. The script can move the MySQL primary off a worker before a reboot and check that Postgres is ready. Nothing calls `mysql-move` automatically yet. The script needs `perl`, so `pacman_packages_base` now lists it.

### 2026-12-11 — no NIC link drops for nine days after a cable change

The likely cause of the drops since 28 November is one Ethernet cable. The test does not rule out a loose plug, because a cable change also reseats both ends.

| Date (UTC) | Change by the operator | CP `enp3s0` after it | worker-node `enp4s0` after it |
|---|---|---|---|
| 2026-11-27 | new cable and new switch port on the CP | drops on 28 and 29 November | no drops |
| 2026-11-29 about 13:25 | the CP and worker-node swap cables and switch ports | no drops | drops on 30 November, 1 and 2 December |
| 2026-12-02 18:22 | new cable on worker-node, same switch port | no drops | no drops |

The last row covers 2026-12-02 18:25 to 2026-12-11 17:58. In that time every CP sample of `node_network_carrier_changes_total` read 2. worker-node read 36 until the 2026-12-05 reboot reset it, and 2 afterwards.

- The CP's drops up to 22 November predate this cable. Their cause remains uncertain.
- The CP once had 57 quiet days between drops (18 September to 13 November), so nine days do not prove a fix.

### 2026-12-07 — Kubelet liveness checks now use n8n database readiness

A planned CNPG switchover of `main-postgres` at 15:12–15:13 UTC left n8n 3.4.5 Running but not Ready for 4 h. A manual `kubectl delete pod` fixed it.

| Step | Detail |
|---|---|
| Cause | n8n's DB monitor skips a failed health ping if no pooled connection is free ("not counted, no pooled connection free"), so it never rebuilds a pool whose 2 connections both hang (`db-connection-monitor.ts` lines 203–208 at tag `n8n@3.4.5`). `/healthz/readiness` returned 503 the whole time. Liveness was on `/healthz`, which never touches the DB, so the kubelet never restarted n8n |
| Change | `apps/n8n/deployment.yaml`: startup and liveness move to `/healthz/readiness`. Startup can take up to about 30 min; liveness counts only after it passes. If a migration takes longer, the startup probe restarts n8n mid-migration. Liveness restarts n8n after 20 consecutive failed samples, 30 s apart (about 10 min). This reverses the July choice (`4b9f5e6a`) to keep liveness off the DB; the operator chose the 10 min and 30 min values |
| Accepted cost | a Postgres outage or a fully busy pool that lasts about 10 min also restarts n8n, and running executions stop. If the HTTP server stops answering, the kubelet restarts it after about 10 min instead of 30 s |
| Pending | proof at the next planned switchover: `docs/runbooks/n8n-liveness-proof.md`, deleted 2026-12-24 when n8n was removed |

### 2026-12-07 — Renovate updates the vmutils checksum

`renovate.json` now reads the `VMUTILS_VERSION`/`VMUTILS_SHA256` pair through `github-release-attachments`, the datasource kubeconform already uses.

| Step | Detail |
|---|---|
| Incident | PR #1699 (VictoriaMetrics v1.157.0 to v1.158.0) failed `alert-rule-tests`. Renovate read `VMUTILS_VERSION` through the Docker datasource, which has no archive digest, so `VMUTILS_SHA256` kept the v1.157.0 value |
| Manual fix | `14f867ca` copied the digest from the release's `_checksums.txt` |
| Local proof | a Renovate 45.19.1 lookup, with all four pins set back to v1.157.0, returned v1.158.0 and digest `1da7a2f0…` on the `renovate/victoriametrics-components` branch |
| Hosted proof | Renovate PR #1844 (`b3a582b1`, v1.159.0) changed `VMUTILS_VERSION` and `VMUTILS_SHA256` together, and `ci-ok` passed (2026-12-21) |

### 2026-12-05 — The k3s v1.37.3 bump left the CI schema version and three docs behind

Renovate's `52ec5b4f` (2026-12-03) moved `k3s_version` to `v1.37.3+k3s1`. On 2026-12-05 all 4 nodes reported that version; which run installed it is not recorded here, because the drift-heal queues the rolling restart and that unit skips while `phase2-pending` exists, so the weekly reboot is not necessarily the one that did it. Renovate edits only the pin, so everything that tracks it by hand stayed at the old version:

| Change | Effect |
|---|---|
| `KUBERNETES_VERSION` in `validate.yaml`, and its default in `scripts/ci/helm-render-check.sh` | CI still targeted 1.37.2 when all 4 nodes reported 1.37.3. kubeconform picks its schemas by that version, and `helm template --kube-version` renders charts against it. The comment on the variable already required both to move with any k3s upgrade. `yannh/kubernetes-json-schema` publishes `v1.37.3-standalone-strict`, confirmed before the bump |
| ANALYSIS's cluster line, and the `SECRETS_ROTATION.md` header | said `v1.37.2+k3s1` and `v1.37.1+k3s1`. `267b0f19` is the precedent for moving that header's version without touching its `Last Updated` date |
| the three `INSTALL_K3S_VERSION` literals in `docs/setup/K3S_SETUP.md` | two patches behind at `v1.37.1+k3s1`. They are now the `<k3s_version>` placeholder, matching the `<node-token>` placeholder in the same command, so these three stop needing an edit per bump |

A stale schema version is the quiet half of this: CI can pass against the older schemas without revealing the drift. The loud half is a false rejection of a manifest or chart the live version accepts, which shows up as a failed job. Even a green run proves less than it looks, because kubeconform runs with `-ignore-missing-schemas`, which reports a resource whose schema is absent as skipped while the job still succeeds.

### 2026-12-04 — NAS shutdown panics if immich-vm has started since boot

Zettlab's 2026-12-04 email attributes the NAS's return after a shutdown to a kernel panic:

| Step | What happens |
|---|---|
| 1 | immich-vm starts and takes the iGPU (`0000:00:02.0`) from `i915` through `vfio-pci` |
| 2 | `weston`, which draws the front LCD for `zettos-lcd-display.service`, still holds a DRM framebuffer on that GPU. The unbind corrupts the kernel's framebuffer list |
| 3 | at a shutdown, systemd stops `weston`, which closes its DRM file. The kernel detects the list corruption in `drm_fb_release` and reports a BUG |
| 4 | ZettOS sets `kernel.panic_on_oops=1` and `kernel.panic=3`, so the BUG becomes a panic. The NAS reboots 3 s after the panic |

If immich-vm has started since the last boot, each of these shutdown methods ends in a panic and a boot, according to Zettlab:

- Shut Down in the web UI
- `systemctl poweroff`
- `systemctl halt`
- a short press of the power button, which starts the same systemd shutdown

| Source | Evidence |
|---|---|
| Zettlab, through Remote Assistance | the `weston` → `drm_fb_release` panic in the EFI pstore dumps of the 2026-12-02 attempts at 17:16, 17:27 and 17:31 UTC, and of several earlier reboots |
| Zettlab, in their lab | the same panic on a D6 Ultra |
| Zettlab | GPU passthrough for virtual machines is not yet an officially supported ZettOS feature |
| Zettlab | the NAS stayed off after the 17:34:53 UTC shutdown because immich-vm had not started during that boot |
| our read of the NAS, 2026-12-04 | `kernel.panic` 3 and `panic_on_oops` 1 |
| our read of the NAS, 2026-12-04 | `0000:00:02.0` on `vfio-pci` |
| our read of the NAS, 2026-12-04 | `weston.service`, `weston.socket` and `zettos-lcd-display.service` active and enabled |
| our read of the NAS, 2026-12-04 | 17 folders in `/var/lib/systemd/pstore/`. Their modification times run from 2026-11-21 16:30 to 2026-12-02 17:32 UTC. Only root can read the files, so we did not read the crash text |
| `last -x`, read 2026-12-04 | a clean `shutdown` record at 2026-12-02 17:34:53 |
| our read of the NAS, 2026-12-04 | one pstore folder with the modification time 2026-11-26 23:20 UTC |
| Zettlab's 2026-12-02 log read | the ZettOS 1.14.2 install at 2026-11-26 23:19 UTC |

The last two times are close, but that does not show what caused the pool outage.

| Decision or step | Detail |
|---|---|
| keep the LCD (operator, 2026-12-04) | Zettlab's workaround stops, disables and masks the three units, which leaves the front LCD blank |
| to move the NAS | shut it down, then unplug it as soon as its lights and fans go off. After `systemctl halt`, the operator saw the NAS power on 5–10 s after its lights went out |

Before a planned restart, flush the SSD cache. That reduces the unwritten data at risk if the NAS panics:

1. Stop `bcache-writeback-tune.timer` and `bcache-writeback-tune.service`.
2. Set `writeback_percent` to 0.
3. Wait until `state` is `clean`.
4. Shut down immich-vm as in the cold restart of the [VM lifecycle rules](../apps/immich/gpu-node/README.md#lifecycle-rules-from-live-incidents-july-2026): `virsh -c qemu:///system shutdown --mode acpi 0398541a-c088-48cd-b16a-4b45d31a92f3`. Then wait until `virsh -c qemu:///system domstate 0398541a-c088-48cd-b16a-4b45d31a92f3` reports `shut off`.
5. Restart the NAS immediately. The next scheduled `immich-vm-heal` run may start the VM again. Later writes can leave dirty data on the SSDs again.

### 2026-12-04 — CI lints the shell embedded in YAML

The `shellcheck` job read only `*.sh` and `*.bash` files and workflow `run:` blocks. Shell inside manifests and composite actions went unchecked. `scripts/ci/check-embedded-shell.sh` now extracts that shell and runs shellcheck on it in its own dialect, then runs the ast-grep rules in `scripts/ci/ast-grep/`.

| Source | Scripts on 2026-12-04 |
|---|---|
| `sh -c` and `bash -c` items in command/args lists | 36 |
| ConfigMap keys ending in `.sh` or `.bash` | 4 |
| composite action steps | 2 |

| Change | Detail |
|---|---|
| finding | one SC2010 (`ls \| grep`) in `pvc-backup-cronjob.yaml`. The listing only goes to the job log, so a directive with that reason disables it |
| ast-grep rule `and-or-elif` | fails `A && B \|\| C && D`, the rubric's `3f73ffd1` incident form, which shellcheck does not report. It also runs over every `*.sh` and `*.bash` file; it matches nothing in the repo today |
| shells the check cannot read | these fail the run: `sh` or `bash` with a c option after another program (`tini -- sh -c`), `sh -c` with no script, and args that start with `-c` under no command. The script header lists the limits |
| CI | ast-grep 0.51.3 from a pinned digest; Renovate tracks it like the other tools |
| pre-commit | an `embedded-shell` hook; it needs `ast-grep` on `PATH` |

### 2026-12-04 — CI pins shellcheck 0.12 and adds actionlint

The `shellcheck` job used the runner's own shellcheck, whose version changed with the runner image.

| Change | Detail |
|---|---|
| CI shellcheck | v0.12.0, installed from a pinned digest |
| CI actionlint | v1.7.12, from a pinned digest. It checks every workflow and runs the pinned shellcheck on each `run:` block |
| pre-commit | adds the actionlint hook; shellcheck-py moves to v0.11.0.1, its newest package |

shellcheck 0.12 adds SC2337: under `pipefail`, `A | grep -q X` can fail on a match. It found 11 cases:

| Fix | Cases |
|---|---|
| test a captured value with `grep -q X <<<"$out"` | 10 |
| the workflow version check uses an anchored Bash regex | 1 |

| Where | Cases | Proof |
|---|---|---|
| `ufw-heal-post-k3s.sh`, `firewall-preflight.sh` | 8 | the 47 heal-harness scenarios for both scripts give the same output as before |
| `ufw-heal-post-k3s.sh` | | no scenario reached the post-enable verify or a reload that exits 0 with a skip message. The new scenario `ufw-heal-post-k3s--phase-b-enable-recovers` reaches both |
| `ufw-heal-post-k3s.sh` | | the old script gives the same output on the new scenario |
| both firewall scripts | | inverting any of the 8 tests changes a scenario's output |
| `firewall-preflight.sh` | | the `ufw status` test keeps its exit-code check: `status_out=$(ufw status) && grep …` |
| `claude-telegram-build.yml` | 2 | restoring `echo "$INPUT" \| grep -qE …` makes actionlint fail. The version check now uses `[[ "$INPUT" =~ ^…$ ]]`, which also rejects a value with a second line |
| `test-get-url-retry.sh` | 1 | the test passes, and a wrong expected message makes it fail |

shellcheck 0.12 also flagged SC2115 (`rm -f "$STUBS"/*` with an unchecked variable) in `test-node-script-lib.sh`; it now uses `${STUBS:?}`.

Renovate now tracks the yq, kubeconform, shellcheck, actionlint and yamllint pins in `validate.yaml`, and the pre-commit hooks. For the four tools in the first lookup row, the regex manager reads the digest line below the version. The `github-release-attachments` datasource supplies the new digest. `ACTIONLINT_VERSION` keeps its `v`: without it, the digest lookup asked GitHub for tag `1.7.11` and got 404.

| Local Renovate lookup, each pin set one release back | Result |
|---|---|
| yq, kubeconform, shellcheck, actionlint | each proposed the next release, with the digest the GitHub API reports for that asset |
| actionlint in `validate.yaml` and pre-commit; yamllint in pip and pre-commit | each pair shares one branch |
| shellcheck-py | its tags have four numbers; without a regex versioning rule, Renovate found no update |

A local lookup does not write the file, so the first real Renovate PR is the first proof of the digest edit. kustomize stays untracked, because it must match kustomize-controller. `VMUTILS_SHA256` still needs a manual copy.

### 2026-12-04 — Six review-rubric rules become a CI check

A review of the qlty linter catalogue found six `.claude/review-invariants.md` rules that a script can check. `scripts/ci/check-manifest-conventions.sh` now checks them in the `manifest-conventions` job, which `ci-ok` requires, and in a pre-commit hook. The rubric drops the parts the check covers.

| Gate | Objects checked on 2026-12-04 |
|---|---|
| HelmRelease non-zero upgrade retries or `RetryOnFailure` | 12 |
| Deployment `revisionHistoryLimit: 2`; for the 4 Flux controllers, the check renders `clusters/flux-system` with kustomize and reads the patched value | 24 |
| Job TTL and Flux `force: enabled` | 8 |
| rate-limit Middleware `period` | 3 |
| no `commonLabels`, `namePrefix`, `nameSuffix` | 52 kustomizations |
| no upstream `job` or `metrics_path` matchers | 165 rule expressions and 244 dashboard query strings |

Every gate passed on `main`.

| Item | Detail |
|---|---|
| Guards | the script fails if a gate checks zero objects. For the HelmRelease, Deployment and Job gates, it also fails if the count differs from the number of `kind:` lines that `git grep` finds |
| Tests | offline tests in `scripts/ci/tests/` run before the check. They use stored copies of real files, some trimmed. Each of 53 mutants of the script made a test fail |
| yq | CI moves from v4.44.3 to v4.54.3, the version the mutants ran on |
| kustomize | a composite action, `.github/actions/install-kustomize`, installs the pinned binary for this job and for `kubeconform` |

### 2026-12-03 — Blocky answers LAN DNS on hostPort 53

#1667 (`2d5b5e47`) completes the change in the 2026-11-29 entry:

| Component | Before | After |
|---|---|---|
| LAN DNS on W1 and W2 | ServiceLB LoadBalancer (svclb pods) | `hostPort: 53` on the two Blocky pods |
| `blocky-dns` Service | LoadBalancer | ClusterIP |
| `blocky` namespace | Pod Security `restricted` | `privileged`; `blocky-restricted` enforces the restricted controls and allows only hostPort 53 |

Source address that Blocky logs for a LAN client, from the dual-stack lab:

| Path | Address in Blocky's log |
|---|---|
| IPv6 query through a svclb pod | the svclb pod's address |
| query to a hostPort pod | the client's own address |

Checks after the merge at 21:24:57Z:

| Check | Result |
|---|---|
| DNS probe of 192.168.1.129 (W1), UDP and TCP, every 2 s | fails for one probe cycle while the pods roll, then passes |
| DNS probe of 192.168.1.126 (W2) | fails for six consecutive probe cycles, then passes |
| DNS probe of 192.168.1.127 (CP fallback) | passes in every cycle |
| a lookup from the Mac to 192.168.1.129 | Blocky's query log holds the Mac's own LAN address |
| server dry-run of a Blocky pod with hostPort 54 | Kyverno denies the pod: "blocky-restricted: the only allowed hostPort is 53" |
| server dry-run of a Blocky pod with hostPort 53 | the API server admits the pod |
| CP drift-heal for the merge commit (21:30:27Z): "Install the fallback config" | reports `ok` |
| `blocky-fallback.service` start time after that drift-heal | stays 2026-11-29 17:29:59 |
| drift-heal tasks that report `changed` | only "Deploy ufw-heal-post-k3s.sh" on each node, because `2d5b5e47` edits a comment in that script |

Blocky can answer DNS on hostPort 53 before its HTTP readiness check passes. The W1 probe passes from 21:26:42Z onward. At 21:26:46Z, `kubectl` still reports `0/1 Running` for the new W1 pod.

Rollback: #1668 reverts `2d5b5e47` and adds `svccontroller.k3s.cattle.io/priorityclassname: homelab-standard` to the Service. If the Service lacks that annotation, the svclb pods get `system-node-critical`, and the scheduler can preempt both Blocky pods for them. If you need to roll back:

1. Check DNS over UDP and TCP on 192.168.1.127 before you merge #1668. If both workers stop answering during the rollout, LAN clients depend on that fallback.
2. After the rollback, K3s creates the Blocky svclb DaemonSet again. If `SKIP` omits the DaemonSet, the `cluster-roll.sh` preflight stops before the roll.
3. Add the DaemonSet's live name to `SKIP` in the dotfiles copy of `cluster-roll.sh`.
4. Refresh the `agents/` copy.
5. Confirm that `cluster-roll.sh --dry-run` reports zero orphans before the next roll.

### 2026-12-02 — Pin the VictoriaMetrics components to the CI rule-test tool

CI ran the alert rule tests with vmalert-tool v1.155.0 while the cluster ran v1.157.0. The VictoriaMetrics operator chose the component version, and nothing moved `VMUTILS_VERSION` in `validate.yaml`. Source for the cluster column: the creation times and images of the `vmalert-vmalert` ReplicaSets.

| Date | Event | vmalert in the cluster | CI |
|---|---|---|---|
| 2026-10-28 | operator chart 0.68.2 | v1.155.0 | none |
| 2026-11-19 | rule tests added (`34fa6e68`) | v1.155.0 | v1.155.0 |
| 2026-11-27 | operator chart 0.69.0 (`c7d7021e`) | v1.157.0 | v1.155.0 |

vmalert-tool embeds vmalert's rule engine and vmsingle's query engine, so both must match it.

| Part | Now |
|---|---|
| `vmsingle`, `vmalert`, `vmagent` CRs | pin `spec.image` at v1.157.0, the version the operator already ran |
| `VMUTILS_VERSION` | v1.157.0; the checksum matches the release's `_checksums.txt` |
| `scripts/ci/vm-version-check.sh` | fails `alert-rule-tests` if a CR tag differs from `VMUTILS_VERSION` |
| `scripts/ci/image-pin-audit.sh` | checks an operator CR `image` map as `repository:tag`, and a sha256 `digest` in it. It also checks image-volume `reference` values, resolves YAML aliases first, and fails a quoted `"null"` image as untagged |
| Renovate `helm-values` manager | reads the three CR tags |
| Renovate regex manager | reads `VMUTILS_VERSION` as `victoriametrics/vmalert` |
| Renovate package rule | groups all four in `renovate/victoriametrics-components`; allows only `vX.Y.Z` |
| Renovate `ignorePaths` | adds `monitoring/tests/**`, because `helm-values` read image strings in the rule-test fixtures |
| `AGENTS.md` | the chart-default image rule names this exception |

A local Renovate 45.12.1 lookup ran on a copy with all four pins at v1.156.0:

| Configuration | Proposed branches |
|---|---|
| with the package rule | one, `renovate/victoriametrics-components`, v1.157.0 for all four |
| without the package rule | three, one per image |

If `VMUTILS_VERSION` changes, CI requires the matching archive checksum, which Renovate cannot write. An operator chart bump no longer moves these images.

### 2026-12-02 — vmsingle memory alerts use RSS, and pair a high working set with memory stalls

`ContainerMemoryNearLimit` fired for `vmsingle`. Its working set was 86% of the 1500Mi limit, but the process was not short of memory. vmsingle memory-maps its data files, and the cgroup charges the mapped pages to the container. Clean mapped pages count in the working set, so it grows with the store. The kernel can reclaim those pages.

| Measurement, vmsingle on worker-node-2 | Value |
|---|---|
| Working set | 1290 MiB, 86% of the limit |
| Anonymous memory (`memory.stat`) | 752 MiB |
| Mapped file pages / dirty file pages (`memory.stat`) | 448 MiB / 56 KiB |
| `memory.events`: times at the limit / OOM kills | 253 / 0 |
| File refaults in 3 days | about 36 MiB |
| Daily peak of `container_memory_rss`, last 30 days | 662–844 MiB, no upward trend |
| Peak rate of `container_pressure_memory_waiting_seconds_total`, last 30 days | 0.003% |

The two working-set rules now skip `container="vmsingle"`. Three rules replace them, the way `AlloyMemoryNearLimit` already replaces them for alloy:

| Alert | Fires if | For | Severity |
|---|---|---|---|
| `VMSingleMemoryNearLimit` | RSS > 80% of the limit | 15m | warning |
| `VMSingleMemoryCritical` | RSS > 95% of the limit | 2m | critical |
| `VMSingleMemoryPressure` | working set > 95% of the limit and memory stall rate > 10% | 2m | critical |

`monitoring/tests/vmalert/container-memory-vmsingle.yaml` covers each rule, its `for` boundary and the exclusion.

### 2026-12-02 — `CPUThrottlingHigh` ignores near-idle containers

The alert `CPUThrottlingHigh` fired for the `redis-exporter` sidecar in `redis-replication-0`. The rule divides throttled CFS periods by the periods in which the container was runnable, so a near-idle container has a small denominator.

| Measurement, `redis-exporter` | Value |
|---|---|
| CPU use against the 300m limit | 0.5m |
| Runnable periods per 5 minutes | 13–20 |
| Ratio while the alert fired | 33% |
| Sample 5-minute window | 3 throttled of 13 runnable, 0.17 s throttled |

| Change | Reason |
|---|---|
| The rule also requires more than 100 runnable periods in the 5-minute window | it drops near-idle containers |
| `redis-exporter` CPU limit 300m → 500m | a 300m limit allows 30 ms of CPU per 100 ms period. A multi-threaded scrape burst can use more than that within one period |

Four 7-day queries cover the 28 days that end on 2026-12-02. Each asks whether the new expression matched at any 5-minute evaluation. The period counts come from separate queries: a 30-day minimum and maximum for `main-postgres`, and 7-day per-pod maxima for the others.

| Workload | Runnable periods per 5 minutes while above 25% | Matched in 28 days? |
|---|---|---|
| `main-postgres` | 886–3186 | yes |
| `uptime-kuma/setup` | 873 | yes |
| `redis-exporter` | 13–20 | no |
| `immich/heal` | 1–4 | no |
| `config-reloader` | 0–19 | no |

Trade-off: the guard measures activity, not harm. If a low-traffic container throttles on half of 40 runnable periods, it no longer alerts.

The CR change rolls the `redis-replication` StatefulSet, highest ordinal first. If the roles at rollout match those on 2026-12-02, the replica (`-1`) restarts before the master (`-0`). If the master stays down long enough for Sentinel to mark it down, Sentinel can promote the replica.

During the rollout of `0f4fe0bf` on 2026-12-02, `redis-replication-1` becomes master:

| Time (UTC) | Observed | Source |
|---|---|---|
| 19:22:36–19:23:41 | Redis rejects Immich write attempts: about 11,100 `READONLY You can't write against a read only replica` errors | `kubectl logs deploy/immich-server` |
| 19:23:41 and before | 3 `ECONNREFUSED` to `10.43.191.88:6379`, the ClusterIP of `redis-replication-master` | Immich logs, `kubectl get svc` |
| 19:23:42.999–19:23:44.011 | the sentinels mark the old master (`redis-replication-0`) objectively down, at quorum 2/2, then 3/2 | sentinel logs |
| 19:26:52–19:36:52 | no `READONLY` or `ECONNREFUSED` lines in Immich logs | `kubectl logs --since=10m` |
| 19:36 | the only endpoint of `redis-replication-master` is `redis-replication-1`, which has the label `redis-role=master` | pod label, Service endpoints |
| 19:35 | the `immich-server` pod is 129 minutes old and has 0 restarts | `kubectl get pods` |

### 2026-12-02 — NAS pool outage and SSD cache reattachment

| When | Observed | Source |
|---|---|---|
| 2026-11-26 23:20Z | immich-vm NotReady. Its disk is on Pool 1 | cluster monitoring |
| 2026-11-27 03:31Z | the nightly backup copy to the NAS fails | `backup-replication` Job |
| 2026-11-27 | Pool 1 shows "A filesystem error was detected. The storage pool is temporarily inaccessible." All six HDDs and both cache SSDs show Normal. The operator runs the UI repair three times and reboots after each attempt. Pool 1 stays inaccessible | operator, ZettOS UI |
| 2026-12-01 | Zettlab restores the pool through Remote Assistance, without a reboot. Their scrub of the ~335 GB filesystem finds no errors | Zettlab email |

| Cause, as Zettlab reported it | Detail |
|---|---|
| a cache SSD hung | the controller of Samsung 990 PRO `S7HDNS0YA10286R` stopped responding on 2026-11-26 and 2026-11-29. After a power cycle, it responded again. SMART was clean, with 0 media errors |
| a ZettOS storage-service defect | the service turned the SSD drop-out, the restarts and the cache removal into a pool outage, although the cache is a mirror of two SSDs. Zettlab says the fix comes in the next ZettOS release, and advises no cache until then |

| Change on 2026-12-02 | Where |
|---|---|
| both 990 PROs run firmware 8B2QJXD7 (was 5B2QJXD7). After the next reboot, `/sys/class/nvme/*/firmware_rev` showed it | the operator ran Samsung's `fumagician` from the official ISO on the NAS with sudo |
| a read-write SSD cache again: bcache writeback over an md RAID 1 of both 990 PROs. The operator chose this against Zettlab's advice | ZettOS UI, Storage → SSD cache |
| `writeback_percent` 10 → 1 and `writeback_rate_minimum` 8 → 8192 sectors/s. The dirty-data target drops from 93.1 GB to 9.3 GB, and the lowest requested flush rate rises from 4 KiB/s to 4 MiB/s | [`scripts/nas/bcache-writeback-tune/`](../scripts/nas/bcache-writeback-tune/README.md): a NAS timer that sets both values 2 minutes after boot and every 5 minutes. If you set `writeback_percent` by hand, stop the timer first, or it sets the value back |

| Learned | Detail |
|---|---|
| the cache removal on 2026-12-02 stalled at the defaults | the operator saw the UI stop at 14%. 1.1 GB was unwritten, and `writeback_rate_debug` showed a rate of 4.0k/sec against a 93.1 GB target: about 3 days for 1.1 GB. With `writeback_percent` at 0, the 1.1 GB flushed in 45 s, and ZettOS detached the cache 30 s later |
| the target is not a cap | if writes arrive faster than the flush, more than 9.3 GB can wait on the SSDs. If dirty data remains, bcache needs the cache to run the pool. If one SSD fails, the mirror still holds the data |
| adding a read-write cache starts a full sync of the new mirror | about 80 minutes at ~200 MB/s for 1 TB. A reboot resumes it from where it stopped |
| `fumagician` runs `unzip`, which ZettOS does not have | the first run logged `sh: 1: unzip: not found` and still exited 0. With a link `unzip` → `/usr/bin/busybox` early in `PATH`, the second run logged no error and the new firmware loaded |
| the NAS powers itself back on after a shutdown | `systemctl poweroff` and `systemctl halt` both ended in a boot. The ZettOS UI's shutdown sometimes does the same. The hardware watchdog's timeout (`zettlab_watchdog`) does not explain it: with the timeout raised to 300 s, the NAS still came back within 10 s. The cause is a kernel panic at shutdown: see [the 2026-12-04 NAS entry](#2026-12-04--nas-shutdown-panics-if-immich-vm-has-started-since-boot) |

After each ZettOS update, run the check in [`scripts/nas/bcache-writeback-tune/README.md`](../scripts/nas/bcache-writeback-tune/README.md). `nas_watch` cannot see the timer, because the probe does not log in.

### 2026-11-29 — MySQL failover: orchestrator back on the operator's account

From ps-operator 1.3.0 (merged 2026-10-29), MySQL lost its writable primary after a rolling reboot. The 2026-11-28 outage lasted about 18 hours. On 2026-11-29 the reboot for the UEFI dbx update reproduced it. The cause:

| Step | What happened |
|---|---|
| 1 | The CR set `orchestrator.serviceAccountName: main-mysql`. That account has no RoleBinding. The switch to async replication (`72002ebd`) added the override and copied the account from the group-replication setup |
| 2 | crVersion 1.3.0 adds a PreFailoverProcesses hook, `orc-handler failover`. It reads the PerconaServerMySQL CR first |
| 3 | The hook failed: `User "system:serviceaccount:databases:main-mysql" cannot get resource "perconaservermysqls"`. Orchestrator aborted the DeadMaster failover, and could not acknowledge it either, which needs `pods/exec` |
| 4 | The 1.3.0 orchestrator config sets `RecoveryPeriodBlockSeconds: 7200`. For 2 hours orchestrator refused each new recovery attempt on the cluster (`has recently experienced a failover … It will not be failed over again`) |
| 5 | The old primary came back `super_read_only=1`. Orchestrator 3.2.6-19 makes a read-only master writable only while a replica replicates (`go/inst/analysis_dao.go:550`). The replica's IO thread had stopped after 3 failed DNS lookups, so nothing recovered without help |

Evidence:
- `mysql_up` through HAProxy was 0 on the weekly reboot days 10-31, 11-07, 11-14, 11-21 and 11-28, and on 11-29. From 2026-08-31, where the 90-day query starts, to 10-30, MySQL was down only on the CP NIC flap days 09-12 and 09-17.
- Loki keeps 30 days. `sum by (pod) (count_over_time({namespace="databases", container="orchestrator"} |= "orc-handler" |= "forbidden" [1d]))` at a 1-day step from 2026-10-30 to 2026-11-29 returns matches on 12 of those days.

The fix removes the override, so the operator runs the orchestrator pods as `percona-server-mysql-operator-orchestrator`:

| Fact | Source |
|---|---|
| The account may `get` the CR, `get`/`list`/`patch` pods, `create` on `pods/exec` and `create` events | `kubectl auth can-i` as that account: yes for each. The RoleBinding of the same name binds it to the operator's Role |
| If backups are disabled, the hook logs `Backups are disabled, leaving the promotion to orchestrator`, exits 0 and lets orchestrator continue the promotion | `cmd/orc-handler/failover.go`, operator tag v1.3.0 |
| Kyverno `require-non-default-serviceaccount` admits the operator's account name and denies a missing one | server dry-run create of a renamed copy of the orchestrator StatefulSet |
| Orchestrator promotes a replica in each of three pod-delete drills | drills on 2026-11-29: the primary pod at 16:54 and at 16:58, both pods at 17:02. The first two promotions take about 10 s, the third 18 s |
| A rolling reboot fails MySQL over under the new account | the `orc-1` log of the phase1/phase2 run at 17:24–17:52Z: at 17:42:37 the hook prints `Backups are disabled, leaving the promotion to orchestrator`, and the same recovery prints `successfully promoted main-mysql-mysql-1` |
| The exporter reaches the primary endpoint at every recorded sample | `mysql_up{job="mysql-exporter"}` is 1 at every sample from 17:18Z to 18:58Z |
| Both instances report the same executed transaction set after the reboot | orchestrator's `/api/cluster` view: the two `gtid_executed` sets match |
| No orchestrator log line contains `forbidden` | the 18:58Z log check covers the preceding three hours on all three orchestrator pods |
| The operator accepts the 2026-11-29 run as meeting the closing conditions of both analysis-doc failover checks | the operator starts `node-maintenance-phase1` by hand on 2026-11-29. The operator approves closing both checks before the 2026-12-05 timer run |

### 2026-11-29 — archive EFI pstore dumps at boot on every node

`printk.always_kmsg_dump=Y` makes the kernel write its log to EFI NVRAM on an orderly shutdown too, not only on a crash. Nothing enabled `systemd-pstore.service` on the CP, W1 or W2, so nothing removed the entries. On 2026-11-28 the CP's NVRAM was full and `bootctl set-oneshot` failed with ENOSPC.

| Node | `dump-type` EFI variables on 2026-11-29 |
|---|---|
| CP | 45, after a manual archive on 2026-11-28 and two reboots |
| W1 | 142 |
| W2 | 165 |

`base_config` now enables `systemd-pstore.service` on every node. If dumps are still in NVRAM, it also starts the unit at once. The unit moves each dump to `/var/lib/systemd/pstore/<time>/` and deletes it from NVRAM. If that archive succeeds, `/sys/fs/pstore` is empty after that boot, so a crash check reads `/var/lib/systemd/pstore` instead.

### 2026-11-29 — gate the Blocky hostPort migration on policy readiness

Blocky's LAN DNS is moving from ServiceLB to the pods' `hostPort: 53`. Pod Security `restricted` and `baseline` forbid hostPort, so the `blocky` namespace has to move to `privileged`. These two merges first add the Kyverno policy that enforces the restricted controls there. The namespace, hostPort and Service change follows in a later merge.

| Merge | Change |
|---|---|
| 3a-1, #1627 (`8720206b`) | the Kyverno reports controller gets get, list and watch on `pods/ephemeralcontainers` (Helm value `reportsController.rbac.clusterRole.extraResources`). If the reports controller lacks that access, a policy that matches the subresource stays unready |
| 3a-2, #1628 (`a2310d1c`) | `blocky-restricted`: 16 validations that enforce the restricted controls for pods and ephemeral containers in `blocky`, with one exception for hostPort 53. `infrastructure-configs` health-checks its readiness, so `apps` waits for it |

The policy text comes from the dual-stack lab. The live lab check confirms that the cluster admits the Blocky pod and rejects a violation of each control. Offline, the Kyverno CLI gives these results against today's manifests:

| Result | Inputs |
|---|---|
| admitted | the base pod; the rendered Blocky Deployment as it is and with hostPort 53 |
| denied, each with its expected rule message | the lab's 69 denial fixtures; the Deployment with hostPort 54 |

Today the namespace still enforces `restricted`, so Pod Security rejects a non-compliant pod first.

### 2026-11-28 — rolling restart applies the bundled nft iptables; MySQL has no writable primary for about 18 hours

The node-maintenance drift-heal installs the settings from `79c78a9b` without restarting K3s. Between 22:56 and 23:05 UTC, a one-off script outside the repo restarts K3s on the control plane (CP), worker 1 (W1) and worker 2 (W2), one node at a time, and checks each node before the next:

| Check | Result |
|---|---|
| backend on CP, W1 and W2 | the bundled `xtables-nft-multi` with `IPTABLES_MODE=nft`, and 14 kube-proxy jumps in IPv4 and in IPv6 |
| ClusterIP probe on CP, W1 and W2 | rc 0 |
| CP heal watchdog | one run after the restart finishes successfully with an empty journal (healthy) |
| immich-vm | the script cannot reach it and skips it |

The first attempt stops before any restart. If `rolling-restart-k3s.yml` runs in check mode, the pause task at the end of each play prints `Pausing for 30 seconds` before the JSON callback's document. If a parser expects JSON at the start of stdout, that line prevents it from reading the document.

MySQL has no writable primary from 04:47 until about 23:07 UTC:

| Fact | Value |
|---|---|
| read-only state | both instances `super_read_only=1` |
| replication | mysql-1's configured source is mysql-0; its IO thread is stopped with `Unknown MySQL server host` |
| orchestrator audit | a `DeadMaster` recovery for mysql-0 starts at 04:47:11 UTC; the record has no end time and no successor |
| data | `gtid_executed` identical on both instances |
| fix | `SET GLOBAL super_read_only=0, read_only=0` on mysql-0, then `STOP REPLICA IO_THREAD; START REPLICA IO_THREAD` on mysql-1 |
| after the fix | orchestrator's replication analysis is empty; `PerconaServerMySQL` reports `ready`; a query through HAProxy returns mysql-0 with `read_only=0` |

On 2026-09-12, both instances also remain read-only after an unfinished failover. In that incident, each instance is a replica of the other.

### 2026-11-28 — bundled nft iptables on every node; the CP heal checks the route first

| Change | Where |
|---|---|
| the CP now runs K3s with its bundled iptables (`prefer-bundled-bin`). The workers already use them | `group_vars/all.yml` |
| K3s gets `IPTABLES_MODE=nft`, so the bundled `iptables-detect.sh` does not select legacy mode if legacy rules exist | `k3s_config`, drop-in `20-iptables-mode.conf` |
| the CP heal restarts K3s only if `ip` lists an IPv4 default route. It checks right after the confirmed wedge and again before the state write | `clusterip-heal-cp.sh` |
| the route check reads `LAN_IFACE`, which Ansible writes to `/etc/default/clusterip-heal-cp`. If the file is absent, a route on any interface counts | `clusterip_heal_cp` |
| before each restart, the CP heal saves the K3s journal and the four `-save` listings under `/var/log/node-maintenance/clusterip-heal-cp/`, group `adm`. Pruning keeps the new set and the 4 newest others. If pruning reaches its 5 s budget, a later run retries the rest | `clusterip-heal-cp.sh` |
| if an evidence save fails, the heal still restarts K3s | `clusterip-heal-cp.sh` |
| the heal unit's timeout goes from 5 to 6 minutes | `clusterip-heal-cp-watchdog.service` |
| the heal takes up to 335 s plus one directory scan, including per-entry checks. Each route read and evidence save has a 7 s limit. If pruning reaches 5 s, it starts no further removal | `clusterip-heal-cp.sh` |

If the CP has no IPv4 default route, K3s exits at start: on 2026-11-27, after a carrier loss, flannel logged `unable to find default route`.

- The drift-heal writes the settings and never restarts K3s. K3s applies them at its next start.
- The heal harness gains 27 scenarios for the route check and the evidence.

### 2026-11-28 — alert on a flapping NIC link

If a physical NIC (`en*`, `eth*`) has more than 4 carrier changes in 10 minutes, `NodeNetworkLinkFlapping` fires at warning severity.

The table shows the results of a backtest over the 90 days that vmsingle keeps, at a 5-minute step:

| Expression | Matched samples |
|---|---|
| more than 2 changes | only CP `enp3s0`: 2026-09-12, 09-17, 11-08, 11-14, 11-17, 11-21/22 and 11-27, up to 248 changes in 10 minutes. The 11-08 sample (4 changes) is 12 minutes after a boot |
| more than 2 changes, and the node up for 15 minutes | excludes every 11-14 sample and 3 of the 4 11-27 samples |
| more than 4 changes (chosen) | every sample of the first row except 11-08 |

The rule uses `> 4` to exclude routine boot counts of 1 or 2 and the 4-change sample on 2026-11-08. After the CP link flaps in the table, the operator replaced the CP cable and switch port on 2026-11-27.

### 2026-11-25 — node-maintenance-sync: longer waits between `git fetch` tries

The CP sync alerted with exit 128 because GitHub refused the deploy key for a short time:

| When (UTC) | Evidence |
|---|---|
| Nov 24 21:00, 23:00, 23:30 | in each run the first fetch gets `Permission denied (publickey)`; the second, after the 5 s wait, succeeds (journal of each run) |
| Nov 25 00:30:42–00:30:58 | all 3 fetches get the same refusal; the run exits 128 and alerts |
| Nov 25 00:40 | the next run fetches with the same key |
| Nov 24–25 | the githubstatus.com incidents API lists only Copilot incidents created in this window |

`lib/sync-from-git.sh` now makes 4 fetch attempts, with waits of 5 s, 30 s and 60 s. If all 4 fail, the run still exits 128 and alerts. The sync failures of Nov 14 and Nov 22 were DNS outages on the CP, a different cause.

### 2026-11-24 — the CP ClusterIP heal waits for a ufw-heal resync before it restarts K3s

In the dual-stack lab's Task 12 flush run 1 (2026-11-23), the CP ClusterIP heal restarted K3s shortly after ufw-heal's phase H had requested a kube-proxy full sync:

| Time after the flush | Event |
|---|---|
| +39 s | phase H deletes the canaries |
| +59 s | the lab sampler (about every 5.4 s) first shows every jump present |
| +59.04 s | the CP heal logs a confirmed wedge |
| +60.1 s | the CP heal logs `restarting k3s` |
| +61.5 s | phase H first logs every jump present |

Whether the sync was still running at +60.1 s is unknown.

| Timing input | Value |
|---|---|
| kube-proxy's check for its deleted mangle canary | once per `iptables.syncPeriod`: 30 s on the production CP (`configz`) |
| its wait for the nat and filter canaries to disappear | up to 5 s |
| one sync on the CP | 0.48 s at p99 over 7 days |
| the two lab flush runs: time from the canary delete to the first sample showing every jump | ≤5 s and 15-20 s |

An immediate second probe can finish before kube-proxy restores connectivity. The heal's target stamp age of 40 s is the operator's allowance over these inputs, not a bound.

| Change | Where |
|---|---|
| at each canary delete, phase H writes the time to `/run/ufw-heal-kube-proxy-resync` before it waits: under a lock (`flock -w 2` on `/run/ufw-heal-kube-proxy-resync.lock`) it writes a `mktemp` file and renames it into place with `mv -fT`. The lock keeps two overlapping runs from replacing a newer stamp with an older one. If the lock stays busy for 2 s, the run logs it and keeps the previous stamp. Phase H creates the lock file with mode 0600, so no other account can open it to hold the lock | `ufw-heal-post-k3s.sh` |
| after a confirmed wedge, and after the cap and cooldown checks, the heal reads the stamp. If the stamp is at most 90 s old, the heal waits for it to reach 40 s. After each wait it reads the stamp again, so a newer canary delete extends the wait. The wait ends when the newest stamp is 40 s old or after 75 s in total | `clusterip-heal-cp.sh` |
| if the waits succeed, the heal probes once more. If that probe returns 0, the run ends healthy: no restart, and the saved restart count unchanged. If it returns anything else, the heal continues to its usual state write in the same timer run, and restarts K3s only if the save succeeds. If a wait fails, the heal skips the second probe and goes to the state write | `clusterip-heal-cp.sh` |

| Trade-off | Effect |
|---|---|
| if ufw-heal's repair failed | the heal attempts the restart in the same timer run, if it can first save the restart count: up to 75 s later than before, plus the second probe's time |
| if the heal confirms a wedge between the flush and phase H's first canary delete (2026-11-23: about +27 s to +39 s) | this run has written no stamp yet; if no earlier stamp is still fresh, the heal restarts K3s as before |
| if connectivity is intermittent and one sample of the second probe connects | the run ends healthy; if the wedge returns, the next chance to restart is the next timer run, about 3 min later |

Lab test, 2026-11-27:

| Setup | Value |
|---|---|
| node | a single-node lab CP, K3s v1.37.2+k3s1 |
| kube-proxy | `iptables.syncPeriod` 30s, `minSyncPeriod` 1s (the lab CP's `configz`; the 2026-11-24 reading from the production CP's `configz` shows the same values) |
| trigger | a watcher starts the CP heal when phase H logs its first IPv4 canary deletion |
| times | seconds after the run disables UFW and starts `ufw-heal-post-k3s.sh` by hand |
| scripts | runs 1-3: both scripts byte-identical to this commit; control: the same `ufw-heal-post-k3s.sh` and the previous `clusterip-heal-cp.sh` |

| Run | IPv4 `KUBE-SERVICES` jumps present | First probe | Outcome |
|---|---|---|---|
| 1 | +65.9 s | wedge at +59.6 s | waits 20 s; healthy on the second probe at +85.3 s; no restart |
| 2 | +64.9 s | wedge at +62.1 s | waits 19 s; healthy at +86.8 s; no restart |
| 3 | +62.1 s | wedge at +62.3 s | waits 18 s; healthy at +86.0 s; no restart |
| control | +62.8 s | wedge at +63.8 s | `restarting k3s` at +63.9 s |

| Script | Heal-harness scenarios | Mutants |
|---|---|---|
| `ufw-heal-post-k3s.sh` | 9 phase H scenarios added or changed | the scenarios detect all 13 |
| `clusterip-heal-cp.sh` | 34 new CP scenarios | the scenarios detect all 41 |

| Rejected | Reason |
|---|---|
| skip the restart on a fresh stamp, without a second probe | if the repair fails, the restart waits a whole timer run |
| a second probe at once | it can finish before kube-proxy restores connectivity |

### 2026-11-23 — ufw-heal: no second reload after a good one; kube-proxy resyncs after a flush-all

The dual-stack lab's Task 11 cold boots of the CP lost the IPv4 `nat` `KUBE-SERVICES` jumps in 3 of 12 boots:

| Step | Evidence |
|---|---|
| `ufw-heal-post-k3s.sh` phase E reloads UFW a second time after phase B's reload succeeded. About 160 s after boot the reload fails ("problem running ip6tables") and UFW goes inactive | the boot unit's journal |
| `ufw-heal-watchdog.service` finds UFW inactive and recovers it with `ufw-init flush-all`, then enable | the watchdog unit's journal |
| `flush_builtins` flushes the IPv4 `nat` built-in chains and deletes every `filter` user chain in both families. kube-proxy re-adds jumps from built-in chains only in a full sync. The flush keeps its mangle `KUBE-PROXY-CANARY`, so kube-proxy does not notice it | kube-proxy v1.37.2 source; a lab probe: the jumps stayed absent 90 s, then came back 10 s after the probe deleted the canary |

| Change | Effect |
|---|---|
| phase E reloads only if every phase B attempt failed | removes the racing second reload |
| new phase H: if recovery runs `flush-all`, phase H polls for up to 75 s every jump a kube-proxy full sync adds from a built-in chain, 14 per family. If a read confirms a missing jump and more than 10 s remain both in the 75 s and before the script deadline, phase H can delete that family's mangle canary up to three times, with at least 15 s between deletes for that family | deleting the canary requests a kube-proxy full sync; a later read checks whether the jumps returned |
| phases B and E first wait up to 30 s for kube-proxy's IPv4 canary | a reload is less likely to overlap kube-proxy's start |
| the script limits each wait, `ufw status` read and `iptables` call to a work budget 15 s short of the unit's timeout, and sets that 15 s aside to report a failure | `ufw reload` and `ufw enable` have no timeout of their own, so systemd can still stop a slow run |
| if phase G or H fails, one Telegram alert lists each failed phase and its reason | one message per run, not one per failure |

kube-proxy's startup log on the production nodes, whose `node-ip` is IPv4 only:

| Node | Log line |
|---|---|
| `gmk-k3s-control-plane`, `worker-node`, `worker-node-2` | `running in dual-stack mode`, so phase H should check IPv6 there too |
| `immich-vm` | not read: the SSH connection from the Mac timed out during the 2026-11-23 check |

A read-only root check on 2026-11-24 loaded this script's functions on three live nodes and printed what phase H reads there:

| Node | iptables binary K3s uses | IPv6 markers | Canary read, both families | 14 jumps per family |
|---|---|---|---|---|
| `gmk-k3s-control-plane` | host `xtables-nft-multi` v1.8.13 (nf_tables) | present | exit 0 | all present |
| `worker-node` | bundled `bin/aux/xtables-nft-multi` v1.8.11 (nf_tables) | present | exit 0 | all present |
| `worker-node-2` | bundled `bin/aux/xtables-nft-multi` v1.8.11 (nf_tables) | present | exit 0 | all present |

Lab re-spike (Task 12), on dual-stack lab VMs with K3s's bundled nft iptables:

| Check | Result |
|---|---|
| 12 cold boots of the CP | every boot keeps all ten checked jumps. In every heal run, phase E skips after a successful phase B |
| a UFW `flush-all` (the manual run) | phase H, which then checked three jumps per family (`nat` `PREROUTING` and `OUTPUT`, `filter` `FORWARD` to `KUBE-FORWARD`), logs all three missing in IPv4 and the `FORWARD` jump missing in IPv6, and deletes both canaries at +43.6 s; it logs all of them present at +49.3 s. The lab sampler, reading ten jumps every 5 s, sees them back by its +49 s sample. The K3s PID stays the same |

The heal harness gains:

- 32 new ufw-heal scenarios for phases E, G and H, 37 in total;
- a model of kube-proxy's rules, per family and per jump;
- a fake `/proc/uptime` for the script's time budget.

### 2026-11-23 — Blocky loads its lists in the background (`loading.strategy: fast`)

| Observation | Source |
|---|---|
| If Blocky uses the default blocking strategy, it answers DNS only after its lists load: 130 s for 2,259,968 entries | lab, `v0.37.0`, Blocky's import log |
| Blocky imports the 2,010,239 entries in `tif.txt` in about 112 s in each run | Blocky's import log |
| If 30 consecutive startup probes fail (`apps/blocky/deployment.yaml`: the 30th probe is due about 150 s after container start), the kubelet restarts the container. Blocky then loads the lists again | lab events "Container blocky failed startup probe, will be restarted" |
| In lab boot 11 of the dual-stack Task 12 re-spike, Blocky's container restarts twice. The probes recover 446 s after boot, against 64–85 s in the other eleven boots | lab boot evidence |

The fix: `blocking.loading.strategy: fast` in `apps/blocky/config.yml`. Blocky can answer DNS before its lists finish loading, and starts blocking when they do.

Lab measurement on `v0.37.0`. Each run starts with one deliberate container stop. Another host sends a DNS lookup every 2 s:

| Config | Last container start to Ready | No DNS, from the container stop | First DNS answer to first blocked answer |
|---|---|---|---|
| blocking start (before) | 130 s | 130 s | 0 s |
| `downloads.cachePath` on an `emptyDir` | 152 s, after one startup-probe kill | 325 s | 0 s |
| `strategy: fast` (now) | 13 s | about 15 s | about 130 s |

Blocky `v0.37.0` accepts `cachePath`, but in the lab it does not shorten the start: 152 s from the last container start to Ready.

Trade-offs of `fast`:

| Case | Effect |
|---|---|
| any pod start | the pod answers unfiltered until its lists load: about 130 s in the lab |
| a rollout (`maxSurge: 0`, `maxUnavailable: 1`) | if the first replacement reports Ready before its lists load, the Deployment can remove the remaining filtering pod. The lab covers only a container restart. Rollout overlap remains unverified |
| a drain | if a drain evicts one of two filtering replicas, the other keeps filtering. The PDB (`minAvailable: 1`) counts a Ready pod. If an eviction then targets the remaining filtering pod while its replacement peer is Ready but still loading, the PDB allows it, and no filtering endpoint is left |
| if the first list load fails | Blocky keeps answering unfiltered until a load succeeds. The lab does not measure the retry timing |

### 2026-11-19 — Cloudflare tunnel alert, Immich metrics and martian logging

| Problem | Cause | Fix |
|---|---|---|
| `CloudflareTunnelPodNotRunning` (critical) fired every hour from 00:08Z | the rule matched `pod=~"cloudflared.*"`, so each finished `cloudflared-route-sync` Job pod (phase Succeeded) matched it | the rule excludes `cloudflared-route-sync-.*` (PR #1551, `d91e96a3`). A local vmalert-tool test passed with the exclusion and failed without it. The PR does not include the test |
| `ScrapeTargetDown` for immich-server 8081 and 8082 from 00:11Z, after Renovate's v3.4.2 update | v3.4.2 binds the metrics exporter to `IMMICH_HOST`, default `::`. The OTel exporter omits brackets around `::` in its base URL (immich-app/immich#33466). Each request through a port-forward returned HTTP 400 | `IMMICH_HOST=0.0.0.0` on immich-server (PR #1552, `7e3aef21`). The pod network is IPv4-only. After the rollout, `up{namespace="immich"}` is 1 on both ports |
| `net.ipv4.conf.all.log_martians` was 0 on the CP, worker-node-2 and immich-vm, although the hardening role sets 1 | each ufw start or reload applies `/etc/ufw/sysctl.conf`, whose package default sets `log_martians=0`. The later of k3s start and the last ufw reload decided the live value | the firewall role sets that file to 1 and checks the live values every run (PR #1553, `4d5e2e76`) |

Readings of `net.ipv4.conf.*.log_martians`, and the 12:40Z drift-heal run that applied PR #1553:

| Node | Earlier on 2026-11-19 (`all`, `default`, LAN interface) | `/etc/ufw/sysctl.conf` task | Live-value task |
|---|---|---|---|
| CP | 0, 0, 0 | changed | changed |
| worker-node | 1, 1, 1 | changed | ok, values already 1 |
| worker-node-2 | 0, 0, 1 | changed | changed |
| immich-vm | 0, 0, 1 | changed | changed |

If either `all` or the receiving interface has `log_martians=1`, the kernel logs martians. Kernel journal lines that match `martian destination 0.0.0.0`:

| Period | CP | worker-node-2 | immich-vm |
|---|---|---|---|
| journal starts | 2026-11-06 | 2026-11-05 | 2026-10-21 |
| before 2026-11-14 | 0 | 0 | 0 |
| 2026-11-14, the day of the eero swap | 0 | 25 | 0 |
| 2026-11-15 | 0 | 166 | 0 |
| 2026-11-16 | 0 | 63 | 0 |
| 2026-11-17 | 0 | 61 | 13 |
| 2026-11-18 | 0 | 58 | 58 |
| 2026-11-18 13:00Z to 2026-11-19 13:00Z | 0 | 110 | 110 |

worker-node-2 and immich-vm recorded the same single source address.

### 2026-11-18 — cloudflared route sync, step 1 of 6: a read-only CronJob

The cloudflared init container sends the tunnel's routes to Cloudflare at startup. If the API is unavailable or rejects the token, cloudflared cannot start. The migration moves that write into an hourly CronJob and runs cloudflared from a token file. This first step only reads.

| Part | What it does |
|---|---|
| `cloudflared-route-sync` CronJob (`infrastructure/configs/cloudflare/route-sync/`) | hourly at :07 UTC: reads the stored tunnel config, compares it with the new `tunnel-config.json` key in Secret `cloudflared-config`, and logs `in sync` or the differing field paths. It writes only if `SYNC_WRITE` is `"true"`, which this step does not set |
| `tunnel-config.json` | the init container's own payload, captured with a stub `curl`, so the two match by construction: 10 rules, 9 with a hostname, `warp-routing` on |
| `cloudflared-route-sync-egress` NetworkPolicy | DNS to `kube-system`; TCP 443 outside RFC 1918 |
| alerts | `CloudflareRouteSyncNoRecentSuccess`, `CloudflareRouteSyncNeverSucceeded`, `CloudflareRouteSyncMetricMissing` (VictoriaMetrics); `CloudflareRoutesRewritten` (Loki ruler) |
| CI | `node-script-tests` runs the script's unit tests |

Keep routes unchanged until step 5 passes. The init container stays the only writer until step 2 removes it.

### 2026-11-17 — the CP watches the NAS hardening

ZettOS installs firmware updates by itself, and an update can undo the SSH, firewall and IPv6 changes below. The role
`nas_watch` (PR #1539) runs `nas-hardening-probe` on the CP every 5 minutes. The probe needs no NAS login.

| Alert | Fires if | Waits |
|---|---|---|
| `NASSSHPasswordLogin` | `nas_ssh_keys_only` is 0: the NAS SSH method list is anything other than `publickey` alone, or the probe logs in without a key | 10 minutes |
| `NASFirewallPortOpen` | `nas_port_open` is 1: the CP can connect to the port its `port` label names. The probe tests 4150, 4151, 5432 and 111 | 10 minutes |
| `NASIPv6On` | `nas_ipv6_on` is 1: the NAS answers a ping over IPv6 | 10 minutes |
| `NASSSHUnreachable` | `nas_ssh_reachable` is 0: NAS SSH gives no answer. The wait is longer than a NAS reboot | 20 minutes |
| `NASProbeMissing` | the probe metrics are absent | 15 minutes |
| `NodeHealWatchdogStale` | `nas_hardening.prom` is more than 900 seconds old | 10 minutes more |

| Limit | Detail |
|---|---|
| the SSH allow list | the CP is on the list, so the probe cannot see whether the NAS drops other sources |
| IPv6 | if the NAS ignores pings, the probe cannot see it over IPv6. The readings on 2026-11-17 show `net.ipv6.icmp.echo_ignore_all=0` and `echo_ignore_multicast=0`. The probe watches the LAN2 MAC only |
| no automatic repair | root on the NAS needs the operator's sudo password. The alerts name the fix |

### 2026-11-17 — NAS SSH: keys only, and an allow list of five addresses

Before this change, the SSH server (sshd) on the NAS accepted passwords. Every device on the LAN could also open an SSH connection to it.

| Change | Where |
|---|---|
| sshd refuses passwords. `/etc/ssh/sshd_config.d/05-keys-only.conf` sets `PasswordAuthentication no` and `KbdInteractiveAuthentication no` | NAS; the operator created the file with sudo |
| the ZettOS firewall accepts new SSH connections (TCP 56634) on LAN2 from five addresses and drops the rest. The five: the Mac, wired (`.39`) and Wi-Fi (`.42`), both reserved in the eero; and the nodes `.127`, `.129` and `.126` | ZettOS UI, Security → Firewall |

The three nodes are on the list because of the `immich-vm-heal` CronJob. Its pod connects to the NAS over SSH every 5 minutes. The NAS sees that connection come from the address of the node the pod runs on.

| Check | Result |
|---|---|
| `ssh -o BatchMode=yes -o PreferredAuthentications=none -o PubkeyAuthentication=no -o IdentityAgent=none zl-nas true` (a login with no key) | `Permission denied (publickey)` |
| port 56634 from the Mac's two addresses and from the three nodes | open (21:20 UTC) |
| `sudo iptables -S ZETTLAB_INPUT` | `RETURN` for the five addresses, then `DROP` for TCP 56634 |
| `immich-vm-heal` | `RESULT=OK` at 21:25, from worker-node-2 |

| Learned | Detail |
|---|---|
| the ZettOS UI says "Rules earlier in the list have higher priority" | the new Deny rule first sat above the allow rules. From 21:16 to 21:20, new SSH connections from the Mac and all three nodes timed out |
| that outage failed one heal job | the 21:20 run logged `RESULT=FAIL reason=ssh_unreachable` |
| the UI's "Deny" writes `DROP` | a blocked client gets no reply and times out |
| the firewall has no rule for ports 80 and 443 | if the firewall blocks SSH, fix the rules in the web UI |
| a probe from immich-vm says nothing about the firewall | immich-vm uses a macvtap link (libvirt `direct`), and a macvtap guest cannot reach its own host (Red Hat's RHEL 6 virtualization guide, section B.9). On 2026-11-17 it got no connection to the NAS on 443, 50555 or 56634, while the Mac reached 443 and 50555 |
| no test from an address outside the allow list | every machine available for a test is on the list. Only the rule listing proves the `DROP` |
| ZettOS did not create `05-keys-only.conf` | a firmware update can remove it. If SSH offers a password for 10 minutes, `NASSSHPasswordLogin` fires |

### 2026-11-17 — NAS: the ZettOS firewall closes four ports, and IPv6 is off

Before this, every device on the LAN could reach every NAS port, over IPv4 and over link-local IPv6. One of them was nsqd's HTTP API on 4151, which needs no login.

| Change | Where |
|---|---|
| the ZettOS firewall drops TCP 4150 and 4151 (nsqd), 5432 (Postgres) and 111 (rpcbind), and UDP 111, on LAN2. Its default stays "Allow access" | ZettOS UI, Security → Firewall |
| IPv6 off on LAN2 (`enp90s0`). ZettOS saves it as the NetworkManager connection `LAN2-enp90s0`, which outranks `Wired connection 2` at boot (priority 0 against -999) | ZettOS UI, Network |
| both settings survived a NAS reboot. The heal job started immich-vm again after the reboot | checked 2026-11-17 18:00 |

| Learned | Detail |
|---|---|
| the ZettOS firewall writes IPv4 rules only | the closed ports stayed open over link-local IPv6 until IPv6 went off |
| ZettOS refuses a firewall config that would block the current client from port 80 | the UI shows only "System Error". The `zettos-system-settings` journal says "operation cancelled" and names the port |
| a rule takes one protocol | TCP and UDP for one port need two rules |
| LAN1 (`enp89s0`) keeps IPv6 `auto` | the UI cannot change a port with no cable. It matters only if a cable goes in |
| UDP 111 | a probe got no reply. The rule listing (`sudo iptables -S ZETTLAB_INPUT`, 21:20) shows a `DROP` for it |

### 2026-11-15 — IPv6 on at the eero; only the CP's Blocky fallback answers over IPv6

The operator turned IPv6 on at the eero after a planned window ([ipv6-enablement](runbooks/ipv6-enablement.md)) and kept it.

| Change | Where |
|---|---|
| no public IPv6 address on any node and no IPv6 default route; the CP holds only `<private range>::53` | hardening drop-in `50-ipv6.conf` (#1515) |
| UFW must filter IPv6; a rule with no source is refused; the CP allows DNS from `fc00::/7` | firewall role (#1515) |
| the Blocky fallback listens on the CP's private `::53` address too (`freeBind`); the probe checks it and reads the routers' DNS announcements | role `blocky_fallback`, 3 new alerts (#1515) |
| the fallback's lookups go to Loki, kept 7 days | csv query log, Alloy file source, Loki `retention_stream` (#1516) |
| the eero's IPv6 DNS primary is the CP's private `::53` address | eero app |
| the NAS keeps link-local IPv6 only | `nmcli`, by hand |
| a MAC-derived IPv6 entry leaves the public CoreDNS hosts list | #1519 |

| Learned | Detail |
|---|---|
| eero, both IPv6 DNS fields empty | it announces Google's two servers, so IPv6 lookups skip Blocky |
| eero IPv6 firewall rule | it covers one port on one IPv6 address of a device |
| outside IPv6 test | the phone's mobile network has no IPv6; use an online IPv6 port checker |
| Blocky v0.36, csv log folder missing | it logs every query to the journal |
| Loki restart after the Alloy roll | about 530k pod-log entries were refused for about 10 minutes |

### 2026-11-15 — Blocky DNS fallback on the CP, outside Kubernetes

The eero gateway hands out exactly two IPv4 DNS servers, .129 and .126. Both lead to the cluster's Blocky: one Deployment behind k3s servicelb, so a fault in that path leaves the house without DNS. New role `blocky_fallback` runs the same Blocky version on the CP under systemd, on 192.168.1.127. The operator moved the eero's secondary DNS from .126 to .127 the same day, so LAN DNS survives a fault in the cluster's path. A Mac DHCP lease at 13:39 listed .129 and .127. Lookups that reach the fallback are filtered like the cluster's. The fallback keeps no query log, so they do not appear in the per-device logs; the operator accepts this.

| Spike, 2026-11-10 (Blocky v0.36.0, derived config) | Result |
|---|---|
| answers vs the cluster | identical: trackers 0.0.0.0; referral hosts, TikTok uploader, `h0melab.work`, App Store Connect, GitHub resolve |
| start without Redis, Postgres or cluster DNS | healthy in ~12 s, ~90 MB RSS |
| `queryLog` removed | v0.36 then logs every query to the console; the role sets `type: none` |
| list CDN down at restart | `downloads.cachePath` loaded all 241,481 entries from disk |
| `blocky validate` | rc=0 for the derived config, rc=1 for a broken one |

| Rejected | Why |
|---|---|
| HaGeZi public DNS as the secondary | it does not answer `h0melab.work` or `home.h0melab.work` |
| floating IP across nodes | DNS still runs in Kubernetes |
| Blocky on the NAS | not managed by Ansible or git |

### 2026-11-14 — LAN: the eero replaces the ISP router; every node gets a static IPv4 address

| Fact | Evidence |
|---|---|
| The eero is the gateway at 192.168.1.1 and provides Blocky (.129, .126) as DNS | the runbook's stage 2 results; `ipconfig getpacket` on the Mac |
| The eero's leases last 4 hours (option 51 = 14400 s) | each node's renewed lease |
| The ZTE's leases have no expiry (option 51 = 0xffffffff) | the nodes' old ZTE leases |
| The three recorded switches from DHCP to static through `networkctl reload` show no lost ping | immich-vm: 0 of 4081 pings lost at 0.2 s intervals; CP and worker-node: no loss at the switch |

| Change | Why |
|---|---|
| the hardening role writes the primary NIC's `.network` file from `static_ipv4` in host_vars, after it checks that the NIC already holds that address and gateway (`4535b750`) | a DHCP node has no lease left if the router stays unreachable for more than 4 hours |
| immich-vm (`4535b750`), then the CP (`de0b92a1`), then worker-node (`5a87b0ba`), one per merge | the drift-heal play runs on every host at once |

### 2026-11-14 — node-maintenance: rebuild the mirrorlist before each upgrade; NodeKernelSkew

| Fact | Evidence |
|---|---|
| The 04:30 run upgrades worker-node without an error but leaves it on linux-lts 6.18.62-1. The other nodes get 6.18.63-2 | worker-node `/var/log/pacman.log`; `pacman -Q linux-lts` on each node |
| worker-node's first mirror, `lon.mirror.rackspace.com`, last synced 2026-11-13 02:30 and returns 404 for the 6.18.63-2 package. The second mirror carries it | `curl` of each mirror's `lastsync` and package URL |
| reflector.timer runs weekly and sorts by rate, so the list in use dates from 2026-11-09 | the mirrorlist's mtime; `files/reflector.conf` |
| If reflector finds no mirrors or cannot read the mirror status, it exits before it writes the list | `Reflector.py` in reflector 2023, `main()` |
| Ansible's `systemd_service` counts an `activating` unit as started, so `state: started` returns while reflector.timer is mid-run | `is_running_service()` in `lib/ansible/modules/systemd_service.py` |
| The weekly run on 2026-10-31, the last one that changed the kernel, left the nodes on two kernels for 22 minutes (04:35–04:56 UTC) | vmsingle range query of `count(count by (release) (node_uname_info))` |

| Change | Why |
|---|---|
| `tasks/refresh-mirrorlist.yml` runs `systemctl start reflector.service` before each worker and immich-vm upgrade in phase2. A failure does not stop the upgrade | pacman reads a list made minutes earlier, not days. `systemctl start` waits for a reflector run already in progress |
| `node-maintenance-phase1.service` runs the same refresh under the lock, before the CP's `pacman -Syu`. The `-` prefix ignores a failure | the CP upgrades outside ansible |
| `NodeKernelSkew` fires for a node whose running kernel differs from most nodes' for 6 hours | `NodePackageUpgradeFailed` cannot see an upgrade that succeeds but skips the kernel |

### 2026-11-11 — immich: v3.4.1 fixes the metrics listener; the socat sidecar goes

| Fact | Evidence |
|---|---|
| Renovate's immich v3.4.1 (`6ad3267a`) includes immich-app/immich#33203, "prometheus exporter should listen on all interfaces". Upstream closed #33173 on 2026-11-11 | v3.4.1 release notes; `gh issue view 33173` |
| On v3.4.1 the exporters listen on `0.0.0.0:18081` and `0.0.0.0:18082`, IPv4 only | the pod's `/proc/net/tcp` and `/proc/net/tcp6` |
| The sidecar dials `[::1]`, so each scrape gets "connection refused" | `metrics-proxy` logs |
| `ScrapeTargetDown` fires for 8081 and 8082 at 20:51 on 2026-11-11 | Alertmanager notification |

| Change | Why |
|---|---|
| remove `IMMICH_API_METRICS_PORT` and `IMMICH_MICROSERVICES_METRICS_PORT` | the exporters return to 8081/8082, which the chart's Service, ServiceMonitor and `apps/immich/networkpolicy.yaml` target |
| remove the `metrics-proxy` sidecar and its postRenderer `volumeMounts` ops | nothing needs a forwarder. The file now matches its state before `1ba9fad6`, apart from the image tags |
| delete the immich#33173 row from the pending table in HOMELAB_ANALYSIS.md | the cluster runs v3.4.1 |

### 2026-11-10 — immich: a socat sidecar forwards the metrics ports after v3.4.0

| Fact | Evidence |
|---|---|
| Renovate's immich v3.4.0 (`f55e7eaf`) brings OpenTelemetry 3 (`@opentelemetry/sdk-node` 0.222 → 0.300) | `server/package.json` at both tags |
| The exporters listen on `[::1]:8081` and `[::1]:8082` only; 2283 listens on all addresses | the pod's `/proc/<pid>/net/tcp6` on immich-vm |
| vmagent scrapes of 8081/8082 fail from 20:49 on 2026-11-10, and `ScrapeTargetDown` fires | `up{namespace="immich"}` history in vmsingle; Alertmanager |
| Upstream tracks it as immich-app/immich#33173; the `OTEL_EXPORTER_PROMETHEUS_HOST` override no longer works | the issue thread |

| Change | Why |
|---|---|
| `IMMICH_API_METRICS_PORT=18081`, `IMMICH_MICROSERVICES_METRICS_PORT=18082` | keeps immich off 8081/8082. If a later version honours these variables and listens on all addresses, the sidecar still binds 8081/8082 without a conflict |
| sidecar `metrics-proxy` (`alpine/socat:1.8.1.3`) forwards 8081/8082 to `[::1]:18081`/`[::1]:18082` | the chart's Service, ServiceMonitor and the NetworkPolicy stay unchanged. Connections to `127.0.0.1` fail, because the exporters listen on `[::1]` only |
| shell loops retry socat 5s after it exits, without restarting the container | if the sidecar crash-loops, the pod becomes NotReady and immich becomes unavailable. A socat failure stops only the metrics |
| a `TERM` trap in the shell | `sh` runs as PID 1. If the shell has no `TERM` trap, each pod shutdown waits the full 30s grace period (measured: 30s and exit 137 without it, 0s with it) |
| postRenderer removes the sidecar's `volumeMounts` | the chart mounts the NAS photo library into every container |

The pending table in HOMELAB_ANALYSIS.md tracks the removal.

### 2026-11-10 — reflector: ansible now owns the mirrorlist config on all nodes

The rolling reboot on 2026-11-10 moved the CP, W1 and W2 to linux-lts 6.18.62. immich-vm stayed on 6.18.60, because its upgrade found no newer package. The `packages` role installs reflector, but no role configured it:

| Node | `reflector.conf` | `reflector.timer` | Mirrorlist |
|---|---|---|---|
| CP, W1, W2 | `--country GB --protocol https --sort rate --latest 10` (md5 `ed9260e2…`) | enabled, `OnCalendar=weekly` | header says "generated by Reflector" |
| immich-vm | package default, `--latest 5 --sort age` | disabled | dated 2026-07-08; first mirror `http://gb.mirrors.cicku.me` |

| Time (UTC) | Event |
|---|---|
| 2026-11-09 06:49 | `gb.mirrors.cicku.me` last synced (its `lastsync` file) |
| 2026-11-10 09:21 | linux-lts 6.18.62 reached `core` (archlinux.org package API) |
| 2026-11-10 21:51 | immich-vm's upgrade read the lagging mirror and found 6.18.60 |

`base_config` now deploys the CP's `reflector.conf` byte for byte and enables `reflector.timer` on every node. If the file changes, a handler runs `reflector.service` once. Owner, mode, contents and timer state already match on CP, W1 and W2, so the first run changes only immich-vm.

### 2026-11-10 — Blocky: Hagezi lists switched to the wildcard format; referral allowlist

Since adoption, every denylist used Hagezi's adblock format (`||example.com^`). In a test on 2026-11-10, Blocky blocked `doubleclick.net` and `alphonso.tv` but resolved `ad.doubleclick.net` and `eu-acr1.alphonso.tv` through upstream DNS. Hagezi's FAQ lists the Wildcard (Asterisk) format (`*.example.com`) for Blocky v0.23 and newer.

| Change | Effect on the 7-day query log |
|---|---|
| `pro.plus`, `tif`, `native.lgwebos`, `native.amazon` → `/wildcard/` URLs | 119 more names blocked, 3,816 lookups/week. All are ad, tracker or telemetry hosts, among them Alphonso ACR, Alexa minerva, Sentry ingest, Datadog intake and `branch.io` |
| Hagezi referral allowlist (`whitelist-referral-onlydomains.txt`) | keeps `ad.doubleclick.net` and `googleadservices.com` resolving (28 lookups/week). Shopping-ad and affiliate clicks pass through these hosts |

| Add-on list | Newly blocked after the fix | Verdict |
|---|---|---|
| dyndns, hoster, urlshortener, popupads, fake, anti.piracy, gambling, the other native lists | 0 | not added |
| `spam-tlds` | `.work` is on it, so it blocks `h0melab.work` (17,947 lookups/week) | never add |
| `doh-vpn-proxy-bypass` | an ExpressVPN client (`expressapisv2.net`, 286/week) and iCloud Private Relay | not added |

IPv6 DNS still bypasses Blocky. The ISP router (ZTE H3600) advertises itself as the IPv6 DNS server. Its firmware hides the IPv6 settings. macOS puts that server first in its resolver order. All 5 test lookups through the Mac's system resolver bypassed Blocky.

### 2026-11-10 — Blocky: Hagezi LG webOS and Amazon native lists

A 7-day query-log sweep matched every unblocked name against Hagezi's per-vendor lists:

| List | Unblocked names it catches | Lookups per week |
|---|---|---|
| `native.lgwebos` | 20 Alphonso ACR hosts (`*.alphonso.tv`), the TV's viewing tracker | ~1,800 |
| `native.amazon` | Alexa `minerva` telemetry, `*.advertising.amazon.dev` | ~1,500 |

| Not added | Why |
|---|---|
| `native.apple` | it lists Apple's Feedback Assistant and report-upload hosts (`feedbackws.icloud.com`, `radarsubmissions.apple.com`, `iphonesubmissions.apple.com`). The operator files bugs with Apple and ships iOS builds |
| DoH bypass list | it blocks `mask.icloud.com`, which Apple documents as the way a network switches iCloud Private Relay off. The busiest device with Private Relay on still sends lookups to Blocky: 7,690 in a week, 681 of them blocked |
| `ultimate` | it blocks 177 more names in use, among them `icanhazip.com` and `ip-api.com`, which the NAS and a cluster pod query ~2,000 times a week |
| samsung, tiktok, winoffice | 2 or fewer matching lookups a week |

| Check | Result |
|---|---|
| Entries in either added list that contain apple, icloud, itunes, mzstatic, aaplimg, apple-dns, cdn-apple, expo, exp.host, fastlane, github, githubusercontent, googleapis, gstatic, rubygems, cocoapods, developer, testflight or appstoreconnect | none |
| Alexa query volume | Hagezi leaves `minerva` out of Pro because blocked Echo devices keep retrying it. If the query log grows, look there first |

### 2026-11-09 — node-isolation-heal: the peer veto also probes sshd

During the 2026-11-08 CP power-off, both workers' kubelets went down within ~2 min. The peer veto probed only kubelet port 10250, so it found no peer, and both workers counted down to the L2 self-reboot:

| Worker | Wedged when the CP returned | L2 threshold |
|---|---|---|
| worker-node | 698 s | 900 s |
| worker-node-2 | 808 s | 1380 s |

| Change | Effect |
|---|---|
| the script probes peers on `NIH_PEER_PORTS="65300 10250"` (sshd, then kubelet) | a peer that answers on either port vetoes L2. sshd does not depend on k3s |
| the script probes peers only on isolated cycles | a healthy node makes no bare connections to peer sshd |
| test T15 with a real listener | the probe reaches the second port. Mutants (drop the probe; probe only the first port) both fail the suite |

| Checked first | Result |
|---|---|
| worker-to-peer TCP 65300 (W1 → .126, .231; W2 → .129, .231) | all open |
| fail2ban | `ignoreip` holds 192.168.1.0/24 |
| OpenSSH 10.6 per-source penalties | never blocked an existing 2-minute probe from the CP in 30 days |

### 2026-11-09 — Blocky v0.36: optional Redis, profiler disabled

| Check or change | Result |
|---|---|
| config against the v0.36.0 `config.schema.json` | valid |
| config keys against the schema's 25 deprecated keys | none used |
| v0.36 pod startup log | no warnings |
| `redis.required` | `true` → `false` |
| `pprof.enable` (new in v0.36) | `false` |
| config moves from a SOPS Secret to `apps/blocky/config.yml` | readable in git. A `configMapGenerator` hash rolls the pods on a config change. The Redis password and the query-log DSN stay in the SOPS Secret `blocky-credentials` |

The comments in `apps/blocky/config.yml` give the reasons for the Redis and profiler settings.

### 2026-11-05 — Comment-sweep follow-ups: MySQL drops three unsafe flags; an Authentik blueprint fails because its binding is already gone

| Change | Commit | Effect |
|---|---|---|
| CI schemas at Kubernetes 1.37.2 | `9d92dba2` | match the 4 nodes (`v1.37.2+k3s1`). `KUSTOMIZE_VERSION` stays v5.8.1: kustomize-controller v1.10.1 requires api v0.21.2, but its go.mod `replace` pins v0.21.1 |
| MySQL comments for operator 1.3.0 | `9d92dba2` | the comment says why the three `BOOTSTRAP_*_TIMEOUT` env vars have no effect (table below). Removal waits for the next change that restarts MySQL (ANALYSIS) |
| Comments inside scripts and configs | `e4920fdb` | if comments are ignored, all six roots render identical. The bot pod restarted and the Uptime Kuma setup Job re-ran. Both MySQL pods kept restart count 0 |
| Node-maintenance comments, unused `NFT_BIN` | `b4b1b5f4` | the drift-heal deployed it to all 4 nodes, `Result=success` |
| `unsafeFlags` keeps only `asyncFailoverWithPossibleDataLoss` | `c52772e5` | removes `mysqlSize`, `orchestrator` and `orchestratorSize`. A server-side dry-run as `kustomize-controller` passed first. The CR stayed `ready` |

| `BOOTSTRAP_*` variable | Operator v1.3.0 behaviour |
|---|---|
| `CLONE_TIMEOUT` | if crVersion is 1.3.0 or later, the operator sets `BOOTSTRAP_CLONE_STALL_TIMEOUT=900`. If that is set, the bootstrap ignores the clone timeout |
| `READ_TIMEOUT` | our 3600 equals the default |
| `WRITE_TIMEOUT` | no file in the operator source reads it |

| Unsafe flag | The live 1.3.0 CRD requires it if |
|---|---|
| `mysqlSize` | an async cluster has fewer than 2 MySQL pods (we run 2) |
| `orchestrator` | an async cluster has orchestrator disabled (ours is enabled) |
| `orchestratorSize` | an async cluster has a positive orchestrator size that is below 3 or even (we run 3) |
| `asyncFailoverWithPossibleDataLoss` | an async cluster has operator backups off (ours are off, so it stays) |

**Authentik.** The blueprint ConfigMap change made the workers re-apply `40-remove-password-binding`, which `e4920fdb` did not edit:

| Fact | Source |
|---|---|
| the apply fails with `RelatedObjectDoesNotExist: FlowStageBinding has no policybindingmodel_ptr` | worker logs, 21:58 UTC |
| upstream bug goauthentik/authentik#27621 (open) has the same symptom | GitHub |
| if no row matches a `state: absent` entry, the importer builds a new binding with a random `fsb_uuid` pk and calls delete() on it | `importer.py` and `flows/models.py`, version 2026.8.5 |
| `default-authentication-flow` binds only identification (10), MFA validation (30) and login (100); no password stage | read-only query of the `authentik` database, 2026-11-05 |
| the identification stage has no inline password field (`password_stage_id` is null) | same query |
| the identification stage's passwordless flow is `homelab-authentication-webauthn-passwordless` | same query |

ANALYSIS tracks the issue.

### 2026-11-04 — The Percona operator had failed every reconcile for a day; a switchover test proves pin.sh

**Cause.** The crVersion 1.3.0 change (`b993320b`) made the operator apply the `[mysqld]` config with `SET GLOBAL`. The operator rejects a config name that contains a dash. So `skip-replica-start` stopped every reconcile at the MySQL config step from 2026-11-03 23:17 (5202 errors, CR `state=error`). MySQL kept serving. Nothing alerted, because nothing scraped the operator.

| Change | Commit | Effect |
|---|---|---|
| `skip_replica_start=ON` | `08755b89` | the operator accepts the name. If a read-only variable already holds the configured value, the operator skips the restart (`mysql_config.go`, v1.3.0). Result: CR `ready`, `MySQLConfigSynced=True`, 0 MySQL restarts |
| VMPodScrape `ps-operator` | `146916fa`, `33d33286` | the pod declares no port, and `port`, `portNumber` and `targetPort` each keep only declared ports. So the scrape sets `__address__` to the pod IP and port 8080 |
| NetworkPolicy ingress | `146916fa` | admits VMAgent on TCP 8080 |
| `PerconaOperatorReconcileErrors` | `146916fa` | fires after 30m of reconcile errors. It went pending on the live errors at 23:00, before the fix |
| `PerconaOperatorMetricsDown` | `146916fa` | fires if the scrape fails or its `up` series is absent for 15m |

**Switchover test.** `pin.sh` now restarts the HAProxy pods after a takeover (dotfiles `5e69c90`).

| Run | Start | Duration | HAProxy `mysql-replicas` after the run |
|---|---|---|---|
| W1 → W2 | 23:05:50 | 2m48s | both pods list the new replica |
| W2 → W1 | 23:10:09 | 2m48s | both pods list the new replica |

After each run, `mysql_up` was 1 on both exporters and `check-alerts.sh` showed only Watchdog.

| App | Errors |
|---|---|
| PriceBuddy | read-only errors 23:05:53–23:05:58 and 23:10:10–23:10:25. On 2026-11-03 a takeover gave ~2 minutes of them |
| Home Assistant | lost connections at 23:08:15 and 23:12:15, when pin.sh deleted the HAProxy pods, and at 23:10:10 and 23:10:13, during the second takeover |

### 2026-11-03 — Monthly review: Uptime Kuma had no alert channel, MySQL moves to crVersion 1.3.0, n8n drops its statement-timeout workaround

The November review ran on the evening of the weekly-style upgrade and rolling reboot (21:44–22:17 UTC, all 4 nodes, kernel `6.18.60-1-lts`, phase1 and phase2 `success`).

**Uptime Kuma had no notification channel.** On 2026-11-03, Settings → Notifications showed "Not available", so no Kuma monitor could notify anyone. The Homepage Dashboard monitor recorded failures from 2026-08-14 to 2026-11-03, and nobody acted on them. Homepage v2 checks the Host header, and only `home.h0melab.work` was allowed (fixed in `37e70d8f`). Kuma now feeds the existing alert path instead of a channel of its own (`a8ee7202`):

| Piece | What it does |
|---|---|
| `VMServiceScrape uptime-kuma` | VMAgent scrapes Kuma `/metrics` every 60s, with a Kuma API key as the basic-auth password (Kuma 2.5.9 `apiAuth`; 60 requests a minute) |
| `UptimeKumaMonitorDown` | `monitor_status == 0` for 5m. A paused monitor drops its series (`stop()` calls `prometheus.remove()`), so it never alerts |
| `UptimeKumaMetricsDown` | the scrape fails or disappears for 10m |
| Service label + NetworkPolicy | `VMServiceScrape` selects Service metadata labels; Kuma admits only VMAgent on 3001 |

An end-to-end test proved delivery. A temporary monitor at `http://127.0.0.1:9/` fired at 23:02. Alertmanager's Telegram counter went 7 → 8, and 8 → 9 when the alert resolved, with 0 failures. Kuma alerts depend on VMAlert, Alertmanager and Telegram. If that chain fails, the healthchecks.io dead-man switch (Watchdog) is the only signal; the operator confirmed its warnings arrive.

**MySQL.** The pt-heartbeat sidecar used 51.9 of 64 MiB and fired `ContainerMemoryNearLimit`; the limit is now 96 MiB (`be127a54`). `crVersion` stayed at 1.2.0 after Renovate moved the ps-operator chart to 1.3.0 on 2026-10-29, because Renovate does not edit it; it is now 1.3.0 (`b993320b`). The operator rolled HAProxy, MySQL and orchestrator, and the cluster reported `ready` at 23:17 UTC. Each roll moved the primary to worker-node-2; `db-primary-pin` moved it back to worker-node. PriceBuddy logged read-only errors for about two minutes after the first switch and recovered without a restart. After each re-pin, `MySQLReplicaExporterDown` fired. HAProxy writes its `mysql-replicas` server list when its pod starts. The re-pin swapped the roles, so that list named the new primary. Restarting the two HAProxy pods one at a time (23:32) rebuilt the list. `mysql_up` then returned to 1.

**n8n** no longer needs `DB_POSTGRESDB_STATEMENT_TIMEOUT=0` (`4ccf808f`). The 2026-07-04 crash loop ran on `@n8n/typeorm` 0.3.20-17, before n8n-io/typeorm#50. n8n 2.46.4 vendors typeorm and runs `SET statement_timeout` after connecting, which PgBouncer accepts. The pod started clean. The December review checks a month of logs for statement timeouts.

| Sweep | Result |
|---|---|
| Security scans | 0 rootkits on 4 nodes; counts unchanged from October |
| Kyverno | 12 policies, all Deny; 2667 pass, 0 fail |
| Certificates | the 2026-10-31 renewals with the rotated Cloudflare token worked: earliest expiry moved to 2026-12-16 |
| Backups | all 6 CronJobs on schedule |
| Image CVEs (fixable) | CRITICAL 84, HIGH 1382 over 79 images (October: 248 and 3522 over 84). uptime-kuma fell from 177 CRITICAL to 5 on the slim image |
| Popeye | B (89), 15 minutes after the reboot; only the known operator-Service errors |
| Stirling-PDF 3.2.2 | 30-day peak 1414 MiB of 2 GiB, no restarts; watch closed |
| k3s | no 1.38 release yet; the Dashboard-approval row stays |

**Docs, comments and skills.** Three read-only review passes found stale statements; each was checked against the repo or cluster before a fix. The repo copy says a push reaches `main` only through a PR: the ruleset has no bypass actors. Grafana keeps sqlite on an emptyDir, not a PVC. coredns-ha skips immich-vm. The CouchDB LiveSync devices log in as the admin. The CNPG operator's unread PodMonitor is off. In dotfiles: Authentik and Immich connect to Postgres directly, not through the pooler. `kyverno-policy-promotion`'s description failed YAML parsing and now parses. The `sync-agents` denylist lost 23 entries for deleted skills.

| Operator decision | Result |
|---|---|
| `gh-homelab` deploy key | yearly, like the other deploy keys: it can push branches but cannot reach `main` without a merge. Next 2027-08-03 |
| `fr` in `~/.zshrc` | the operator applied the patch on 2026-11-04 (dotfiles `79ea426`): `fr` now reconciles `coredns` and gives three Kustomizations their 2m Flux timeout |
| W1 `server.stale-20261104-dead-install` | the operator deleted it with sudo on 2026-11-04. Nothing had needed it since 2026-10-04 |

HISTORY trimmed to entries from 2026-08-03 on; the Q3 2026 Milestones row covers the July entries that went.

### 2026-11-03 — The same three alerts came back, because the fix was never merged

This week's post-reboot review re-derived the 2026-10-31 finding below from scratch — `ContainerMemoryNearLimit` pending on `loki/alloy-9fqkd`, twice (once as the container, once as the pod cgroup), RSS 48Mi against 649Mi of cache. The diagnosis matched because the cause was unchanged: the branch holding the fix was committed and never merged, so none of it ever reached the cluster. **A fix that stops at a commit is not a fix.** `merge-worktree.sh` exits 4 from the in-cluster bot, which has no GitHub login — when it does, the compare URL it prints needs an owner to act on it, or the work is invisible a week later.

One new finding on top of that branch:

| Finding | Evidence | Fix |
|---|---|---|
| `CloudflareTunnelNoConnections` counted requests per POD. Cloudflare routes a request to one of the two `cloudflared` replicas, so a healthy replica can serve zero for hours, and a restarted one starts its counter at 0 | pending on `cloudflared-…-m5mm6` 15 min after the reboot: 0 requests, while its peer served 73 and **both** held 4 HA connections | `sum by (namespace) (increase(…[2h]))`. Proven live: per-pod returned the idle replica, the sum returned none, and `>= 0` returned the namespace at 450, so the `== 0` direction still matches. A single dead replica is `CloudflareTunnelPodNotRunning`'s job |

The description's "4 hours" against a 2h window reads like drift and is not: a 2h lookback that must hold `== 0` for a 2h `for` only fires after ~4h of silence. This review changed it to "2 hours" and then put it back, with a comment on the rule so the next reader does not repeat the round trip.

Verifying the `CPUThrottlingHigh` claim below turned up the same defect in a third place. The CloudNativePG dashboard's CPU- and memory-vs-request panels carried **both** wrong job labels — `job="kubelet"` (live: `kube-prometheus-stack-kubelet`) with the phantom `metrics_path="/metrics/cadvisor"`, and `job="kube-state-metrics"` (live: `kube-prometheus-stack-kube-state-metrics`). Six selectors across four panels, matching 0 of 236 cadvisor and 0 of 119 KSM series. After the fix the memory panel returns 0.366 and the CPU panel 0.6 for `main-postgres-*`. The lesson generalises: **a vendored dashboard or mixin rule carries the job labels of the stack it was written for**, and this cluster renames both of them. Grep any import for `job="kubelet"`, `job="kube-state-metrics"` and `metrics_path` before trusting its panels.

`FluxResourceNotReady` was pending on `flux-system`, `monitoring-controllers` and `monitoring-configs` and needed no fix: a reconciliation blip during the rolling reboot. `gotk_resource_info{ready=~"False|Unknown"}` already returned 0 series and all 7 Kustomizations were Ready, so it aged out inside its 15m `for` window.

`pt-heartbeat` on `main-mysql-mysql-1` at 81% of its 64Mi limit is the same page-cache artifact as alloy, but unlike alloy it is worth a limit bump: its cache is bounded by the image's files, not by a log stream. Stable at working_set 52Mi / RSS 19Mi across 7 days. The 2026-11 monthly review raised the limit to 96Mi in its own PR (`be127a54`), which puts the peak at 54%; the Percona operator rolled the MySQL pods to apply it.

### 2026-10-31 — One cadvisor relabel had killed a dashboard, doubled an alert and hidden a dead rule

The post-reboot alert review opened on a single critical, `ContainerMemoryCritical` on `loki/alloy-qxxp6`, firing twice. Pulling that thread found one wrong line in `scrape-kubelet-cadvisor.yaml` and two consequences of it, plus an unrelated rule that could never fire.

| Finding | Evidence | Fix |
|---|---|---|
| `metricRelabelConfigs` rewrote `container` with `name`. kubelet already sets `container` to the container NAME and `"POD"` for the pause container; under containerd `name` is the container ID | the Loki/Alloy dashboard panels join `on (pod, container)` against kube-state-metrics, where `container` is the name — the alloy memory panel returned **0 series** | drop the rewrite |
| the two container-memory alerts counted the per-POD cgroup series as well as the container, so every container pages twice | 361 cadvisor series, 236 with `image!=""` — 125 pod cgroups | add `image!=""`. Not `container!=""`: the pod cgroup carries neither label, and only `image` is immune to a relabel on `container` |
| `CPUThrottlingHigh` was dead. Upstream's copy matches `metrics_path="/metrics/cadvisor"`, a label prometheus-operator stamps on ServiceMonitor samples and the VictoriaMetrics operator does not | both selectors matched **0 of 200** live series; with the matcher removed, 111 | drop the `metrics_path` matcher. `job` alone is unambiguous — kubelet-cadvisor is the only producer |
| the alloy alert itself was a false positive by construction | immich-vm at 05:04: working_set 754Mi of a 768Mi limit, but **RSS 47Mi and cache 703Mi**. alloy tails the host journal over a hostPath, so its working_set is reclaimable page cache. It self-cleared to 17.6% within the hour, unassisted | exclude `pod!~"alloy-.*"` from both ratio alerts. Raising the limit does not help: page cache parks just under whatever limit the cgroup has. A real leak still pages through `ContainerOOMKilled` |

Reviving `CPUThrottlingHigh` exposed a duplicate. `ContainerCPUThrottling` in `pod-alerts` covered the same condition at `severity: warning`, and nothing had noticed the overlap because the better rule was dead. It is deleted: its expr was `rate(container_cpu_cfs_throttled_seconds_total[5m]) * 100 > 25`, throttled-seconds per second rather than a fraction of the container's quota, so `25` was not the "25% of the time" its description claimed and a multi-threaded container could exceed 100; and with no `image!=""` it fired twice. The surviving rule's `severity: info` changes nothing about who hears it — `InfoInhibitor` is absent (the chart's `defaultRules` are off, so no rule emits it), the matching `inhibit_rule` can therefore never activate, and `info` falls through to the default `telegram` receiver. Keeping both would have sent three Telegram messages per throttling event.

Checked and **not** a defect: `traefik_service_requests_total` and the five `RateLimit*` rules that read it had no series, because Traefik restarted during the reboot and served no request for the next 25 minutes (access log empty, `traefik_open_connections` 8). Those rules are rate-based — absent means no traffic, not no monitoring.

A 142-rule sweep for empty selectors produced the `CPUThrottlingHigh` find. `_shared/vmrules-metric-audit.sh` could not run it: the script needs `yq` and the claude-telegram pod has none. Reading the already-parsed exprs from vmalert's `/api/v1/rules` sidesteps the YAML parser and is worth folding into that script.

Cluster hygiene was otherwise clean after the reboot: 0 failed pods, 0 controller-owned terminal pods (phase2 PLAY 2 swept them), 0 unbound PVCs, 0 released PVs, all 12 HelmReleases and all 7 Kustomizations Ready.

### 2026-10-08 — The k3s version lives in git, and Renovate bumps it

On 2026-10-07 the cluster moved from k3s v1.37.0+k3s1 to v1.37.1+k3s1 with the old skill: a Mac-side script copied the binary to each node with sudo, then the rolling restart activated it. Nothing in git named the version, so no tool noticed a new release. `267b0f19` (PR #1255) pins it as `k3s_version` in `node-maintenance/ansible/group_vars/all.yml`.

| Part | Change |
|---|---|
| Renovate | a regex custom manager for `k3s-io/k3s` with `+k3sN`-aware versioning; one PR per minor plus a separate patch PR; minor PRs wait for Dependency Dashboard approval. `ignorePaths` no longer hides all of `node-maintenance/`, only `requirements.yml` |
| drift-heal | its last play compares each node's `kubeletVersion` with `k3s_version` and starts the rolling restart for an allowed upgrade; a refused version fails the run and alerts |
| rolling restart | preflight refuses a skipped minor, a major change, a downgrade or an inventory mismatch before touching any node; the CP downloads the binary once with a sha256 check; each node gets it immediately before its own restart, CP first. The wait now also requires `k3s_version` and a heartbeat newer than the restart. `TimeoutStartSec` 25 → 40 min |
| rejected | staging the binary ahead (a reboot or heal watchdog would activate it on one node alone); re-running `install.sh`; system-upgrade-controller (its Jobs have no `resources` field, so `require-resource-limits` refuses them) |
| verified live | the drift-heal on the merged SHA logged verdict `same` and queued nothing; a config-only rolling restart skipped the download and swap, and its heartbeat wait used at most 15 of 30 retries (81 s on worker-node) |
| skill | `k3s-upgrade` now follows the pin (dotfiles `6db2a1f`, then `9667ab3` with the test below); `stage-k3s.sh` is gone |
| follow-up `84d0eafa` (PR #1257) | `--check` on the rolling restart now runs end to end: it restarts nothing, skips the waits and still reads each node's live `configz`. It failed at the first node before, also before PR #1255. The cache keeps only the current version. The verdict template no longer trips ansible-lint's `jinja[spacing]` |

End-to-end test the same day, on production:

| Step | Result |
|---|---|
| pin set back to v1.37.0 (PR #1258) | the drift-heal refuses it as `downgrade` and changes no node. Telegram sends two alerts: the drift-heal's and `node-maintenance-sync failed`, because the sync runs the drift-heal synchronously; later syncs succeed |
| rollback with `-e k3s_allow_downgrade=true` | all 4 nodes reach v1.37.0, rc 0; the heartbeat wait uses at most 16 of 30 retries |
| Renovate | a Dashboard "run again" tick lists the update under "Awaiting Schedule"; ticking it there opens PR #1259 outside the 18:00-23:00 window |
| PR #1259 merged, no further operator action | the drift-heal queues the rolling restart 4 min after the CP syncs; all nodes reach v1.37.1, `Result=success`; the cleanup removes the v1.37.0 cache file |

### 2026-10-05 — Every change to `main` goes through a PR

The owner asked for no more direct pushes: every change must reach `main` through a PR.

| Item | Evidence | Change |
|---|---|---|
| `main` ruleset `24432813` | Before: 1 approval, merge/squash/rebase, the repo admin role as a bypass actor (mode `always`). Read back after the change: no bypass actor, `current_user_can_bypass` = `never`. | 0 approvals and merge commits only. The ruleset keeps its two required checks (`ci-ok`, `gitleaks secret scan`) and still blocks force pushes and deletion. |
| Direct push refused | An empty commit pushed to `main` got `GH013 ... Changes must be made through a pull request`, and `main` still pointed at the same commit. | — |
| `merge-worktree.sh` | 53 test cases run against a bare repo and a fake `gh`. PR #1235 was its first use on GitHub. The first run stopped on a failed `ci-ok` (shellcheck SC2120 in the new test file) and merged nothing. The second run merged `a17d9b53`. It then synced the main tree and removed the worktree. The merge commit's own run on `main` passed. | In order, the script pushes the branch, opens or reuses the PR, waits for both checks, merges with a merge commit, and fast-forwards the main tree. If there is no GitHub login (the in-cluster bot), it pushes the branch, prints a compare URL and exits 4. |
| PR checks and the merge result | PR runs check out GitHub's test merge (`refs/remotes/pull/<n>/merge`). The ruleset does not require an up-to-date branch. | The gitops-workflow skill waits for the merge commit's own run on `main` before `fr`. |
| Docs and runbooks | SECRETS_ROTATION.md, the DR rollback (`reset --hard` and a force push), the authentik rollback, K3S_SETUP.md, node-maintenance and two hook messages told readers to push to `main`. | Each now tells readers to merge through a PR (`bc26d263`, merged in `a17d9b53`). The DR rollback commits the tag's tree with `git restore --source` instead. |

### 2026-10-05 — Sweep follow-ups: checks, fixes and open questions

| Item | Evidence | Change |
|---|---|---|
| DR and secrets-rotation runbooks, skipped by the second sweep | The operator approved the sweep. | The sweep fixes false claims and moves two misplaced entries. Every code block stays byte-identical (`99eabf81`). |
| `K3S_SETUP.md` virsh commands | On the NAS, `virsh -c qemu:///system list --all --title` names the domain `0398541a-…` with title `immich-vm`. `domstate immich-vm` fails. `virsh` without `-c qemu:///system` lists nothing. | The commands use the domain name and `-c qemu:///system` (`655f78cf`). |
| authentik passkey rollback | In a throwaway worktree, `git revert bada5b6a` stops on a conflict. `kustomize build apps/authentik` succeeds after the rollback removes blueprints 10, 20 and 30. Blueprint 50 refers only to default flows. | The runbook removes the blueprints by hand and stages the kustomization edit. It keeps phase 0 (`655f78cf`). |
| `ARCHITECTURE.md` counts | The intro says the page avoids drifting numbers. | The page drops the drifting counts (`655f78cf`). |
| Home Assistant PSS exception, review overdue since 2026-01-26 | Live `/proc` status shows `CapEff` = `CapBnd` = the five manifest capabilities. The pod uses no host namespace. | The doc records the review and sets the next one for 2027-01-04. It leaves open whether HA uses NET_BIND_SERVICE and the other four capabilities (`68629bee`). |
| Stirling-PDF on 3.0.2 | The upstream v3.0.2 embedded Dockerfiles contain no nginx. 2000 live log lines contain no nginx line. | The Deployment drops the two `/var/lib/nginx` emptyDirs. The PSS note and the 443-egress comment describe 3.0.2 (`4e48b99f`). The pod restarted and started cleanly. |
| uptime-kuma setup Job pinned to the control plane | The only recorded reason was consistency (`5a15287f`). | The Job drops the pin (`1e6639e5`). |
| uptime-kuma setup first-attempt timeouts | In Loki, 14 of 31 setup pods over 29 days to 2026-10-05 logged a needSetup `TimeoutError`. A 30s timeout (`447b56ce`) did not help. That message miscounts the runs as 18 of 30. | The script retries the connect and needSetup together (`683c7988`). The next run retried once and finished with 0 restarts. |
| `cluster-roll` Flux-stale fallback | The fallback deleted every surviving pod at once. That bypasses PDBs and can take a workload fully down. | The fallback calls `restart-workload.sh`, which deletes one pod at a time and honours PDBs. A stub test covers the fallback. All three mutated versions fail the test (dotfiles `1f8d641`, `agents/` `1c47cbab`). |
| `watch-reboot.sh` "restart k3s on the CP HANGS" | `restart k3s` returned cleanly on a healthy CP on 2026-06-29 and on 2026-10-04 at 21:16 UTC. | The message says the restart can hang if the CP API server is unstable (dotfiles `1f8d641`). |
| private labels C3, C4 and Tier-2 | | The immich-vm domain XML, the README, vmrules and the immich-gpu-heal give-up log name the problems instead. The update re-records three heal-harness fixtures. All 78 scenarios pass (`7d82bd6d`, `1c88c50e`, `b2080c8d`). |

Open: the immich-vm libvirt domain has `Autostart: enable` on the NAS (link dated 2026-07-11). The README and the heal CronJob say autostart is off by design.

### 2026-10-04 — Second sweep: low-confidence comments, Markdown docs and skill scripts

The operator asked for everything the first comment sweep left, except Flux's generated `gotk-*.yaml`.

| Scope | Result | Commits |
|---|---|---|
| 137 low-confidence comment findings | re-checked against the code: 116 applied, 16 skipped (12 sit in pod templates), 5 left for the operator | `ad277775`..`a971f6c2` |
| Markdown: HOMELAB_HISTORY.md | 13 removed-plan paths replaced by the commit that removed the plan, 18 private labels decoded | `77ed8260` |
| Markdown: 23 other docs, AGENTS.md and CLAUDE.md included | false claims fixed, among them the README dependency tree, a CVE ID, and AGENTS.md calling a reminder hook enforcing | `77ed8260` |
| `docs/disaster-recovery/README.md`, `docs/SECRETS_ROTATION.md` | not swept: the permission check blocked edits to these runbooks | none |
| 43 files in 16 of the operator's own dotfiles skills plus `_shared` (third-party skills untouched) | 15 false comments fixed, private labels and doc pointers removed; `agents/` refreshed | dotfiles `566820c`, `8cfc2e08` |

| Review | Result |
|---|---|
| repo, 22 chunks then two deltas | round 1: 10 HIGH; round 2: 2 HIGH; round 3: approved |
| skills, operator rule: iterate until no finding, NIT included | 5 full passes and 8 delta reviews; the last full pass approved all 6 chunks with no finding |
| Kustomize roots rendered with comments stripped | all 21 touched roots match |

Review caught first-round rewrites that were wrong. The docs now state:

| Topic | Correct behaviour |
|---|---|
| Flux `wait` | `wait: true` ignores `healthChecks`; `wait: false` still runs them |
| Traefik `burst` | sets the token-bucket size; it does not limit requests in flight |
| `emptyDir.sizeLimit` on a disk-backed emptyDir | kubelet evicts the pod; the limit does not cap writes |
| shell `&&` and `||` | equal precedence, grouped left to right |

### 2026-10-04 — W1's two-month `CertificateExpirationWarning` came from a dead install's control-plane state, not from its own certificates

Since 2026-08-08 the `k3s-cert-monitor` on worker-node had warned that "node certificates require attention — restart k3s on this node to trigger automatic rotation", naming leaf certificates that expire 2026-11-08. The advice was unachievable: every file it listed is a **server** certificate (`admin/`, `supervisor/`, `auth-proxy/`, `api-server/`, `scheduler/`, `controller-manager/`, `cloud-controller/`, `etcd/`), W1 runs `k3s-agent` only, and an agent cannot re-issue those. A rotation of all three agents' certificates on 2026-10-04 left the warning firing unchanged, which is what pointed at the real cause.

The monitor scans `<data-dir>/server/tls`, and W1's data dir is `/mnt/k8s-storage/rancher/k3s` (per-host `k3s_data_dir`). That path still held the full server state of the single-node install from 2025-11-08 whose unit files the 2026-09-26 cleanup removed — it deleted `k3s.service`, its env file and `k3s-uninstall.sh`, and left the data. `/var/lib/rancher/k3s/` holds only `agent/`, so the tree's `agent-token` and `node-token` symlinks into `/var/lib/rancher/k3s/server/token` were dangling and no second tree existed.

That state included CA private keys, so the first question was whether they sign anything this cluster trusts:

| | Live cluster | W1's stale tree |
|---|---|---|
| Server CA | `CN=k3s-server-ca@1759844691`, created Oct 7 2025 | `CN=k3s-server-ca@1762561602`, created Nov 8 2025 |
| sha256 | `C1:0E:84:8C…63:A9:0A:43` | `C3:8F:D4:35…90:61:75:B5` |

Different CA, a month apart, and the client CA likewise (`k3s-client-ca@1762561602`). The install never joined this cluster, so its `server-ca.key` mints nothing the live API server accepts, and the tree was `0700`/`0600` root-only, out of reach of any pod. `db/state.db` was 7.1 MB with a zero-length WAL and an mtime of Nov 8 2025 — written once, never reopened.

The directory was renamed to `server.stale-20261104-dead-install` rather than deleted, which both takes it out of the monitor's scan path and keeps it recoverable; `agent/` under either prefix was left alone, since the live kubelet serves out of it. After the agent restart at 21:30:14 UTC the monitor logged its broadcaster and emitted no event, where before the warning had followed in the same second. W1 Ready, no unhealthy pod, and `kubectl logs` against a pod on it still worked. Delete the renamed directory at a monthly review once nothing has missed it.

### 2026-10-04 — The `gateway-api-crd` addon has been failing since the k3s v1.37.0 upgrade

k3s v1.37.0 moved the Gateway API CRDs out of the traefik chart into a packaged component of their own, and that component is a `HelmChart` CR. This cluster sets `disable-helm-controller: true`, so the `helm.cattle.io` group is not registered and the deploy controller cannot resolve the kind. Since the 2026-09-26 upgrade it retried `/var/lib/rancher/k3s/server/manifests/gateway-api-crd.yaml` every ~18s:

| Measure | Value |
|---|---|
| Event | `Addon/gateway-api-crd ApplyManifestFailed … the server could not find the requested resource` |
| Count | ~38k, in two event objects spanning 2026-09-26 → now |
| Alerts raised | none. No rule watches addon events, so the loop was invisible to `/monitoring-check` |
| Damage | none beyond the event spam. Every apply failed, so the addon owns no objects |

`gateway-api-crd` joins `traefik` and `coredns` in `k3s_disable` (`node-maintenance/ansible/group_vars/control_plane.yml`). The live `gateway.networking.k8s.io/v1` CRDs come from the traefik chart, and no manifest in this repo declares a Gateway, GatewayClass or HTTPRoute, so nothing consumes them.

The k3s_config role is drift-alert only, so the entry reaches `/etc/rancher/k3s/config.yaml` on the next sync but takes effect only on the next `systemctl restart k3s` on the control plane — pair it with the node-certificate rotation that W1's `CertificateExpirationWarning` (leaf certificates expire 2026-11-08) also needs. Before that restart, `kubectl get crd -l objectset.rio.cattle.io/owner-name=gateway-api-crd` must return nothing: if it lists CRDs, the addon does own them and `--disable` deletes them, which is the 2026-05-31 coredns deadlock pattern.

The operator restarted k3s at 21:16 UTC the same day. The ownership check ran a minute after that restart rather than before it, and returned nothing while the nine `gateway.networking.k8s.io` resources stayed registered, so the addon owned no CRD and `--disable` deleted none. Run it before the restart on any other node: after the fact it can no longer distinguish "owned nothing" from "owned them and deleted them". The retry loop stopped: no `gateway` line in the control-plane journal since the restart, where the old cadence gave one every ~18s. Nodes Ready 4/4, no unhealthy pod, Flux all Ready, Watchdog the only alert, and `kubectl logs` still reaches a kubelet — the API-server-to-kubelet break that the 2026-09-26 certificate rotation caused did not recur. W1's `CertificateExpirationWarning` stays open: a control-plane restart does not re-issue an agent's leaf certificates, so W1 needs `k3s certificate rotate` with its agent stopped before 2026-11-08.

### 2026-10-04 — Comment sweep: false comments fixed, plan pointers removed

A repo-wide pass judged every code comment against the code it covers. Agents re-checked each sure or fairly-sure finding against the code before editing, and left the low-confidence ones unchanged.

| Measure | Count |
|---|---|
| comment lines scanned | 6,264 in 502 files |
| findings | 449 |
| findings rated sure or fairly sure, acted on | 312 |
| low-confidence findings, left unchanged | 137 |

| Kind of finding | Flagged | Fix applied to the acted-on subset |
|---|---|---|
| false | 97 | the comment now matches the code, or goes |
| pointer to a plan, review ID or private note | 52 | the comment states the problem itself; pointers to removed design plans are gone |
| internal label (Tier-2, Track-0, skill names) | 28 | plain words |
| restates the code | 123 | cut |
| wordier than its point | 136 | shortened; SHAs, dates and repro commands kept |
| wrong block | 12 | moved or rewritten |
| commented-out code | 1 | kept, by operator decision |

| Gate | Result |
|---|---|
| Codex round 1: 23 chunks | 11 HIGH findings |
| Codex round 2: the 53 files changed since round 1 | 3 HIGH findings |
| Codex round 3: the 8 files changed since round 2 | approved |
| Kustomize roots rendered with comments stripped | 31 of 34 match; the other 3 differ by a blank script line and SQL comments |

| Also fixed | Commit |
|---|---|
| `worktree-guard.sh`: an early `awk` exit could SIGPIPE `git`, and under pipefail the hook then exited non-zero, which lets the edit through | `018f940e` |
| `install.sh --help` ran the root check first and printed `set -euo pipefail` | `9ab1d93f` |
| a heal-harness scenario held a `systemctl` stub that the next `behave` call overwrote | `8034bbde` |
| the postgres PodMonitor had no reader; VMPodScrape `postgres` scrapes CNPG | `5dc08f16` |
| CoreDNS NodeHosts lacked immich-vm | `a816753f` |
| `setup-node.sh` listed 8 of 16 roles and said "daily" | `768c1b96` |
| `ufw-heal-watchdog.service` claimed exit 1 does not fail the unit; nothing set that, and the operator chose to keep the alert | `ce12d016` |
| the rustdesk Service annotation and the networking map said servicelb advertises .126; it advertises only .129 | `78dacdd9` |

`ufw-heal-post-k3s.sh` and `firewall-preflight.sh` disagreed on how `nft monitor` behaves. In 30 days of phase-a logs on W1, W2 and the CP, its count varies between 0 and several hundred in back-to-back windows while the sampled UFW chain hash stays the same. Both comments now state that measurement.

### 2026-10-04 — LAN outage: the router lost power, 16:39 to 21:19 BST

From 16:39 BST (first seen) every node and the NAS stopped answering on the LAN: no ping, no ARP reply. 192.168.1.1 still answered ping from the operator's Mac. Cloudflare returned 530 for every public hostname.

| Observation | Source |
|---|---|
| no node rebooted: boot times are 2026-10-03 05:33 to 12:20, node-local time | `uptime -s` on each node |
| cloudflared logged `lookup ... on 10.43.0.10:53: server misbehaving`, and Flux failed to look up github.com | pod logs, `flux get sources git` |
| after recovery: CNPG 2/2 healthy, Percona `ready`, Redis and CouchDB pods Running | `kubectl get` |

The nodes answered again at 21:19 BST. The operator reports that the router lost power. A refresh of Flux's GitRepository and HelmRepositories cleared their outage errors. cloudflared recovered on its own. The bot came back when the comment sweep's rollout replaced its pod.

### 2026-10-03 — The repo is public

The operator makes the repo public after a pre-public audit. The audit finds no live credential:

| Audit check | Scope | Result |
|---|---|---|
| gitleaks and text searches | a mirror of every ref GitHub serves: 1 branch, 52 tags, 469 PR refs | the 15 known findings, all rotated or dead |
| gitleaks and text searches | 1,230 issues and PRs, 917 comments, 40 retained run logs | none |
| does GitHub still serve it | the 14 secret-bearing commits that the June history rewrite removed | GitHub answers 422 "No commit found" for all 14 |

| Change | Proof |
|---|---|
| visibility `PUBLIC` | `gh repo view --json visibility` |
| if an outside contributor opens a PR from a fork, its workflows run only after the owner approves | `approval_policy` reads `all_external_contributors` |
| private vulnerability reporting on; `docs/SECURITY.md` points to it | `{"enabled":true}` |
| ruleset `24432813` on `main`: a PR with 1 approval and a successful `gitleaks secret scan`; the admin role bypasses it | `gh api repos/AKhozya/homelab/rulesets/24432813` |
| the `@claude` workflow goes. If the owner mentioned `@claude` on a stranger's issue, that text would reach a run that holds the owner's Claude token | `31b49cd9` |
| `renovate.json` drops `automerge` from its `apps/**` patch rule | `31b49cd9` |
| `docs/plans/` leaves git; the plans stay as local, gitignored files | this entry's commit |

### 2026-10-03 — Monthly review cuts: CI, backup alerts, kustomize wrappers, node-script writes

The October review ran three audits. The operator approved the repo changes below. The ledger `~/homelab-monthly-review-2026-10.md` holds each audit's findings.

| Audit | Scope |
|---|---|
| automation (quarterly; the first ran 2026-07-04, see that date's entry) | timers, CronJobs, workflows, Mac LaunchAgents, and what reports each failure |
| over-engineering | dead code, single-use indirection, custom code that a library or this repo already provides |
| memory health | the agent's homelab memory against the repo and skills |

| Area | Change | Proof |
|---|---|---|
| CI | this change deletes `renovate-analysis.yaml`, `scripts/analyze-update.sh` and `analyze-update-gh.sh` (−644 lines). Renovate PR bodies already carry the release notes | `gh pr view 1229 --json body` contains a Release Notes section |
| CI | the shellcheck job lints `git ls-files '*.sh' '*.bash'` through `xargs` | the same 204 files as the old `find`; a failing file fails the pipeline |
| CI | a composite action, `.github/actions/install-yq`, replaces four copies of the yq install | actionlint; the action fails if `YQ_VERSION` or `YQ_SHA256` does not reach it |
| CI | the HOMELAB_ANALYSIS drift job now compares each count with its keyfact line and emits `::warning::` on a mismatch or a missing line. It printed both sides before and compared nothing | run locally: 54/59/12 match; an edited doc gives both warnings |
| CI | `claude-telegram-build.yml` drops the two-part-tag fallback | 51 three-part tags exist |
| alerts | `JobFailed`, `CronJobNotScheduled` and `PodPhaseNotRunning` exclude `.*backup.*`. `BackupJobFailed` (critical) covers the Jobs; `BackupCronJobMissedSchedule` covers the five daily CronJobs and `NoRecentImmichBackup` (9d) the weekly `immich-backup`; the inhibit rule needs an equal alertname, so a failed backup paged twice. Trade-offs: a missed nightly backup pages after about 70 min instead of 15, and a backup pod stuck Pending after about 2 h instead of 10 min | server dry-run; the selectors split the 6 backup CronJobs from the other 3; vmalert-tool: a Failed pvc-backup pod does not fire `PodPhaseNotRunning`, a Failed popeye pod does |
| kustomize | the parent lists each resource file directly. This change deletes the four one-resource `kustomization.yaml` wrappers | `kustomize build` of `infrastructure/configs` and `infrastructure/controllers` is byte-identical before and after |
| node scripts | `firewall-preflight.sh` and `ufw-state-metric.sh` write through the library's `textfile_write` instead of a fixed `.tmp` name and `mv` | harness 78/78, one stderr fixture re-recorded; 3 mutants killed |
| deleted | `scripts/update-firmware.sh` (the README gives the `pacman` and `fwupdmgr` commands), `node-maintenance/sync-node-maintenance.sh` (the README gives its `ssh` line; this change also deletes its `NODE_MAINT_CP_*` overrides), the comment-only `firewall_preflight/defaults/main.yml` | whole-tree grep: no other caller |
| agents/ | the snapshot takes dotfiles `91d9b57`: `kb-hygiene/scripts/lint-skill-scripts.sh` skips vendored skills | 15-check test; 6 Codex rounds |

| Audit cut not made | Why |
|---|---|
| `write_state()` delegators | 24 call sites; removing 4 one-line functions adds `"$STATE"` to each call |
| env overrides nobody sets (`CLUSTERIP_PROBE_SAMPLES`, `SETTLE_*`, the `NODE_MAINT_*` ones in `lib/sync-from-git.sh`) | a hardcoded value keeps the same line, and the probe override is a documented knob for manual runs |
| trim the Secrets backup to the Secrets not in git | the operator keeps it; it is part of the DR path |

### 2026-10-03 — GaveUp alerts stay firing while the heal watchdog retries

The W1 review (`99d6729d`; series tip `c7162caf`) lists two follow-ups. This change closes both:

| Follow-up | Fix |
|---|---|
| on `c7162caf`, `ClusterIPHealGaveUp` and `ImmichGPUHealGaveUp` can resolve while a fault persists. If the 30-min restart window expires, the script tries its 3 restarts again, and the gauge reads 0 for up to about 22 min on a worker (a restart over 60s pushes each 300s cooldown to the next 3-min run) | `keep_firing_for: 30m` on both rules, which also covers one run lost to the shared lock and up to 2 min of scrape and evaluation. Trade-offs: after a real recovery each alert clears 30 min later, and a fault that returns inside those 30 min pages only through the paired warning (`ClusterIPHealWedged`, `ImmichGPURenderDown`) |
| on `c7162caf`, `immich-gpu-heal.sh` writes `qsv_stuck 0` on every path after the Intel GPU check where the render node is down | those paths now write the measured value. The no-GPU branch exits before the probe check and still writes 0 |

| Test | Result |
|---|---|
| VMRule field | `kubectl explain` cannot show it: the CRD's `spec` preserves unknown fields. The operator API schema lists `keep_firing_for` (operator PR #711) |
| `vmalert-tool unittest` v1.152.0 | gauge 1 at 0-15 min, 0 at 16-37, 1 at 38-48, then 0: both alerts fire at the 30, 35, 37 and 75 min checks and have cleared at the 85 min check |
| mutants, rules | 4 killed: each `keep_firing_for` removed, each cut to 20m |
| heal harness | 78 of 78, with the new scenarios `immich-gpu-heal--giveup-qsv-stuck` and `--cooldown-qsv-stuck` |
| mutants, script | 2 killed: the giveup and cooldown paths without `"$qsv_stuck"`. The other four paths have no scenario of their own |

### 2026-10-03 — Heal scripts keep their stderr; alerts read the immich-gpu-heal gauges

The 2026-10-03 monthly review found three gaps on `e805e202`:

| Gap on `e805e202` | Fix |
|---|---|
| `clusterip-heal.sh` (top level) and `node-isolation-heal.sh` (`do_l1`) open the restart lock with `exec 9>>"$F" 2>/dev/null`. An `exec` with no command applies its redirects to the whole shell, so the journal loses every later stderr line of that run, such as a `mktemp` error from a failed save | `{ exec 9>>"$F"; } 2>/dev/null` hides only the open error |
| no rule reads the `immich_gpu_*` gauges | three rules in `immich-gpu-node-alerts`, below |
| `PodPhaseNotRunning` and `JobFailed` fire for every failed `immich-vm-heal` run. A NAS reboot fails some runs, and each failed Job stays for its 1 h TTL. In the 30 days to 2026-10-03 the two rules fired for 6 pods and 7 Jobs, while `ImmichVMHealJobFailing` never fired | both rules exclude the CronJob's pods and Jobs in namespace `immich`. This review found the change uncommitted in the worktree `heal-alert-exclude`, last touched 2026-09-08 |

| Alert | Expr | `for` | Severity |
|---|---|---|---|
| `ImmichGPURenderDown` | `immich_gpu_render_ok == 0`, which includes a GPU missing from the PCI bus | 8m | warning |
| `ImmichGPUHealGaveUp` | `immich_gpu_heal_giveup == 1` | 3m, to reduce pages from a value written before a reboot | critical |
| `ImmichGPUQSVProbeStuck` | `immich_gpu_qsv_stuck == 1` | 10m | warning |

| Gauge with no rule | Reason |
|---|---|
| `immich_gpu_qsv_ok` | the run after the hourly probe writes -1 over its result |
| `immich_gpu_virtiofs_ok` | a down mount drops the series that `NASLibraryMountMissing` reads |

| Test | Result |
|---|---|
| heal harness | all scenarios pass. 7 stderr fixtures change: 5 gain the `mktemp` error the old redirect hid, and the 2 `lock-unavailable` scenarios lose bash's own open error |
| mutants, scripts | 4 killed: the old `exec` form and the group without `2>/dev/null`, at both sites |
| `vmalert-tool unittest` v1.152.0, the vmalert version running in the cluster | each new rule is silent before its `for` ends and fires after it. A failed heal pod or Job in `immich` fires neither `PodPhaseNotRunning` nor `JobFailed`; a pod with the same name in another namespace still fires |
| mutants, rules | 10 killed: each exclusion removed, each exclusion widened to every namespace, each `for` shortened, each comparison inverted |

| Follow-up | Detail |
|---|---|
| `ImmichGPUHealGaveUp` and `ClusterIPHealGaveUp` | if the fault persists, each alert resolves and fires again after its 30-min restart window expires |
| `immich-gpu-heal.sh` | writes `qsv_stuck 0` on every path where the render node is down |

### 2026-10-03 — Heal watchdogs save their state before they act, and skip the action if the save fails

If `/var/lib` turns read-only or full, a watchdog cannot save its state file. On `126c7748` and earlier, `state_write` returns 0 anyway and no watchdog checks it, so each limit that reads the state file stops working:

| Watchdog | Limit lost | Result on `126c7748` |
|---|---|---|
| clusterip-heal | 3 restarts / 30 min cap | if the shared cooldown file stays writable, a k3s-agent restart every 6 min; if it does not, every 3 min |
| clusterip-heal-cp | cap and cooldown | `systemctl restart k3s` on the CP every 3 min |
| immich-gpu-heal | cap and cooldown | a `load-i915` restart every 3 min |
| node-isolation-heal L2 | 1 reboot / 24 h cap | reboots limited only by the 30-min uptime guard |

| Part | Behaviour now |
|---|---|
| `state_write` | returns 1 if the save fails |
| clusterip-heal, clusterip-heal-cp, immich-gpu-heal | save the incremented count before the restart and skip the restart if that save fails. After the restart command returns or times out, they save again. If that save succeeds, the next run measures the cooldown from that moment; if it fails, from the first save. A failed or timed-out restart counts toward the cap; before, only the CP's timeout path counted |
| node-isolation-heal | if the save before L1 or L2 fails, skips that action. A failed L2 save is a third reboot guard (`giveup 1`) |

| Failure | Alert that shows the skipped action |
|---|---|
| `/var/lib` read-only or full | the metric file stops changing too, so `NodeHealWatchdogStale` fires |
| only the state file fails | `ClusterIPHealWedged`, `NodeIsolationHealActing` or `NodeIsolationHealGaveUp`. **None for immich-gpu-heal**: no rule reads its gauges, a gap that predates this change |

| Test | Result |
|---|---|
| harness scenarios | 67 → 76: a failed save before the action, a failed save after it, a failed record-only save under `set -e`, and a clock that moves 200 s during a restart (success, failure and timeout) |
| mutants | 17 killed: each of the 5 guards replaced with `if false`, each of the 8 new `|| true` removed, each of the 3 saves after a restart deleted, and `|| true` put back in `state_write` |
| harness clock | the runner creates the shared cooldown file at `FAKE_NOW - 3600`. The scripts read its mtime with the real `stat`. If a script creates it, every scenario that reaches a cooldown check without its own mtime reports a cooldown from 19:55 UTC on 2026-10-03, 300 s before `FAKE_NOW` |

**Found, not fixed:** an `exec` with no command applies its redirects to the whole shell, so the journal loses every later stderr line of that run:

| File | Line |
|---|---|
| `clusterip-heal.sh` | `exec 9>>"$SHARED_RESTART_COOLDOWN" 2>/dev/null` |
| `node-isolation-heal.sh` | the same line in `do_l1` |

### 2026-10-02 — Monthly review: the 180-day secret rotation run end to end by the agent, Immich off the pooler, Loki sidecar probes back

This was the October monthly review, and also the quarterly automation audit. It covered the 180-day rotation that was due on 2026-10-01. For the first time the agent ran the whole rotation itself, merges included, on the operator's instruction. The method is now in the `secrets-rotation` skill, with new helpers in dotfiles (`bd266d6`, `51fe39a`, `5ecc336`).

**Rotation.** The batch covered the database passwords that were due (Blocky's PostgreSQL user is due 2026-12-05), the passwords of the Redis ACL users immich, paperless, blocky and admin, the CouchDB admin, the Authentik secret key and all nine OIDC client secrets. The check for each batch:

| Batch | Commits | Proof |
|---|---|---|
| MySQL: uptime-kuma, pricebuddy, home-assistant | `927b9db3` | MySQL showed sessions from each new pod |
| PostgreSQL: mealie, linkwarden, paperless, immich, n8n | `fd0048f5` | PgBouncer logged logins from each new pod's IP. The only failures came from the old paperless pod during its restart |
| CouchDB admin, three copies | `f93a6b43` | `_session` returned 200 on both nodes with the new value, and membership showed 2 of 2 |
| Redis immich, paperless, blocky, admin (the 2026-10-26 items done early) | `54b00722`, `c7446798`, `1517297a` | consumers connected as their user from each new pod. blocky resolved names on both LB addresses. Sentinel quorum was OK |
| Authentik database password and secret key | `0dbd6068` | every `authentik` Postgres session started after the change. Health returned 200 |
| OIDC: grafana, paperless, mealie, home-assistant, stirling-pdf, linkwarden | `617556ce` | Authentik PATCH returned 200, then each app restarted |
| OIDC: Immich and Audiobookshelf | none: a live update of each app's own database row | each row held the new value after its app restarted |
| OIDC: Cloudflare Access | none: a dashboard change | the operator pasted the secret. Cloudflare's **Test** then passed |

What the run taught, now written into the skill and into `docs/SECRETS_ROTATION.md`:

| Lesson | Detail |
|---|---|
| Redis passwords rotate in three overlapping passes | A single swap refuses every client between the Redis restart and the client's own restart. blocky needs Redis to start, and blocky serves DNS |
| A Redis replication restart leaves both pods `role:master` for about 50s | The sentinels kept the old master's dead IP until they restarted. `redis-restart.sh` now waits until the cluster settles |
| `ACL SETUSER <user> !<hash>` removes an old password from a running Redis | The last pass needed no restart. The ACL Secret is mounted with `subPath`, so `ACL LOAD` would re-read the old file |
| Changing the Authentik secret key only ends Authentik sessions | This holds since authentik 2023.6, per the official configuration docs |
| If `--tail=-1` is not given, `kubectl logs -l` returns only 10 lines per pod | The first "0 failed logins" check had read only 20 lines |
| An agent must not type a secret into a web form | For Cloudflare, the agent put the value on the clipboard and emptied the field. The operator pasted it. The first paste went into a field that still held the old value, and Authentik logged `Invalid client secret` |

**Fixed during the review:**

| Change | Commit |
|---|---|
| The Loki sidecar probes are back on: k8s-sidecar#531 is fixed in 2.10.0, and the chart ships 2.11.2 | `8b3d4e68` |
| The Loki sidecar gets 200m CPU and a startupProbe. At 50m its start took 84s, against a liveness limit near 90s. It now starts in 25s | `ff65f775` |
| immich-server connects to `main-postgres-rw` directly. Through the transaction-mode pooler, its startup advisory lock failed on every start (`you don't own a lock of type ExclusiveLock`), and the startupProbe killed it. A start now takes 11s | `14b84b59` |
| `backup-nightly-verify` no longer reports a false failure. It expected exactly 4 artifacts, but the job now validates one per PVC archive (17 last night) | dotfiles `bd266d6` |
| `NodeHealWatchdogStale` alerts if a heal-watchdog textfile stops updating for 25 minutes. The existing heal alerts fire only on the value `1`, so a dead writer went unseen. A 30-day backtest fired 0 times. `scripts/ansible-apply.sh` is deleted: nothing live called it | this commit |
| Image bumps from the trivy baseline. uptime-kuma moves to `2.5.5-slim-rootless`, which omits the bundled Chromium and MariaDB: fixable CRITICAL/HIGH 177/1661 → 8/127. The pricebuddy scraper moves to `v1.0.1` (22/224 → 0/12), the first patch tag upstream has published, so its two-part pin allowlist is gone. The trivy-scan init image moves from the stray `rancher/shell:v7.0.0` (kubectl 1.35, two minors behind) to `v0.8.2` (4/172 → 0/32), and a Renovate rule keeps it on v0. CouchDB stays on the chart default until the chart moves past 4.6.3 | this commit |
| `redis-master.sh` now logs in as the ACL user `admin`. Before, `info` and `exec` failed with `AUTH failed` | dotfiles `5ecc336` |
| Docs corrected: Actions jobs succeed again since 2026-10-01 (first green run 17:18Z); the 8472/udp rule names a source; the DB backups have no local age sweep; Grafana is LAN-only; the Alertmanager NetworkPolicy sources; the pooler's clients | this commit |

**Posture sweep.**

| Check | Result |
|---|---|
| Rootkits | the scans detected none on any node. The new scan warnings are package upgrades: `pacman -Qkk` shows no altered files |
| Kyverno | 0 fails |
| Certificates | 18 of 18 Ready |
| Database primaries | all on worker-node |
| Popeye | A (90) |
| trivy | 84 images; 248 CRITICAL and 3,522 HIGH fixable findings, the first recorded baseline. Uptime Kuma accounts for 177 of the CRITICALs |
| Immich memory since 2026-09-07 | ML peaked at 70% of 7Gi and immich-vm at 48% of its RAM. Neither crossed the 80% threshold, so the re-check row is closed |
| Upstream watches | n8n #25705 is closed, but its fix PR #27295 is unmerged, so the workaround stays. Stirling#6211 is still open |

Not caused by the review: at about 10:58Z a NAS firmware auto-update rebooted the NAS without first shutting down immich-vm. The `immich-vm-heal` CronJob started the VM again at 11:00, and the node was Ready by 11:01.

**Open, for the operator to decide:**

| Item | Detail |
|---|---|
| Redis ACL `user default on nopass ~* &* +@all` | **Fixed the same day** (`d0cd7938`): `default` holds the admin password, the RedisReplication sets `redisSecret`, replicas log in as `admin` (`masteruser`). Before the merge, a runtime `CONFIG SET masteruser/masterauth` on both pods let either pod follow the other. During the roll both pods reported `role:master` for about 13s. Afterwards the replica link was up, sentinel quorum passed, immich, paperless and blocky were connected, and an unauthenticated `PING` got `NOAUTH` |
| `timesyncd-metric`, `node_pkg_upgrade_success`, `crictl` prune | **Fixed the same day** (`95d38c65`). The upstream clock alerts replace the custom metric. The package metric file now carries a last-run timestamp. `NodePackageUpgradeStale` alerts on its age. The image prune runs `crictl --timeout=120s`. We did not use `imageMaximumGCAge`: the kubelet resets image age on restart, and 3 nodes reboot weekly. The image GC still has no failure notice. We accepted that, because the kubelet starts its own image GC at 85% disk usage |
| NAS firmware auto-update | it can stop immich-vm at any hour without a clean shutdown. **Accepted by the operator 2026-10-02**: the `immich-vm-heal` CronJob restarts the VM within 5 minutes |
| Watchdog metrics | **Fixed the same day.** `NodeHealWatchdogStale` (`deb48511`) catches a heal script that stops writing. node-exporter's systemd collector is on (this change). It reads the host's system bus through the read-only `/host/root` mount, so it needs no new hostPath. The scrape keeps only the `failed` state: about 1.2k series, against up to about 6k unfiltered. `NodeSystemdUnitFailed` and `NodeSystemdCollectorFailed` alert on it. Its first finding: 4 TPM NvPCR units on immich-vm failed at every boot or login since systemd 262. A drop-in now skips them there (`ConditionVirtualization=!vm`, `74fc16db`) |
| Shared shell helpers | **Fixed the same day (this merge).** `base_config` installs `node-script-lib.sh` (`textfile_write`, `state_write`, `ufw_chains_hash`); the 4 heal watchdogs, `firewall-preflight`, `k3s-wait-ready` and `ufw-heal-post-k3s` source it. A whole-script harness (67 scenarios, stubbed host commands) shows identical exit codes, output, metric and state files and restart/reboot calls before and after. Canary on worker-node-2 with the CP sync paused: the heal units ran clean, then a reboot ran `k3s-wait-ready` (16 s) and `ufw-heal-post-k3s` on the library, and both network gates passed. A first canary was void: a Renovate merge to main made the CP sync put main's scripts back mid-test |
| `agents/` snapshot | **Fixed the same day** (`2684a4b5`): the new helpers are allowlisted, `hyperframes-studio` is denylisted, and `--check` exits 0 |

### 2026-10-02 — daily Flux webhook EOF alerts; a Flux readiness alert that can fire

| Finding | Detail |
|---|---|
| What fails | A webhook pod resets a kept-alive connection as the API server sends a request on it. The API server reports EOF and does not retry an admission call, so one Flux dry-run fails. The next reconcile, a minute later, passes |
| How often | In 4.8 days k3s logged 54 resets ("Proxy error ... connection reset by peer") against Kyverno, CNPG, cert-manager and the VictoriaMetrics operator. Six of them hit a live call |
| Likely reason | controller-runtime webhooks close idle connections at 90s, the same limit as the API server's client. Kyverno closes them at 5 minutes, and why it reset first is not known |
| Ruled out | Kyverno did not restart. The failure times follow no schedule. The control plane also reset connections to webhook pods on its own node, so traffic between nodes is not needed |
| Alert filter | The flux-gitops Alert drops the EOF and connection-reset wording for any webhook. It also drops every cancelled health check, which the Flux 2.9.6 upgrade (`aca65a08`) caused. The 2026-09-29 filter (`6de3f590`) matched only Kyverno's "rejected ... unknown reason" wording, so EOF still reached Telegram |
| Backstop | `FluxControllerReconcileErrors` stayed at 0 through the 2026-10-02 failure: kustomize-controller v1.9.6 returns a nil error after a failed reconcile. kube-state-metrics now publishes `gotk_resource_info` for Kustomizations, HelmReleases, HelmCharts, GitRepositories and HelmRepositories. `FluxResourceNotReady` fires after 15 minutes at Ready=False or Unknown |

### 2026-09-29 — immich-vm VNC live on loopback; bot node keys have one copy

| Change | Detail |
|---|---|
| VNC on the NAS loopback | The fix in Git (`aba0768e`) does not reach the NAS by itself, because the heal watchdog does not check `<graphics>`. An in-place edit of the NAS definition changes only the two `listen` values, and a cold restart (`shutdown --mode acpi`, shut off in ~10 s) makes it live. Port 5900 no longer answers from the LAN. The node is Ready and the Immich server and ML pods are Running ~7 min after the start. The server fails its startup probe once on the cold VM. How to apply such a change and reach the console: [gpu-node/README.md](../apps/immich/gpu-node/README.md) |
| Bot node host keys | The bot's SOPS `known_hosts` keeps only the `github.com` keys (`3eb0d6a2`). `node-maintenance/lib/known_hosts` (`391fd839`) is the one copy of the node keys; the bot appends it at start. SSH from the bot to all four nodes passes with `StrictHostKeyChecking yes` |

### 2026-09-28 — Whole-repo review before going public: 209 findings, 198 fixed

Nine review agents read 737 of the 803 files at `8f78a8c8`, and seven fix agents fixed the
findings area by area. The review was part of the open-source prep plan, which left git in
`f1477f56`.

| Area | What changed | Commits |
|---|---|---|
| node-maintenance | Drift-heal removes the CP `kubectl proxy` unit. Every sync refreshes the Telegram token from its Secret, takes the maintenance lock and records the applied commit. A failed Telegram send writes a gauge, and an alert watches it | `17f60674` `2a09e2b0` `901f5722` `de137101` |
| node-maintenance | phase1 runs its preflight before `pacman -Syu`. A phase2 retry skips the workers it already finished, and phase2 alerts on an unreachable immich-vm and skips it | `badf6379` `7b9d596d` |
| node-maintenance | The firewall role sets UFW default policies only if they differ, and a rescued rule batch fails the run. The role deletes the no-source flannel 8472/udp rule. After a UFW `flush-all`, the healer restores portmap's three nat rules, with no k3s restart | `9e674eb7` `1bc2817c` `00e92313` `891751ea` |
| node-maintenance | The yearly SSH-key rotation installs and checks the new key before it removes the old one. The bot's read-only `agent-diag` key now reaches immich-vm | `17f60674` `445aefa3` |
| backups | Replication checks all 14 PVC archives (checksum and `tar -t`) and matches the count against pvc-backup's list. If one backup type fails, the other types still reach the NAS and the Job still fails. replication and pvc-backup no longer retry, because a retry after the source cleanup reported every backup as missing | `54b4069a` `dca36ccf` `527375a2` `ebf72957` |
| infrastructure | cloudflared egress on 7844 and 443 reaches public addresses only. The resource-limits exclusions apply only in the operator namespaces. CoreDNS `NodeHosts` drops the two global IPv6 entries | `0f65dbfa` `55478c1a` |
| monitoring | Four alert rules that could not fire now fire, and three that could never match are gone. Alertmanager 9093 admits only its client namespaces. Kyverno `resourceFilters` return to the chart defaults plus `flux-system` | `a0b68286` `228e19f7` `ac1a21b3` |
| monitoring | monitoring-configs waits for VMSingle health, and CoreDNS no longer waits on infrastructure-controllers. The Traefik Middlewares moved to `infrastructure/configs/traefik-middlewares` in two pushes, so a fresh cluster installs their CRD first | `10e08eb3` `71535f59` `a39dd523` |
| apps | The Telegram chat ID, the bot's allowed-user ID and the Home Assistant admin name moved into SOPS. The bot's exec bindings live in one list in `rolebindings.yaml` | `09c2abb6` `ab161f5c` `fa066ca3` |
| apps | immich upgrades use RetryOnFailure, so a failed upgrade never rolls back onto a migrated schema. The n8n, mealie and audiobookshelf setup Jobs fail on real errors. Home Assistant drops NET_RAW and NET_ADMIN | `aba0768e` `fa066ca3` `5f7058a7` |
| tooling | validate.yaml checks every tool download against its SHA-256. The secrets backup lists its archive before it deletes plaintext. `.claude/settings.json` denies force deletes and Secret reads. `setup-node.sh` takes the node role | `86d71b8e` `c31e5670` `d8d83e8a` `082832b0` `dfebaebd` `154e00b8` |
| docs | SECRETS_ROTATION restarts Redis pods one at a time by UID and rotates MySQL by `ALTER USER` through HAProxy, with no password on a command line. The node-maintenance token needs no manual refresh. The DR runbook suspends Flux during volume restores and applies CoreDNS before `flux bootstrap` | `5bbdeab4` `75ce6fc2` `3dd77ea6` `1d3ff3d0` `b7571489` `4ccb3986` |
| agent skills | 56 of 57 findings fixed. cluster-roll refuses an unmapped workload, and `pin.sh` parses the real MySQL pod name. Runbooks change live objects only through Git. The DB helpers keep passwords off the command line | `ea8b0e53` `06c4ac8d` `e7433112` `fbf8e18d` `36db2847` `beb9c4eb` `6aab6dc2` |

### 2026-09-28 — immich-vm's sshd listens on 65300 only

immich-vm's sshd still listened on port 22 as well as 65300, from a hand edit to
`/etc/ssh/sshd_config.d/10-port.conf` when the VM joined on 2026-07-10. The 2026-09-27 firewall
change had already deleted the UFW rule that allowed 22, and a connection test from the Mac on
the LAN failed. The
`hardening` role now writes that file with `Port 65300` only, on hosts that set
`sshd_port_dropin` (immich-vm). The other three nodes set the port in the main `sshd_config`, and
a second `Port` line for the same port would bind it twice. If sshd fails on immich-vm, use the
virsh console. The role's `sshd -t` now runs on every drift-heal, not only after a copy, so a
config that sshd rejects fails every run until someone fixes it.

### 2026-09-28 — three tokens rotated before the repo goes public

The pre-public secret scan read every ref GitHub serves, not only `main`: `gitleaks git
--log-opts=--all` on a mirror clone. `main` held the same 11 findings as the 2026-07-26 audit,
which judged each one rotated or decommissioned. Four more findings are in commits that only
`refs/pull/*` reach, from before the 2026-06-12 history rewrite. Two of those were working
credentials:

| Token | Where | Why it still worked |
|---|---|---|
| Cloudflare API token `dns_and_certs` (Zone.DNS edit on `h0melab.work`) | `.backup/QUICK_REFERENCE.md`, commit `7349f6cc`, 2025-10-07; 18 PR refs | cert-manager's SOPS file had not changed since 2025-10-06, so it held the same value. The rotation table's "2025-10-19" was never a rotation |
| Telegram bot token for @h0melab_alerts_bot | same commit | Alertmanager, Flux notifications and the backup job use it. Its file had not changed since 2025-10-07 |

The repo owner cannot delete PR refs, and the open-source prep plan keeps the repo rather than
recreating it, so rotation was the only fix. The operator made new values for both tokens, and for the
claude-telegram bot's token too, and saved each in 1Password. `scripts/rotate-token.sh` checked
each value with its issuer and wrote it into the SOPS files (`52ce08aa`). Cloudflare reports the
new token active. A test alert raised Alertmanager's Telegram send count with 0 failures, and
claude-telegram restarted with its new token. cert-manager first uses the new token at the
renewals due 2026-10-31. The procedure is section 6 of `docs/SECRETS_ROTATION.md`.

Two lessons. A scan of `main` alone missed both tokens. A rotation table's date can be wrong,
but a value is never newer than its SOPS file's `sops.lastmodified`.

### 2026-09-27 — firewall: no-source rules closed over IPv6; key-only SSH everywhere

Every node has a public IPv6 address. A UFW rule with no source address opens its port over
IPv6 too. Before this change, the firewall role only added rules, so these rules stayed open:

| Rule | Nodes | Now |
|---|---|---|
| 6443/tcp from any source | control plane | deleted. The LAN-only 6443 rule stays |
| 10250/tcp from any source | all four | deleted. Node-IP and pod-network rules cover every caller |
| 22/tcp from any source | immich-vm (build-time rule) | deleted |

`group_vars/all.yml` gains `ufw_rules_absent`, and the role deletes each rule in it. The role
skips its rule tasks while a fingerprint of the rule lists and the live rules is unchanged. The
new list is part of that drift fingerprint, so adding an entry makes the role run its rule tasks
again, even on a healthy node. If a rule is in both the list to add and the list to delete, a check
stops the Ansible run.

`99-hardening.conf` now sets three sshd options on every node. Before, only immich-vm lacked them:

| Option | immich-vm before | Every node now |
|---|---|---|
| `PasswordAuthentication` | `yes` (OpenSSH default; its `sshd_config` had no line) | `no` |
| `KbdInteractiveAuthentication` | `no` (`99-archlinux.conf`) | `no` |
| `PermitRootLogin` | `prohibit-password` (default) | `no` |

Anonymous requests to the API server and the kubelet return 401, before and after the change.

### 2026-09-27 — skills, helpers and rules copied into `agents/`

`agents/` now holds a read-only copy of the operator's agent setup, for readers of the repo.
The operator keeps the original files in a separate dotfiles repository, and no tool loads `agents/`.

| Path | Content |
|---|---|
| `agents/skills/` | the skills and `_shared/` helpers named in `agents/sync/allowlist.txt`, byte for byte |
| `agents/rules/AGENTS.global.md` | a byte copy of `~/.codex/AGENTS.md` |
| `agents/rules/CLAUDE.global.md` | a hand-edited export of `~/.claude/CLAUDE.md`; line 1 records the source's sha256 |
| `scripts/sync-agents.sh` | `--update` refreshes the copies. `--check` reports copies that differ from dotfiles, gaps in the allowlist, forbidden entries, secrets and private terms |

The monthly review runs `--check`. `renovate.json` ignores `agents/**`, and the two pre-commit
hooks that rewrite files skip the byte copies. This was part of the open-source prep plan, which
left git in `f1477f56`.

### 2026-09-26 — node-maintenance moved out of `docs/`

| From | To |
|---|---|
| `docs/scripts/node-maintenance/` | `node-maintenance/` |
| `docs/scripts/*.sh`, `docs/worker-node-post-install.sh` | `scripts/` (`scripts/worker-node-post-install.sh` deleted in `12025040`) |
| `docs/scripts/runbooks/authentik-passkey-rollback.md` | `docs/runbooks/` |

Only the control plane clones the repo. Its installed sync script calls `install.sh` by its old
path, so the move ships in two commits:

| Commit | Change |
|---|---|
| A | moves the tree, leaves a symlink `docs/scripts/node-maintenance → ../../node-maintenance`, and points `lib/sync-from-git.sh` at the new path. The old installed script follows the symlink and installs the new one |
| B | deletes the symlink after the control plane shows the new sync script installed |

`renovate.json` now ignores `node-maintenance/**`. Renovate never read the folder before, because
it sat under the ignored `docs/**`. Entries below this one keep the old path. This was part of the
open-source prep plan, which left git in `f1477f56`.

### 2026-09-26 — Kernel 6.18.54, k3s v1.36.3 → v1.36.4 → v1.37.0, and a certificate rotation that broke `kubectl exec`

**The certificate rotation.** The operator ran `sudo k3s certificate rotate` on the control plane,
W1 and W2 while k3s was running. The command expects k3s to be stopped first. It moves the leaf
certificates aside (the certificates issued to each component, as opposed to the certificate
authority that signs them), and k3s writes replacements only when it next starts. The running API server
therefore lost `/var/lib/rancher/k3s/server/tls/client-kube-apiserver.crt`. Every call from the API
server to a kubelet failed, which broke `kubectl logs`, `exec` and `port-forward` across the cluster.

| Check | Result during the fault |
|---|---|
| API server `/readyz` | `ok` |
| Node Ready, all four nodes | `True` |
| ClusterIP probes (requests through the cluster's internal service addresses) | passed |
| `kubectl logs` | `open .../tls/client-kube-apiserver.crt: no such file or directory` |

Only a call from the API server to a kubelet showed the fault.

The first manual phase1 run failed on it with `exit=2` and rebooted nothing: before it upgrades
anything, it adds an Alertmanager silence through `kubectl exec`. The rotation left the
certificate authority unchanged (`k3s-server-ca@1759844691`). So `sudo systemctl restart k3s` on the
control plane made k3s write new leaf certificates, and `kubectl logs` worked again. The k3s agents on W1
and W2 kept the certificates they had loaded in memory. The phase2 reboot of each worker restarted
its agent, which wrote new ones. Each kubelet's `:10250` certificate then showed a `notBefore` from
that reboot.

**OS upgrade.** The second phase1 run completed. All four nodes moved from `6.18.53-1-lts` to
`6.18.54-1-lts`. Phase2 reported `failed=0` on every host.

**k3s patch, v1.36.3 → v1.36.4.** The `stable` channel named v1.36.4. The `k3s-upgrade` skill
checked the new program file against its published sha256 checksum and copied it to all four nodes.
The rolling restart, one node at a time, then started the new version. The `pre-k3s-v1.36.4` checkpoint matched after the
restart: no unhealthy pods and Flux 7/7.

**k3s minor, v1.36.4 → v1.37.0.** The `latest` channel named v1.37.0. The skill ran the same steps.
Checks before staging:

| Check | Result |
|---|---|
| k3s v1.37.0 release notes | name no removed flag or config key that this cluster uses |
| Kubernetes 1.37 "ACTION REQUIRED" notes | none apply. SELinux is not in `/sys/kernel/security/lsm` on any node, and no node kernel lists `selinuxfs`. The API server serves only `scheduling.k8s.io/v1`. `kubelet.yaml` does not set `eventRecordQPS` |
| `apiserver_requested_deprecated_apis` | no series carries a `removed_release` label (the label names the release that removes a deprecated API that a client still calls) |
| Datastore | embedded SQLite. `sqlite3 .backup` copied it to `/var/lib/rancher/k3s/server/db/state.db.pre-v1.37.0` (root, 0600, `integrity_check` = ok) |

The copy exists because the old binaries were already deleted. The `k3s-upgrade` skill treats a
minor-version downgrade as a restore from backup, not a binary swap.

| After activation | Result |
|---|---|
| Kubelet version, all four nodes | `v1.37.0+k3s1` |
| `pre-k3s-v1.37.0` checkpoint | matched |
| Unhealthy pods | 0 |
| Flux Kustomizations | 7/7 Ready |
| Firing alerts | Watchdog only |

**W1 leftovers removed.** Three files from a k3s server install dated 2025-12-31 remained on W1:

| File | State | Why it went |
|---|---|---|
| `/etc/systemd/system/k3s.service` | disabled, never active | W1 runs `k3s-agent.service` |
| `/etc/systemd/system/k3s.service.env` | empty | belonged to the unit above |
| `/usr/local/bin/k3s-uninstall.sh` | server uninstaller | if an operator runs it on W1, it deletes `/etc/rancher/k3s` and `/var/lib/kubelet` on a working agent |

`k3s-image-gc.service` and `k3s-wait-ready.service` name `k3s.service` only in `After=`. Both
units already run on W2 and immich-vm, where no `k3s.service` exists. `k3s-agent-uninstall.sh` stays.

**CI follows the cluster version.** `KUBERNETES_VERSION` in `.github/workflows/validate.yaml` and the
default in `scripts/ci/helm-render-check.sh` moved 1.36.3 → 1.37.0. `yannh/kubernetes-json-schema`
publishes `v1.37.0-standalone-strict`. The account had used its GitHub Actions minutes, so every gate
ran locally:

| Gate | Result |
|---|---|
| kubeconform, 7 roots | 552 resources, 0 invalid, at both 1.36.3 and 1.37.0 |
| helm-render at 1.37.0 | 12 charts render |
| yamllint, shellcheck (46 scripts), sops-check, init-resources, image-pin, gitleaks dir | all exit 0 |

The first local kubeconform run reported `0 resource found` and exited 0. The script passed it a
`mktemp` path, and kubeconform skipped that file because it has no extension. CI sends the rendered
manifests straight to kubeconform on standard input, with no file in between, so the local copy
now does the same. If image-pin passes, it prints nothing. A copy
of `apps/paperless-ngx/deployment.yaml` with its tags set to `:latest` made it exit 1.
