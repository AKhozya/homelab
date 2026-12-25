# Reference: HelmRelease `priorityClassName` injection — values vs postRenderers

Codifies F-30 (2026-05-28→29) learnings. Reference doc, not auto-fired.

## When chart-native values key works

Chart exposes `priorityClassName` (top-level or per-component) and renders into Deployment/STS/DS spec.
- ✅ **cnpg / cloudnative-pg 0.28.2** — `values.priorityClassName` top-level. Used in F-30 Commit E.
- ✅ **bjw-s common-library** — `defaultPodOptions.priorityClassName` or per-controller `controllers.<name>.defaultPodOptions.priorityClassName`.
- ✅ **prometheus-operator Alertmanager CR** — `alertmanagerSpec.priorityClassName` (chart key under `values.alertmanager.alertmanagerSpec`); Prom-Op propagates to the generated STS. Used for KPS alertmanager F-30 Commit G.

## When postRenderers JSON6902 is required (chart has no hook)

Use a postRenderer only if the chart version that the HelmRelease pins has no `priorityClassName` value for the workload. ps-operator (Percona Server for MySQL operator) is such a chart. Charts add this value over time. So an existing postRenderer in the repo does not prove that the chart still needs one.

## Chart-support detection workflow

Before editing HR, probe the pinned chart version:

```bash
# 1. Does the chart have a priorityClassName key?
helm show values <chart> --repo <repo-url> --version <pinned> | grep -n -i priorityclass
# 2. Does the key reach every workload? "none" = it does not reach this one.
helm template <release> <chart> --repo <repo-url> --version <pinned> --set <key>=homelab-standard |
  yq -N 'select(.spec.template.spec) | .kind + " " + .metadata.name + " " + (.spec.template.spec.priorityClassName // "none")'
```
Use the values key for each workload it reaches, and postRenderers only for a workload that no key reaches.

## Canonical postRenderers patch shape

Sits at `spec.postRenderers` (sibling of `values:`, NOT inside it):

```yaml
spec:
  # ...
  postRenderers:
    - kustomize:
        patches:
          - target:
              kind: Deployment              # or StatefulSet / DaemonSet
              name: <chart-rendered-name>   # match live pod prefix
            patch: |-
              - op: add
                path: /spec/template/spec/priorityClassName
                value: homelab-standard     # or homelab-critical / homelab-batch
  values:
    # ...
```

Multiple targets — one entry per `target.name` (NOT a single multi-target list).

## Validation chain

```bash
# 1. yamllint on the HR file (stdin form if path errors)
yamllint -d 'relaxed' < <file>
# 2. server dry-run (HelmRelease CR validates; Kyverno doesn't see render until Flux applies)
kubectl apply --dry-run=server -f <file>
# 3. Flux reconcile then audit
flux reconcile source git flux-system && flux reconcile kustomization <ks> --with-source
bash ~/.agents/skills/_shared/audit-priority-class.sh --missing    # MUST be empty for target workload
```

## Pre-existing patterns in repo

- `apps/immich/release.yaml` — full postRenderers example (serviceAccount, token automount, Recreate strategy, priorityClassName).
- `infrastructure/controllers/databases/mysql/helmrelease.yaml` — minimal postRenderers (just priorityClassName).
- `clusters/flux-system/kustomization.yaml` (a patch, not an inline line in gotk-components) — system-cluster-critical parity for Flux notification-controller (upstream gotk omits it from notification-controller only; other 3 have it). Path flattened from `clusters/staging/` 2026-06-12.

## Cross-refs

- `~/.agents/skills/_shared/audit-priority-class.sh` — gap detector. Always run `--missing` post-deploy.
- `~/.agents/skills/gitops-verify/SKILL.md` — invokes audit as optional post-deploy check.
- `~/.agents/skills/db-operations/reference-ops.md` § PostgreSQL restart — for CNPG v1.29.x cases where spec change isn't auto-rolled.
