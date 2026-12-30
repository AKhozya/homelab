---
name: backup-restore-drill
description: Use for the MONTHLY single-DB test restore (to a scratch namespace, or for PostgreSQL and MySQL to a local container on the Mac) or the QUARTERLY full DR drill (to spare hardware) from the BACKUP_STRATEGY.md checklist, or when asked to "test restore", "verify backups actually restore" or "DR drill". The prod cluster is never a restore target. Captures evidence.
user-invocable: false
---

# Backup restore drill

Authoritative mechanics: `docs/disaster-recovery/README.md` (every restore command, secret decrypt, restore ordering) + `docs/BACKUP_STRATEGY.md` (backup schedule, checklist). This skill = drill orchestration + safety rails + evidence; do NOT restate the runbook.

## Hard rails

- **Scratch namespace only** (`drill-<engine>-<date>`); the user deletes it afterwards. One exception: on the Mac, PostgreSQL and MySQL restore into a local container (monthly step 2). NEVER restore over `databases`/app namespaces — single env = prod.
- **No app cutover.** Drill validates data, not traffic. Don't repoint Services/apps at drill DBs.
- Backups live on NAS `…/backups/homelab` (rsyncd, uid=akhozya, readable no-sudo); the worker-node → NAS replication has no second copy. Recency is by **NAME not mtime** (memory `[[reference_nas]]`).
- Verify the dump BEFORE restoring: SHA-256 + tar-list (recipe in `[[reference_nas]]`); a partial dump restoring "successfully" = false confidence.

## Monthly — one-DB test restore

1. Find the last monthly restore. This prints its heading, even if the 3-month trim deleted the entry:
   ```bash
   git log -p --format= -G '^### .*Monthly restore drill' -- docs/HOMELAB_HISTORY.md |
     grep '^+### .*Monthly restore drill' | sort -r | head -1
   ```
   Take the engine after it in this order: PG → MySQL → CouchDB → PVC. If it prints nothing, start with PG.
2. Fetch latest dump from NAS, checksum-verify.
   **From the Mac, restore PostgreSQL or MySQL into a local container instead of steps 3 and 5.** The Claude Code rules
   deny `kubectl delete namespace`, so an agent cannot remove a scratch namespace. If Docker is not running, start it with
   `~/.rd/bin/rdctl start --no-modal-dialogs`, and shut it down after the drill. The dumps are production data, so
   put `--host "unix://$HOME/.rd/docker.sock"` in every `docker` call: an inherited `DOCKER_HOST` or `DOCKER_CONTEXT` can
   name a remote machine, and `--host` overrides both. The client is in `~/.rd/bin`: if the shell does not find `docker`, add that folder to
   `PATH`.

   PostgreSQL (on 2026-12-22 all seven databases took 29 s):

   | Setting | Why |
   |---|---|
   | the image that `infrastructure/configs/databases/postgres/cluster.yaml` pins, started with `docker run --rm --network none` | same server version and extensions as production, and no way to reach it |
   | `initdb -E UTF8 --locale=C.UTF-8` | if `initdb` selects `SQL_ASCII`, linkwarden's ICU collation fails |
   | `--shm-size 1g` | if the container has Docker's default of 64 MB, immich's `clip_index` build fails |
   | one `createdb` per dump, then `pg_restore --no-owner --no-privileges` | the scratch server has no app roles |

   MySQL: extract the archive, then run this from the homelab repo. `<dump-dir>` is the extracted directory that holds
   the `.sql` files:

   ```bash
   ~/.agents/skills/backup-restore-drill/scripts/mysql-local-restore.sh \
     "$(yq '.spec.mysql.image' infrastructure/configs/databases/mysql/cluster.yaml)" <dump-dir>
   ```

   It restores each database into the container `drill-mysql`, prints the commands that read and delete the data, and
   exits 1 if a restore fails. The app users do not exist there, so read the tables as root. A view whose definer is an
   app user returns an error. On 2026-12-24 the script restored two sample databases, dumped with the backup job's
   `mysqldump` options. No drill has restored a dump from the NAS with it yet.
   If you edit the script, run `mysql-local-restore-selfcheck.sh` beside it.

   Run step 4 against the container. Then stop the container, delete the dump and the extracted files, and record the evidence (§ Evidence).
3. Scratch restore: spin minimal single-instance DB pod in the drill ns (plain container, NOT operator CR — no CNPG/Percona churn), load dump.
   Every Kyverno ValidatingPolicy in `infrastructure/configs/kyverno-policies/` runs in Deny.
   No policy excludes the scratch ns. If the ns or pod misses any row below, Kyverno rejects the pod:

   | Policy | What the drill needs |
   |---|---|
   | `require-networkpolicy` | at least one NetworkPolicy in the drill ns, created before the pod (a deny-all ingress + egress NP fits: the drill needs no traffic) |
   | `require-non-default-serviceaccount` | a dedicated ServiceAccount |
   | `require-labels` | an `app` or `app.kubernetes.io/name` label |
   | `require-resource-limits` | cpu + memory limits on every container, init included |
   | `require-non-root`, `require-readonly-rootfs`, `require-seccomp-runtimedefault`, `require-drop-all-capabilities`, `disallow-privilege-escalation` | `runAsNonRoot` with the image's DB uid, `readOnlyRootFilesystem: true` plus emptyDir mounts for the data dir, socket dir and `/tmp`, `seccompProfile: {type: RuntimeDefault}`, `capabilities.drop: [ALL]`, `allowPrivilegeEscalation: false` |
   | `disallow-latest-tag` | a pinned image tag |

   `runAsNonRoot` also means the DB process cannot write a root-owned emptyDir. Set the pod-level
   `securityContext.fsGroup` (and `runAsUser`/`runAsGroup`) to the image's DB ids, so the kubelet
   makes the emptyDir mounts group-writable. The mount point itself stays root-owned. PostgreSQL's
   `initdb` must own its data dir. So keep `PGDATA` in a subdirectory of the mount. For `postgres:18`,
   mount the emptyDir at `/var/lib/postgresql`: the image's default `PGDATA`,
   `/var/lib/postgresql/18/docker`, is already a subdirectory. Do not mount at
   `/var/lib/postgresql/data`: with the default `PGDATA`, the image's entrypoint stops with an
   error (read in the upstream Dockerfile and entrypoint, not run here).

   | Image (variant checked in its upstream Dockerfile) | uid:gid |
   |---|---|
   | `postgres:18.7-bookworm` (Debian; the Alpine variants use other ids). Match the major version that `infrastructure/configs/databases/postgres/cluster.yaml` pins | 999:999 |
   | `mysql:8.4-oracle` | 999:999 |
   | `couchdb:3.4.3` | 5984:5984 |
4. Validate: row/doc counts vs source (`SELECT count(*)` on 2-3 biggest tables / `_all_dbs` doc counts), schema present, one known-recent record exists (proves dump fresh, not stale husk).
5. Ask the user to delete the drill namespace: agents may not delete one (step 2). Give them the exact name, and confirm that it is gone. Record evidence.

## Quarterly — full DR drill

Follow `docs/disaster-recovery/README.md` § Full Recovery on **spare cluster/hardware ONLY** — it restores secrets into real namespaces and bootstraps Flux, so it can never run against the prod cluster (scratch namespaces are the monthly-drill tool, invalid here). Order: secrets decrypt (age key from 1Password) → secrets BEFORE Flux bootstrap → per-engine restores → app-level spot checks (login page, one recent record). No cutover of prod traffic.

## Quarterly — Executor rebuild drill

Executor's volume has no backup: the recovery is a rebuild from Git, `apps/executor/README.md` and 1Password. Each quarter, rebuild an isolated instance on Rancher Desktop from a fresh checkout of `main`, with no scratchpad file:

1. Bring up an empty instance and set up its owner with `apps/executor/drill/README.md` (this covers rebuild steps 4–6).
2. Run rebuild steps 8 and 9 of `apps/executor/README.md` against the drill, with a throwaway bot account and the drill's own copies of all five apps. Never change production in this drill.
   - The owner enters the Exa and Context7 keys from 1Password, and the temporary key that the drill README asks for. Never use or delete the production key `executor-homelab`.
   - The owner deletes that temporary key at tear-down.
   - Deploy agentic-coding-school and superlogical and read their tool lists. If the owner joins the drill, sign their accounts in as the drill README says. Otherwise leave them signed out: each sign-in leaves an upstream grant that neither service lets the owner revoke.
   - Re-read the tools on Percy's lists for agentic-coding-school, superlogical and Context7 (step 4 of "Recreate the state by API" in `apps/executor/drill/README.md`), and report each tool that can now create, change, delete or send anything. This read is the drill's only contact with production. A change to `percy` that it calls for goes in a separate PR after the drill, never in the production dashboard during it.

   If `BETTER_AUTH_URL` names production, the dashboard refuses a browser on `localhost` (the drill README's OAuth sign-in step is the exception), so use the calls in "Recreate the state by API" in `apps/executor/drill/README.md`. Skip step 10's Mac sign-ins and searches: the Mac clients point at production. Create the bot's connection through the API with a fresh UUID as its `id` (`uuidgen | tr A-Z a-z`), and pass that UUID to `check-connection.mjs --connection` in step 3. A `PASS` confirms that Executor accepts the supplied UUID in the connection URL.

   | Production step uses | The drill uses |
   |---|---|
   | `https://executor.h0melab.work` as `--url` and API base | `http://localhost:14400`, the drill's port-forward. `check-connection.mjs` then names the production resource but sends every request to the port-forward |
   | the Mac clients' registrations | none: leave them pointing at production |
   | a person approving the device code in a browser | the API, because a browser on `localhost` fails the origin check. `POST /api/auth/sign-in/email` as the bot sets the session cookie; keep it, and send it with `POST /api/auth/device/decide`, body `{"user_code":"<code>","accept":true}`. Send the header `Origin: https://executor.h0melab.work` with both requests |

3. Pass: `check-connection.mjs` on the drill's bot connection, the acceptance check of step 10, prints `PASS`. Fix each gap in the README before the next drill, then tear the drill down.

## Evidence (mandatory — a drill without a record didn't happen)

Add an entry at the top of the changelog in `docs/HOMELAB_HISTORY.md`. Head a monthly drill `### <date> — Monthly restore drill: <engine>`, because step 1 searches for that heading. Record:

- date and engine(s)
- dump filename + SHA
- validation counts
- wall time
- anything broken

A failed drill = incident:

1. Root-cause via `/k8s-diagnostics`.
2. Fix the backup chain.
3. Re-drill.
