# Apps map

Each app has one directory under `apps/<name>/`. Image versions: pinned in each app's `deployment.yaml` / `release.yaml`.

| App | NS | Storage | DB | OIDC | External | Notes |
|-----|-----|---------|-----|------|----------|-------|
| **homepage** | homepage | configmap | — | forward-auth | int | Dashboard; Authentik proxy provider on the embedded outpost (callback Ingress lives in the `authentik` ns) |
| **uptime-kuma** | uptime-kuma | none (emptyDir; state in MySQL) | MySQL | — | int | Uptime probes; rootless image |
| **authentik** | authentik | configmap | PostgreSQL | provider | both | SSO; passkey-first Conditional UI; no Redis (in-memory cache) |
| **blocky** | blocky | none (ConfigMap from `config.yml`) | PG `blocky` (query log) + Redis HA db1 | — | LAN DNS :53 | 2 replicas (W1, W2) on hostPort 53 at the node IPs, ClusterIP Service; LAN clients only — nodes + CoreDNS use public DNS |
| **stirling-pdf** | stirling-pdf | PVC | — | OIDC | both | PDF tools; `-fat` image variant |
| **homehub** | homehub | PVC | — | — | int | Family dashboard |
| **immich** | immich | NAS library (virtiofs hostPath) | PostgreSQL + Redis (static master Service) | OIDC | both | Helm chart `immich` (`apps/immich/release.yaml`); server + ML pods on `immich-vm` (dedicated node, taint `homelab/dedicated=immich`); ML inference on the iGPU via the `-openvino` image |
| **paperless-ngx** | paperless-ngx | PVC | PostgreSQL + Redis (static master Service) | OIDC | both | Doc mgmt |
| **home-assistant** | home-assistant | PVC | MySQL | OIDC | int | Smart home; not in the Cloudflare tunnel config (verified 2026-09-27: `sops -d infrastructure/configs/cloudflare/cloudflared-config-secret.yaml \| grep hostname`) |
| **linkwarden** | linkwarden | PVC + Meilisearch PVC | PostgreSQL | OIDC | both | Bookmarks |
| **mealie** | mealie | PVC | PostgreSQL | OIDC | both | Recipes |
| **audiobookshelf** | audiobookshelf | PVCs: audiobooks, podcasts, config, metadata | sqlite | OIDC | both | Audio library |
| **obsidian** | obsidian | — | CouchDB (`databases` ns) | — | both | LiveSync clients reach CouchDB through the tunnel hostname `couchdb.h0melab.work`, behind Cloudflare Access Service Auth |
| **pricebuddy** | pricebuddy | PVC | MySQL | — | int | Price tracking; sidecars `seleniumbase-scrapper` + `apprise` |
| **claude-telegram** | claude-telegram | PVC 2Gi (`claude-telegram-home-pvc`: dotfiles, checkouts, plugin + Codex state) | — | — | TG only | AI bot; HTTP `/trigger` loopback hook. RBAC (roles in `apps/claude-telegram/rbac.yaml`, bindings in `infrastructure/configs/claude-telegram-rbac/rolebindings.yaml`): cluster-wide read; delete on pods, replicasets and PolicyReports; `pods/exec` in the bound namespaces; `services/proxy` reads of vmsingle, vmalert and Alertmanager; Job create and delete in `popeye` only |
| **rustdesk** | rustdesk | PVC (100Mi, ed25519 key + sqlite) | — | — | LAN + WARP :21115-21117 | Self-hosted remote desktop (hbbs+hbbr, 1 pod/2 containers); single mixed-proto LB on W1 (192.168.1.129); `-k _` gates only the connect-to-peer path, NOT registration or the CVE-2026-30784 UDP-reflection handlers; LAN and WARP only, no public hostname (a tunnel public hostname cannot carry 21116/UDP) |
| **executor** | executor | PVC 5Gi, not backed up: rebuilt per `apps/executor/README.md` | — (SQLite on the PVC) | — (own sign-in) | int | MCP gateway for Claude Code, Codex and Percy, serving Exa, Context7, Voiceflow, agentic-coding-school and superlogical, plus RevenueCat, Expo and Home Assistant. The Mac clients get all tools of these three apps. The `monitor` account gets one probe tool per app. Percy cannot use them. LAN Ingress only. The CronJob `executor-account-health` probes each app every 5 minutes (Exa hourly, Context7 every 6 hours) and pushes to the Uptime Kuma monitors `executor: <app>`. Percy's Worker reaches it through the Workers VPC Service `executor`, with no tunnel hostname. Owner guard: an init container and a readiness sidecar keep an unowned instance off every route |

"External" means a hostname entry in the central Cloudflare tunnel config — see [networking.md](networking.md), never a second Ingress. Grafana (monitoring ns) also uses OIDC, but it has no tunnel hostname: it is reachable on the LAN Ingress only — see [monitoring.md](monitoring.md).

## Key infrastructure namespaces (not "apps")
- `databases` — CNPG (`main-postgres`), Percona Server for MySQL (`main-mysql` — single-master + replica + HAProxy + 3-node Orchestrator; **not** PXC), CouchDB STS, Redis HA (OT-CONTAINER-KIT: RedisReplication 1+1 + RedisSentinel 3). Detail: [databases.md](databases.md)
- `monitoring` — VM stack (vmsingle, vmagent, vmalert), Grafana (sqlite on an emptyDir: if Kubernetes deletes or replaces the pod, Grafana loses that data; OIDC, LAN Ingress only), Alertmanager, kube-state-metrics, node-exporter (kube-prometheus-stack chart trimmed — no Prometheus pod)
- `loki` — Loki + Alloy (own namespace, not monitoring)
- `traefik` — ingress controller + shared middleware CRDs
- `cert-manager`, `cloudflare-tunnel`, `kyverno`
- `backup-replication` — daily rsync to the NAS; weekly Immich backup. The NAS is the only destination.
- `popeye` — weekly cluster scan; `trivy-scan` — monthly image-CVE scan

## Shared service patterns
- App Ingresses use this middleware chain, with the exceptions below: `traefik-redirect-https@kubernetescrd,traefik-security-headers@kubernetescrd,traefik-rate-limit-{standard|high-frequency}@kubernetescrd,traefik-csp-{inline|permissive}-enforced@kubernetescrd` (middlewares in `traefik` ns). homepage inserts `traefik-authentik-forward-auth@kubernetescrd` **after** rate-limit: a 401 or redirect ends the chain, so forward-auth placed earlier would leave login attempts unthrottled

  | Ingress | Chain |
  |---|---|
  | `apps/authentik/ingress.yaml` | no rate-limit (see the authentik item below) |
  | `apps/authentik/homepage-outpost-ingress.yaml` | redirect-https and security-headers only |
  | `infrastructure/configs/databases/couchdb/ingress.yaml` | `csp-strict-enforced` in place of the inline or permissive tier |
- CSP tiers, all enforced. There is no default: an ingress whose chain names no CSP middleware gets none. The ingresses in `monitoring` use their own `csp` middleware. No tier sets `report-uri`, because a cluster-internal report sink is unreachable from the browser: check CSP in the browser console, not in Loki.

  | Middleware | `script-src` | Apps |
  |---|---|---|
  | `csp-strict-enforced` | `'self'` | couchdb (Fauxton) |
  | `csp-inline-enforced` | `'self' 'unsafe-inline'` | executor, homehub, homepage, mealie, paperless-ngx |
  | `csp-permissive-enforced` | `'self' 'unsafe-inline' 'unsafe-eval'`; an app opts in if it needs eval or WebAssembly | audiobookshelf, authentik, home-assistant, immich, linkwarden, pricebuddy, stirling-pdf, uptime-kuma |
- Rate limits. Both carry an explicit `period`; if `period` is missing, `average` counts per **second**:

  | Middleware | average | period | burst | Apps |
  |---|---|---|---|---|
  | `rate-limit-standard` | 300 | 1m | 150 | the default |
  | `rate-limit-high-frequency` | 600 | 1m | 300 | couchdb, home-assistant, immich |
- **authentik carries no rate-limit middleware at all** — its chain is redirect-https, security-headers, csp-permissive-enforced. Throttling the SSO provider breaks the auth flow for every app behind it.
- Image-pin CI gate: `scripts/ci/image-pin-audit.sh` in `validate.yaml` enforces `major.minor.patch` (or a digest) on every image (Kyverno only catches `:latest`/no-tag); `postgres` and `postgresql` images may use a two-part `major.minor` tag, because upstream has no patch number
- DB usernames = app name (CNPG `managed.roles` for PG, ACL for Redis, GRANT for MySQL)
- DB endpoints and which app uses which: [networking.md](networking.md#service-endpoints)
