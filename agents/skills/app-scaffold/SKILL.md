---
name: app-scaffold
description: 'Use when adding or editing an app in the homelab K3s cluster: namespace bootstrap order, files outside apps/<app>/, pod-spec defaults, ingress middlewares, dual ingress (internal + Cloudflare Tunnel), NetworkPolicy, SOPS, Kyverno, image pinning, OIDC. Also when setting or raising CPU/memory requests or limits, on OOMKilled or CPU throttling, or when enabling HA (2+ replicas) on any homelab workload.'
user-invocable: false
---

# App Scaffold Skill

## When to Activate

- Adding new app under `apps/<app>/`
- Modifying ingress, NetworkPolicy, secrets, or resource limits on existing app
- Refactoring app deployment manifests
- Setting or raising requests or limits, an OOM kill or CPU throttling, on any homelab workload → `reference-resources.md`
- Running a homelab workload with 2 or more replicas → `reference-replicas.md`

## Required files per app

```
apps/<app>/                   # all manifests in ONE flat dir (single-env; F-13 collapsed base/staging)
├── kustomization.yaml        # sets `namespace: <app>`; lists every file; `components: [../components/allow-dns-egress]` for DNS
├── namespace.yaml            # ns = bare app name
├── serviceaccount.yaml
├── deployment.yaml           # or statefulset.yaml
├── service.yaml
├── storage.yaml              # PVCs
├── networkpolicy.yaml        # MANDATORY for every ingress
├── ingress.yaml              # internal Traefik only — tunnel is central, see Ingress conventions
├── certificate.yaml          # cert-manager → <app>-tls-secret
├── <secret>.yaml             # SOPS-encrypted
└── *-provision-job.yaml      # one-shot jobs (ttlSecondsAfterFinished + force annotation)
```

Canonical example: `apps/mealie/` (Postgres through PgBouncer, OIDC, Cloudflare Tunnel, a provisioning Job). For the rollout order of a new app, read the executor commits `aa315360` → `16ecf429` → `b535e5f7` → `53e3bdc9` (§ Bootstrap order).

## Ingress conventions

- **Middlewares** (set on every ingress, ordered):
  ```yaml
  traefik.ingress.kubernetes.io/router.middlewares: traefik-redirect-https@kubernetescrd,traefik-security-headers@kubernetescrd,traefik-rate-limit-standard@kubernetescrd,traefik-csp-inline-enforced@kubernetescrd
  ```
- **CSP** (`infrastructure/configs/traefik-middlewares/csp-middleware.yaml`):

  | Chain token | Policy | Use |
  |---|---|---|
  | `traefik-csp-inline-enforced` | `script-src 'self' 'unsafe-inline'`, no `unsafe-eval` | default for a new app. An ingress that names no CSP middleware gets no CSP |
  | `traefik-csp-permissive-enforced` | adds `'unsafe-eval'` (eval/wasm) | only if the app needs eval or wasm |
  | `traefik-csp-strict-enforced` | also drops inline | to tighten |

  If an app needs eval or wasm, **browser-verify that first** — read the live DevTools console under a report-only header. CSP violations appear only there: no middleware sets `report-uri`, so none reach Loki. Per-app verdicts + deep gotcha: memory `project_csp_rollout.md`.
- **Rate limits** (via middleware): `rate-limit-standard` default; `rate-limit-high-frequency` for immich/home-assistant; **none on authentik** (auth flow breaks).
- **Dual access** (internal + Cloudflare Tunnel): internal = this Traefik Ingress; external = the same hostname in both keys of the SOPS file `infrastructure/configs/cloudflare/cloudflared-config-secret.yaml` (§ Files outside `apps/<app>/`) + a `cloudflare-tunnel` NetworkPolicy ingress from-block. **NOT** a second Ingress manifest.
- **Namespace**: bare app name (e.g. `immich`). (`traefik-` prefixes a *middleware* namespace, not the app ns.)

## NetworkPolicy invariants

- **Every Ingress needs a NetworkPolicy rule that admits it**: a `traefik` from-block on the container port, plus a
  `cloudflare-tunnel` from-block if the app is reachable from outside. No tool checks that rule:

  | Check | What it catches | What it misses |
  |---|---|---|
  | Kyverno `require-networkpolicy` | a matched workload create or update in a namespace with no NetworkPolicy | whether any rule admits the Ingress |
  | `_shared/np-coverage.sh` | in a namespace that already has a NetworkPolicy: a running pod on the pod network that no policy selects, and a policy that selects no pod | whether the selecting policy admits the Ingress |
  | review against `.claude/review-invariants.md` | a missing or wrong from-block | — |

- **Use container port, not service port** in `ports:` block. Service port mapping doesn't apply to NP.
- Egress: explicit allow for DB proxies, OIDC (authentik), webhooks. DNS comes from the shared `apps/components/allow-dns-egress` component in the app's kustomization, not a per-app DNS block (`.claude/review-invariants.md`).
- See `/networkpolicy-helper` for templates.

## Secrets

- **SOPS-encrypted only**. No plain Secrets in repo.
- Postgres app user, all under `infrastructure/configs/databases/postgres/` (copy the mealie files):

  | File | Content |
  |---|---|
  | `<app>-db-user.yaml` | SOPS Secret `<app>-db-user` in `databases`, type `kubernetes.io/basic-auth` (`username`, `password`), label `cnpg.io/reload: "true"` |
  | `cluster.yaml` | a `managed.roles[]` entry (`ensure: present`, `login: true`, `passwordSecret.name: <app>-db-user`). The labelled Secret alone creates no role (error 42704: memory `gotchas.md` "CNPG roles must be in cluster.yaml managed.roles") |
  | `<app>-database.yaml` | a CNPG `Database` CR (`cluster.name: main-postgres`, `name` and `owner` = the role) |
  | `kustomization.yaml` | both new files |

- MySQL: no Percona `User` CR exists. Create the user by hand with SQL (`CREATE USER` + `GRANT`) through `db-operations/scripts/mysql-exec.sh <db> -`, with the SQL on stdin so the password stays out of argv. Add its `CREATE DATABASE`, `CREATE USER` (with a placeholder password) and `GRANT` lines to `docs/disaster-recovery/mysql-create-dbs.sql`, so a rebuild recreates all three.
- **DB username = app name** for a new app. Existing exceptions:

  | App | Exception |
  |---|---|
  | paperless-ngx | Postgres role `paperless` |
  | linkwarden | role `linkwarden`, but its Secret is `linkwarden-db-app-user` |
  | home-assistant | MySQL user `homeassistant` |
  | uptime-kuma | MySQL user `uptimekuma` |

## Pod spec defaults

Copy them from `apps/mealie/deployment.yaml`. Kyverno rows are Deny ValidatingPolicies in `infrastructure/configs/kyverno-policies/`; CI rows are gates of `scripts/ci/check-manifest-conventions.sh`.

| Field | Value | Enforced by |
|---|---|---|
| pod label `app` (also the selector) | `<app>` | Kyverno `require-labels` (accepts `app` or `app.kubernetes.io/name`) |
| `serviceAccountName` | the app's own ServiceAccount | Kyverno `require-non-default-serviceaccount` (Deployments, StatefulSets, DaemonSets) |
| `automountServiceAccountToken` | `false`; `true` only if the app calls the API server (homepage, claude-telegram) | convention: every app Deployment sets it |
| `priorityClassName` | `homelab-standard`; `homelab-critical` is for services that others depend on (blocky, authentik) | convention |
| `revisionHistoryLimit` | `2` | CI `deployment-revision-history` |
| pod `securityContext` | `runAsNonRoot: true`, `seccompProfile.type: RuntimeDefault` | Kyverno `require-non-root`, `require-seccomp-runtimedefault` |
| each container's `securityContext`, init included | `allowPrivilegeEscalation: false`, `capabilities.drop: ["ALL"]`, `readOnlyRootFilesystem: true` | Kyverno `disallow-privilege-escalation`, `require-drop-all-capabilities`, `require-readonly-rootfs` |

**Jobs.** A Job sets `ttlSecondsAfterFinished` and the annotation `kustomize.toolkit.fluxcd.io/force: enabled` (CI `job-ttl-and-force`). Its pod template carries its own `app` label, such as `app: mealie-user-provision`. If neither `app` nor `app.kubernetes.io/name` has a non-empty value, `require-labels` denies the pod in an app namespace, a Job's pod included.

**Job egress.** If the app's NetworkPolicy selects `app: <app>`, it does not select the Job's pods. The `allow-dns-egress` component also skips Job pods. If a Job needs restricted egress, give it its own egress NetworkPolicy. Select the pods by `batch.kubernetes.io/job-name: <job>`, and allow DNS plus every destination the Job reaches, such as the app's container port or Postgres. `.claude/review-invariants.md` lists which Jobs have one. It also lists the Job left without one on purpose (`mealie-user-provision`), because it installs packages from the internet when it runs.

**Kyverno exceptions.** If an image cannot run as non-root or with a read-only root filesystem, add the namespace to the policy's `matchConditions` exclude list (`require-non-root-vp.yaml`, `require-readonly-rootfs-vp.yaml`). That removes the guard for the whole namespace, so first try the image's rootless variant or an `emptyDir` for each written path. Read `.claude/review-invariants.md` § securityContext / PSS first.

## Resource limits (Kyverno enforces)

- **Every container** (init included) needs `resources.limits.{cpu,memory}` + `resources.requests.{cpu,memory}`. Kyverno `require-resource-limits` Enforce (post-2026-05-23) covers BOTH `containers` and `initContainers`.
- Init sizing numbers (busybox/alpine/curl req→lim) → `reference-app-patterns.md` § Init container sizing rule of thumb. For any other sizing, and before you raise a limit on a running workload, read `reference-resources.md`: a raised limit that the namespace quota rejects can leave the app with no pod.
- **`readOnlyRootFilesystem: true`** required → mount `/tmp` as `emptyDir` volume.
- gunicorn app + RoRFS: set `GUNICORN_CMD_ARGS=--no-control-socket` (gunicorn ≥25.1.0 control-socket hang) → `reference-app-patterns.md` § gunicorn + readOnlyRootFilesystem.

## Probes — slow-starting apps need startupProbe

Apps with cold-start >30s (Django+migrations, Rails+migrations, Spring Boot, Authentik server, Postgres bootstrap, Mongo replica): use `startupProbe`, NOT a bumped liveness `initialDelaySeconds` (tight value → CrashLoopBackOff on rolling updates while OLD pod stays healthy). Worked YAML + paperless incident (6cdc44a2) → `reference-app-patterns.md` § Probes.

## Image pinning

- **`major.minor.patch-variant`** required. Floating tags drift silently.
- Kyverno only blocks `:latest`/no-tag — pin manually. (Float-gap why + audit: repo `scripts/ci/image-pin-audit.sh`, memory `gotchas.md` "Image-pin gap".)
- Authentik: `imagePullPolicy: Always` (upstream re-publishes same tag).
- CNPG main cluster image: current pin in `infrastructure/configs/databases/postgres/cluster.yaml` (renovate-bumped — don't copy from here). Helpers can float `18-*-trixie`.

## OIDC/SSO

App integrates SSO via authentik OIDC provider → `reference-app-patterns.md` § OIDC/SSO. Covers provider/application/group binding, `OIDC_ISSUER` shape, confidential vs PKCE clients, the redirect_uri-must-match-real-host footgun (F-43, `_shared/oidc-verify.sh`), and the HACS-style init-container release-zip install (Home Assistant `oidc-auth-install`).

## Bootstrap order (new namespace)

The `apps` Kustomization owns `apps/<app>/namespace.yaml` and depends on `infrastructure-configs`. Three ordering rules follow. In each row, merge the first column and wait until Flux has reconciled it, then merge the second:

| Must merge first | Before | Because |
|---|---|---|
| namespace, ServiceAccount and NetworkPolicy (`apps/<app>/kustomization.yaml` with only those, plus the entry in `apps/kustomization.yaml`) | the workload | `require-networkpolicy` denies a workload in a namespace with no live NetworkPolicy. Flux dry-runs the whole apply set before it applies any of it, so a NetworkPolicy in the same set does not count |
| the namespace (the row above) | anything `infrastructure-configs` applies into the app namespace: the `resource-governance` files, a claude-telegram RoleBinding | `infrastructure-configs` fails with `namespaces "<app>" not found` until `apps` creates the namespace, and `apps` waits for `infrastructure-configs` |
| the DB role, Secret and `Database` CR (§ Secrets) | the workload that connects | the app's first start needs its database |

Executor's rollout followed these rules:

| Commit | Content |
|---|---|
| `aa315360` | namespace, ServiceAccount, NetworkPolicy without ingress |
| `16ecf429` | Secret, PVC, Deployment, Service |
| `b535e5f7` | resource governance, the restore pre-create |
| `53e3bdc9` | Ingress, Certificate, Traefik, tunnel and Uptime Kuma paths |

Executor opened its ingress last only because of its owner guard (`apps/executor/README.md`). A normal app may ship the Ingress with the workload.

## Files outside `apps/<app>/`

Find the existing entries by searching for `mealie` (or another app with the same needs) in each file.

| If the app | File | Change |
|---|---|---|
| always | `apps/kustomization.yaml` | add `<app>` |
| always | `infrastructure/configs/resource-governance/<tier>-tier/<app>.yaml` + the tier list in its `kustomization.yaml` | a LimitRange and a ResourceQuota for the namespace (copy `small-tier/mealie.yaml`). Bootstrap order applies |
| has an Ingress | `infrastructure/controllers/traefik/networkpolicy.yaml` | an egress rule to the app namespace on the container port |
| has an Uptime Kuma monitor | `apps/uptime-kuma/networkpolicy.yaml` | the container port in the "App probes" egress list, if it is not there yet. Create the monitor itself in the Uptime Kuma UI: MySQL holds monitors, not git |
| is reachable through Cloudflare (a public hostname or a Workers VPC Service) | `infrastructure/configs/cloudflare/networkpolicy.yaml` | an egress rule to the app namespace on the container port |
| is reachable through WARP at a LoadBalancer IP | `infrastructure/configs/cloudflare/networkpolicy.yaml` | two egress rules on the container ports: an `ipBlock` for the LoadBalancer IP and a namespace selector for the pod. Copy the rustdesk rules |
| has a public hostname | `infrastructure/configs/cloudflare/cloudflared-config-secret.yaml` (SOPS) | the same hostname and service in both keys. A cloudflared pod sends `config.yaml` to Cloudflare when it starts. The hourly `cloudflared-route-sync` job compares Cloudflare with `tunnel-config.json`. A VPC-only app such as executor has none: its VPC Service lives in the Cloudflare account |
| uses Postgres | `infrastructure/configs/databases/postgres/` | § Secrets. The Postgres NetworkPolicy already admits every namespace of the `apps` Kustomization |
| uses MySQL or Redis | `infrastructure/configs/databases/mysql/networkpolicy.yaml`, `infrastructure/configs/databases/redis-ha/networkpolicy.yaml` | the namespace in the `from` list of the port it uses (Redis has one list for 6379 and one for 26379) |
| has a PVC | `infrastructure/configs/backup/pvc-backup-cronjob.yaml` `CRITICAL_PVCS`, and `PVC_EXPECTED` in `infrastructure/configs/backup-replication/cronjob.yaml` | if the PVC holds state to keep, add it to `CRITICAL_PVCS` and set `PVC_EXPECTED` to the new entry count. pvc-backup reads `/mnt/k8s-storage` on worker-node, so the PV must live there. If it needs no backup, add it with the reason to "Excluded by design" in `docs/subsystems/backup-restore.md` |
| has a Secret that the restore must apply before Flux runs | `.backup/secrets-backup.sh`, `.backup/secrets-restore.sh` | a backup and a restore line for each such Secret. The restore creates the namespace before it applies them |
| has no Secret in `secrets-restore.sh`, for example because Flux applies all its application Secrets from SOPS (rustdesk, executor) | `.backup/secrets-restore.sh`, `docs/disaster-recovery/README.md` | the namespace in the pre-create list and in the README's list of pre-created namespaces, so `infrastructure-configs` can apply into it on a bare cluster (`b535e5f7`) |
| uses the shared Telegram bot token | `scripts/rotate-token.sh` | the Secret file and key in the `pairs` list, so a token rotation updates it too |
| needs a Kyverno exception | `infrastructure/configs/kyverno-policies/` | § Pod spec defaults |
| always | `infrastructure/configs/claude-telegram-rbac/rolebindings.yaml` | a row in the bound or the "NOT bound" table of the header comment; a RoleBinding only if bound. Read the header's rule before you bind |
| should show on the dashboard | `apps/homepage/configmap.yaml` | a tile (`namespace`, `app`, `podSelector`) |
| always | `README.md`, `AGENTS.md`, `docs/HOMELAB_ANALYSIS.md` | the app count. Find each site with `rg -n -e '\b<count>\b.{0,20}apps' -e 'apps-<count>' --glob '!agents/**' .`, where `<count>` is the number of entries in `apps/kustomization.yaml` before the change |
| always | `README.md`, `docs/subsystems/apps.md`, `docs/HOMELAB_HISTORY.md` | a row in each app table, and a history entry |
| has Secrets, SSO, external access, a database or a backup | `docs/SECRETS_ROTATION.md`, `docs/SECURITY.md`, `docs/subsystems/{networking,databases,backup-restore}.md` | the rows for that feature |

## Checklist before commit

- [ ] Image pinned `major.minor.patch-variant`
- [ ] Resources set on all containers (init + main) — Kyverno Enforce blocks otherwise
- [ ] `startupProbe` if app cold-start >30s (slow-starts: Django/Rails/Spring/Authentik)
- [ ] `readOnlyRootFilesystem` + `/tmp` emptyDir if applicable
- [ ] NetworkPolicy with container ports
- [ ] Ingress middlewares + rate limit
- [ ] If the app is reachable through Cloudflare, by a public hostname or a Workers VPC Service: a NetworkPolicy rule from `cloudflare-tunnel`
- [ ] If the app has a public hostname: one Traefik Ingress, and the hostname in both keys of the tunnel Secret (§ Dual access). No second Ingress manifest. If only a VPC Service uses the app, never add a public hostname: that would make the app public
- [ ] Secrets SOPS-encrypted
- [ ] Pod spec defaults set; each Job has `ttlSecondsAfterFinished` and the force annotation
- [ ] Postgres: role in cluster.yaml `managed.roles`, `<app>-db-user` Secret, `Database` CR, both files in the postgres kustomization
- [ ] Each applicable row of § Files outside `apps/<app>/` done
- [ ] `kubectl apply -f <file> --dry-run=server` clean
- [ ] New namespace: merges split by § Bootstrap order
- [ ] Update `docs/HOMELAB_ANALYSIS.md` post-merge

## App gotchas (driver-specific)

Baking a DB DSN into an env-var for a Go-driver app (pgx pre-parses, `${VAR}` not re-substituted at runtime → literal reaches driver, auth fails — e.g. Blocky `queryLog.target`) → `reference-app-patterns.md` § App gotchas (driver-specific).

## Reconcile + verify

See `/gitops-workflow` for `fr` reconcile + verification flow.

## Tools Allowed
- `Edit`, `Write`, `Read`
- `Bash(kubectl apply *--dry-run=server*)`
- `Bash(kubectl get *)`
- `Bash(git *)`
