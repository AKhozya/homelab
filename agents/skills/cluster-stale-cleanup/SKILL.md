---
name: cluster-stale-cleanup
description: 'Use to find and clean stale homelab K8s resources: failed/evicted pods, completed Jobs lacking ttlSecondsAfterFinished, zero-replica ReplicaSets beyond revisionHistoryLimit, unbound PVCs, released PVs, stuck Helm releases, orphan ConfigMaps. NEVER raw `kubectl delete` for git-managed objects: patch the manifests and commit via /gitops-workflow. Released PVs need cleanup outside GitOps.'
---

# Cluster Stale Cleanup

Sweep for stale resources. Propose GitOps fixes. Refuse out-of-band kubectl delete on Flux-managed objects.

## Scan

```bash
bash ~/.agents/skills/cluster-stale-cleanup/scripts/scan.sh
```

Categories surfaced:

| Category | Threshold | Fix path |
|---|---|---|
| Failed/evicted pods | any | root cause first (see "Evicted = node pressure" below); delete corpses only AFTER pressure clears, else they re-evict |
| Controller-owned terminal pods | any | reboot leftovers — see "Reboot leftovers" below |
| Jobs without TTL | non-CronJob standalone | set `ttlSecondsAfterFinished: 86400` where the Job is defined (see "What CI already requires" below) → /gitops-workflow |
| Zero-replica RS | count > 5 per Deployment | set `revisionHistoryLimit: 2` where the Deployment is defined (see "What CI already requires" below) → /gitops-workflow |
| Unbound PVCs | any | check StorageClass, PV provisioning errors |
| Released/Failed PVs | any | out-of-band `kubectl delete pv` after backup verify |
| Stuck Helm | failed / pending-upgrade | read `helm history` and `flux get hr -A` for the cause, then fix the values or chart version in Git → /gitops-workflow. The HelmRelease's own `remediation` settings handle rollback; never run `helm rollback` by hand (an out-of-band prod change Flux does not know about) |
| Orphan ConfigMaps | not owned (top-5 oldest shown, any age) | manual audit, often residue from renamed deploys |

After a fix, run the scan again and check that the count for that category fell. If the fix went through Git, wait until Flux has applied it.

## What CI already requires

`scripts/ci/check-manifest-conventions.sh` in the homelab repo fails a PR if a Deployment manifest
lacks `revisionHistoryLimit: 2` or a Job manifest lacks `ttlSecondsAfterFinished`. It skips objects
that a Helm chart renders. So a hit in either category most likely comes from a Helm chart or from an
object that a pod created. For a chart, set the field in its HelmRelease.

## Reboot leftovers = terminal pods no controller reaps

A graceful node shutdown puts every evicted pod into a terminal phase. The ReplicaSet
controller ignores terminal pods it owns. The pod-GC controller acts only past
`--terminated-pod-gc-threshold`, which this cluster sets to **20**
(`k3s_terminated_pod_gc_threshold`), so the leftovers of one reboot can stay under it. They keep
`DeploymentReplicasMismatch` firing, and the `Failed` ones keep `PodPhaseNotRunning` firing.

Past that limit, the pod-GC controller deletes the oldest finished pods, Job pods included. So a
finished Job pod can vanish before its Job's TTL ends.

**Most are `Succeeded`, not `Failed`** — a container that handles SIGTERM exits 0. The
`Failed/evicted pods` row above uses `--field-selector=status.phase=Failed` and sees almost
none of them, which is why they get their own row.

Delete by name **and phase**, never by name alone. StatefulSet names are stable. If anything
removes a terminal `sts-0` between the listing and the delete, the controller recreates a
**Running** `sts-0` under the same name, and a delete by name alone takes the live pod:

```bash
kubectl -n <ns> delete pod --field-selector="metadata.name=<name>,status.phase=<phase>"
```

`phase2` PLAY 2 sweeps these after every orchestrated reboot since 2026-08-08 — owner-scoped,
cluster-wide, `Failed` + `Succeeded`. If the count is non-zero outside a maintenance window,
that sweep did not run: check whether phase2 reached PLAY 2 before deleting by hand.
Job-owned pods stay, because that history belongs to the CronJob and
`ttlSecondsAfterFinished` clears it. Pods with no controller stay too — an operator is
investigating those.

## Evicted pods = node pressure (not stale corpses)

`status.reason=Evicted` (DiskPressure / ephemeral-storage / MemoryPressure) means the **node** crossed a kubelet eviction threshold — the corpses are downstream. Deleting them while pressure persists just spawns replacements that re-evict.

1. Find the node + condition: `kubectl get pods -A --field-selector=status.phase=Failed -o wide`; `kubectl get node <n> -o jsonpath` DiskPressure/MemoryPressure status.
2. **Trust kubelet, not `df /`.** kubelet's nodefs may be a different mount than root or the k3s data-dir. Get its real view: `kubectl get --raw /api/v1/nodes/<n>/proxy/stats/summary | jq '{nodefs:.node.fs, imagefs:.node.runtime.imageFs}'` — match `capacityBytes`/inodes to a mount via `sudo du`/`df` on the node.
3. Free space at the source (node-side, sudo). DiskPressure flips False only after kubelet's `eviction-pressure-transition-period` (~5min) above threshold.
4. THEN delete the Failed corpses (one-time, won't recur). Failed-phase pods are runtime artifacts, not declarative state → `kubectl delete pod` is GitOps-safe (controllers already rescheduled).

Homelab case: worker-node-2 nodefs = `/mnt/extra-storage` (NOT the k3s data-dir); see memory `gotcha_worker_node2_diskpressure`. Node-side fix → `/homelab-node-fix`.

## Hard rules

- Job spec is mostly immutable. `ttlSecondsAfterFinished` IS mutable — SSA patch works for existing Jobs (TTL controller backdates from `completionTime`).
- Flux `kustomize.toolkit.fluxcd.io/force: enabled` annotation makes Flux delete+recreate on conflict — used on init Jobs.
- Never `kubectl delete job` on Flux-managed Jobs without removing from git — Flux will recreate.
- Released PVs are post-PVC-deletion cleanup, safe to delete directly.

## Cross-refs

- `gitops-workflow` — commit + Flux reconcile sequence
- `gitops-verify` — post-cleanup verification
- `homelab-yaml-validate` — manifest schema check before commit
- `k8s-diagnostics` — root cause for failed pods, before you delete any
