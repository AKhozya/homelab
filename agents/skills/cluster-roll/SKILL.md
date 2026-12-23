---
name: cluster-roll
description: >-
  Use to recycle pods cluster-wide on the K3s cluster (Flux GitOps) in order, tier by tier, gating each tier on rollout status and a ClusterIP probe: the safe replacement for `kubectl rollout restart -A` after a config, secret or DNS change, to clear cached Go-resolver/PgBouncer DNS failures, or to bounce the fleet. kubectl rollout restart plus a restart-workload.sh fallback only. No sudo. Never edit/patch/replace. OPERATOR-ONLY: run it from a workstation, not the claude-telegram bot. NOT for node reboots → cluster-reboot.
---

# cluster-roll

Ordered, tier-by-tier pod-recycle orchestrator. Safe replacement for blanket
`kubectl rollout restart -A` (which cascaded the cluster on 2026-05-24 → `reference-mechanics.md` § Why ordered, not blanket).

Script: `scripts/cluster-roll.sh` (kubectl-only + the SSH ClusterIP probe; **no sudo**).

## When to use / NOT use
- **DO NOT RUN from the claude-telegram bot.** The script uses `kubectl rollout restart`. The
  bot's ServiceAccount lost workload `patch` on 2026-08-06. The script calls `die` on the first
  non-zero restart, so from the bot it aborts on workload one. Its restart-workload.sh path is a
  stale-pod fallback after a SUCCESSFUL restart, not a permission fallback.
- **USE**: recycle pods fleet-wide after a config/secret/ConfigMap/DNS change, to clear cached
  Go-resolver or PgBouncer DNS-failure state, or any deliberate "bounce everything" — but SAFELY,
  in dependency order with health gates between tiers.
- **DO NOT USE for node reboots** → use the `cluster-reboot` skill (drain/cordon/reboot ordering,
  CP-loopback surface, kube-proxy wedge recovery). cluster-roll only recycles pods; it never
  touches nodes beyond a read-only ClusterIP probe.

## Roll order (tier 1 → 5)
Each tier: `rollout restart` every listed object → per-tier gate `rollout status --timeout=180s`
scoped to exactly that tier's objects → ~20s settle → re-run `verify-clusterip.sh` on all 4 nodes.
`pod-health.sh` is **preflight baseline only**, NOT a per-tier gate.

| Tier | Name | What | Notes |
|---|---|---|---|
| 1 | `dns` | `kube-system` coredns-ha (Flux-managed **DaemonSet**, one pod per node except immich-vm, whose taint it does not tolerate; k3s addon `deploy/coredns` GONE via `--disable=coredns` 2026-06-04) | Roll **in place**, NEVER scale. Must be Ready before any other tier. |
| 2 | `operators` | cnpg-operator, redis-operator, ps-operator (percona); metrics-server, local-path-provisioner; kyverno background/cleanup/reports; victoria-metrics-operator, kube-prometheus-stack operator; flux source/kustomize/helm/notification controllers | Operators only, no data pods. **Flux controllers roll LAST** within the tier (self-disruption risk). |
| 3 | `platform` | cert-manager (+ cainjector, webhook) → traefik → cloudflared → kyverno **admission**-controller → authentik server+worker → blocky | Ordered serial chain; PDBs allow=1 so slower. Kyverno admission lives HERE (background/cleanup/reports are tier 2). |
| 4 | `dnscache` | main-postgres-rw-pooler (PgBouncer), mysql-exporter, mysql-replica-exporter; vmagent, vmalert, vmsingle, grafana, kube-state-metrics, alertmanager (STS); loki-gateway, alloy (DS), loki-canary (DS) | Restart **after** DNS confirmed healthy — clears Go-resolver/PgBouncer cached DNS failures. The PG pooler belongs ONLY here. |
| 5 | `apps` | immich (server+ML), paperless-ngx, n8n, mealie, homepage, homehub, audiobookshelf, uptime-kuma, pricebuddy, stirling-pdf, linkwarden, claude-telegram, home-assistant, executor, rustdesk (rustdesk + warp-beacon) | App Deployments. `executor` has one replica and `Recreate`, so its roll is a short outage. |

### SKIP (never blanket-roll — recycle via operator/CRD/Helm)
Data-bearing STS and node-infra DaemonSets:
- **Percona MySQL** STS `main-mysql-mysql` / `main-mysql-haproxy` / `main-mysql-orc` → recycle via
  the `PerconaServerMySQL` CR, never blanket rollout.
- **Redis** STS `redis-replication` / `redis-sentinel-sentinel` (sentinel PDB **min=2**) → never
  `rollout restart` (opstree annotation loop). Delete one pod at a time by the steps in
  `db-operations/reference-ops.md` § Redis restart, which has one list for the data pods and one for
  the Sentinels. `_shared/redis-restart.sh` is for password rotations: it needs the SHA of a commit
  that Flux has applied.
- **CouchDB** `couchdb-couchdb` (Helm, 2 replicas) → recycle via Helm/rollout with quorum care.
- **Meilisearch** `meilisearch` (single replica, no PDB) and **Loki** STS `loki` (Helm) → recycle
  by hand / via Helm with care.
- **DaemonSets** `svclb-*` (k3s svclb), `node-exporter` and `intel-gpu-plugin` → node infra, managed by k3s/operator.

`--dry-run` cross-checks every live workload → tier-or-SKIP with a zero-orphan assert. If it ever
reports an orphan, fix the map before any live roll → `reference-mechanics.md` § Why ordered, not blanket.

## Rules (hard)
- If any check below fails, **preflight aborts the whole roll**:

  | Check | Aborts when |
  |---|---|
  | coredns-ha DaemonSet (Flux-managed `infrastructure/coredns/`; no replicas knob) | `numberReady` < `status.desiredNumberScheduled` |
  | `verify-clusterip.sh` on the 3 workers | any exit ≠ 0 (wedged/unreachable); names the node |
  | `verify-clusterip.sh` on the CP | never; the script prints an advisory, because this probe can read wedged on a healthy CP. The next two checks gate the CP |
  | CP loopback LB, `https://127.0.0.1:6443/healthz` on the CP | the HTTP status is not 200 or 401 |
  | `kube-dns` ready endpoints | there are none |
  | orphan cross-check | a live workload is in no tier and not in SKIP; names it |
  | `pod-health.sh --count` baseline | never; preflight prints the count |
- **CoreDNS rolls in place, never scaled** out-of-band (see tier 1 — pod-per-node IS the scaling).
- **Never blanket-roll the SKIP set.** Data STS recycle through their operator/CRD/Helm.
- **Authentik depends on DNS (tier 1) and the PG primary.** It connects to `main-postgres-rw`
  directly (its Deployment env overrides the pooler host in the Secret), not to the pooler. Rolled in
  tier 3 after DNS is healthy → `reference-mechanics.md` § Authentik → DNS chain.
- If stale pods survive a "successful" rollout, read `reference-mechanics.md` § Flux-stale-pod fallback for the
  mechanic and the DS/STS exclusion rationale.

## Flags (tier by NAME, not index)
- `--dry-run` — print the full ordered plan (every workload → tier or SKIP) + orphan cross-check,
  run NOTHING. Always run this first.
- `--tier <name>` — roll only one tier. Names: `dns|operators|platform|dnscache|apps`. (Preflight still runs.)
- `--from-tier <name>` — roll from this tier through `apps` (tier 5). (Preflight still runs.)
- `--user-facing` — alias for `--tier apps`: roll just the user-facing app fleet (tier 5). Caveat:
  tier 5 also carries 2 non-UI backends (`immich-machine-learning`, `claude-telegram`),
  and the user-facing `authentik` (tier 3) + `grafana` (tier 4) roll with their dep-ordered tiers, NOT here.
- no args — full roll tiers 1→5 after preflight.

```bash
bash scripts/cluster-roll.sh --dry-run
bash scripts/cluster-roll.sh --tier dnscache      # e.g. clear cached DNS failures only
bash scripts/cluster-roll.sh --user-facing        # bounce the app fleet (= --tier apps)
bash scripts/cluster-roll.sh --from-tier platform # platform → apps
bash scripts/cluster-roll.sh                      # full ordered roll
```

## Cross-refs
- `/gitops-workflow` — GitOps invariants; cluster-roll uses only operational verbs (rollout restart,
  pod deletes through restart-workload.sh), never edit/patch/replace of git-managed specs.
- `/k8s-diagnostics` — symptom-driven triage if a tier gate fails (CrashLoop, NetworkPolicy gap, DB).
- `kyverno-policy-promotion` — kyverno admission (tier 3) vs background/cleanup/reports (tier 2) split.
- `cluster-reboot` skill — node reboots (drain/cordon/CP-loopback/kube-proxy wedge). cluster-roll
  reuses its `verify-clusterip.sh` probe.
- `gotcha_k3s_reboot_ordering` (memory) — kube-proxy ClusterIP wedge + reboot fallout context; the
  ClusterIP probe gate here defends against rolling onto a wedged node.
- `~/.agents/skills/_shared/audit-priority-class.sh` — pre/post roll, run BOTH `--count` AND
  `--missing` (`--count` alone misses NULL-priority workloads) → `reference-mechanics.md`
  § Priority-class audit.
