---
name: k8s-diagnostics
description: "Use when SOMETHING IS WRONG: unhealthy pods, CrashLoopBackOff, performance regressions, network or storage faults, unexplained behaviour, a vanished Job pod (no logs), node crash forensics (OOM/panic), an alert cascade or an alert that persists after its fix, a StatefulSet pod still crashing after its fix reconciled. Symptom-driven checks of nodes, Flux, DBs (CNPG/Percona/CouchDB/Redis), top pods, the NetworkPolicy gap-finder and VMAlert+Alertmanager. For post-deploy verification → gitops-verify."
---

# K8s Diagnostics Skill

## Diagnostic Sequence

**Fast path:** run the full sweep via script, then triage output by priority.

```bash
bash ~/.agents/skills/k8s-diagnostics/scripts/diagnose.sh
```

| Priority | Findings |
|---|---|
| critical | CrashLoopBackOff, a node that is NotReady |
| warning | resource pressure, pending pods, failed reconciliations |
| info | normal operation |

The sections below add what the script does not print, single checks to run again, and the known causes.

### 1. Flux
```bash
bash ~/.agents/skills/_shared/flux-status.sh --all      # every kustomization + helmrelease; the script prints only the count and the failed ones
```

If every Flux reconcile stalls with an i/o timeout to `10.43.0.10`, read reference-incidents.md § CoreDNS `--disable` deadlock.

Run its break-glass `kubectl apply -k infrastructure/coredns/` one time only: the recreated objects carry no owner label.

If apps cluster-wide fail to resolve `*.svc.cluster.local` after a node went down, read reference-incidents.md § Dead node keeps its CoreDNS endpoint `ready=true`.

### 2. Database pods and their nodes

All four run in the `databases` namespace. Read them with `kubectl get pods -n databases -o wide` and this filter:

| Engine | Filter |
|---|---|
| PostgreSQL (CloudNativePG, `cluster/main-postgres`) | `-l cnpg.io/cluster=main-postgres` |
| MySQL (Percona, `ps/main-mysql`) | `-l app.kubernetes.io/instance=main-mysql` |
| CouchDB | `\| grep couchdb-` |
| Redis (replication + sentinel pods) | `-l redis_setup_type` |

The script prints how many PostgreSQL instances are ready. For the cluster phase, run `kubectl get cluster -n databases main-postgres -o jsonpath='{.status.phase}'`. For CPU and memory per node, run `kubectl top nodes`.

### 3. NetworkPolicy Issues
```bash
kubectl get networkpolicies -A                # full list
bash ~/.agents/skills/_shared/np-gap.sh       # ns-level: ns with pods but ZERO NP (exit 1 if gaps)
bash ~/.agents/skills/_shared/np-coverage.sh  # per-pod: pods no NP selects + orphan NPs (exit 1 if gaps)
```
Before you act on a gap, read reference-incidents.md § NetworkPolicy gap scripts for what each script catches and its expected false positives.
Verify each reported gap or ORPHAN against the live pods before you act: a scaled-to-0 app or an idle CronJob shows as ORPHAN.

### 4. Node crash forensics (host-side)

When pods evicted, OOMKilled cluster-wide, or nodes went `NotReady` then back, run host-side probe via SSH (delegates to `/homelab-node-fix` for SSH workflow):

```bash
bash ~/.agents/skills/_shared/node-crash-probe.sh gmk-k3s-control-plane
bash ~/.agents/skills/_shared/node-crash-probe.sh worker-node
bash ~/.agents/skills/_shared/node-crash-probe.sh worker-node-2
bash ~/.agents/skills/_shared/node-crash-probe.sh immich-vm   # GPU VM — wedge history: memory gotcha_immich_vm_virtio_gpu_fbdev_wedge
```

The probe runs without sudo and reports:

- pstore: `/sys/fs/pstore/` (root-only, so the probe says only whether it exists) and the dump times that `systemd-pstore` archived under `/var/lib/systemd/pstore/`, which the probe can list
- `journalctl -k | grep -iE 'oom|panic|kill|hung|tainted'` (raw `dmesg` is restricted on the nodes)
- `journalctl --boot=-1 -p err`
- uptime and load

`printk.always_kmsg_dump=Y` also writes a dump on an orderly shutdown, so a dump alone is not a crash. Since 2026-11-29 `systemd-pstore` moves each dump at boot from NVRAM to `/var/lib/systemd/pstore/<dir>/`. If that archive succeeds, `/sys/fs/pstore/` is empty after the boot. Give the user each sudo command below; never run sudo yourself.

| If | Then |
|---|---|
| you need to know why the kernel wrote a dump | give the user `sudo head -qn1 /var/lib/systemd/pstore/DIR/*/dmesg-*`, with DIR replaced by the `dir=` number the probe printed (not run here: the files are root-only). The kernel starts each record with `<reason>#<n> Part<m>`; the reason is `Panic`, `Oops`, `Emergency`, `Shutdown` or `Unknown` (`fs/pstore/platform.c`, `kmsg_dump_reason_str`) |
| dumps are still in `/sys/fs/pstore/` (root sees files there) | give the user `sudo systemctl restart systemd-pstore.service`. `start` does nothing if the unit already ran this boot. Never `rm` the files: that deletes the dump |

**Tell:** node NotReady + SSH dead but the wedged boot's journal shows a *clean* shutdown with ZERO panic/OOM/soft-lockup = network-isolated (UFW-reload class), NOT crashed → load `reference-incidents.md` § Network-isolation wedge for the journalctl forensics + memory pointers.

### 5. Cascade-check order — when alert persists after upstream fix

See `/monitoring-check` § "Alert won't clear — triage decision tree" for full sequence (VMAgent stuck → metric staleness → rule eval lag → revert).

### 6. JobFailed where the pod has VANISHED (no logs)

`restartPolicy: OnFailure` Job pods are **deleted by the job controller at backoffLimit** → `kubectl logs` gone. Alloy/Loki also **misses fast-crashloop pods** (06-04 audiobookshelf-init: 0 Loki streams on failure day, full streams every prior success day — log absence ≠ never-ran). VictoriaMetrics keeps the truth:

```bash
# Forensics via kube-state metrics at the failure window (port-forward vmsingle :8429)
# exit code: curl 6 = DNS resolve fail, 7 = connect refused
kube_pod_container_status_last_terminated_exitcode{pod=~"<job>.*"}
kube_pod_container_status_waiting_reason{pod=~"<job>.*"}     # CrashLoopBackOff vs ImagePullBackOff vs ConfigError
kube_pod_info{pod="<failed-pod>"}                            # -> node
```

**Try Loki first — a Job that ran for seconds still ships its stdout.**

Do not look for a pod to exec into for Loki: every in-cluster client image is distroless now. Use the workstation port-forward below.
If a Loki query returns nothing, read reference-incidents.md § Loki access traps.

The path that works is a **port-forward from the workstation**. It ignores NetworkPolicy and
needs no credentials, so it survives image changes:

```bash
kubectl port-forward -n loki svc/loki 3100:3100 &   # run_in_background in Claude Code
```

Then fetch `http://localhost:3100/loki/api/v1/query_range` with `query`, `start`, `limit` and
`direction=forward`.

Nanosecond timestamps, not seconds.

**Do not narrow with `|= "<substring>"` on a first pass.** A Job prints its diagnosis on the
line *after* its headline, and a keyword filter drops it. Select the stream by
`pod=` and read it whole.

If you need the incidents behind the Loki steps, read reference-incidents.md § Loki first — incidents.

Cross-check siblings: other pods restarting same window **same node** = node-local (check `increase(node_network_transmit_drop_total{device="flannel.1"}[1h])` per instance — vxlan path); same window other nodes = cluster-wide.

If the failed Job is an init Job with `ttlSecondsAfterFinished` and a Flux `force` annotation, read reference-incidents.md § TTL+force re-run class.

If you exec into a pod picked by `.items[0]`, add `--field-selector=status.phase=Running` first. A reboot leaves terminal `Succeeded` pods that `.items[0]` can select.

### 7. CrashLoopBackOff — init-timing vs liveness race

**Tell:** NEW ReplicaSet pod CrashLoops while OLD ReplicaSet pod stays healthy = liveness probe kills a still-booting app (`initialDelaySeconds` too short for cold-start). Check `lastState.terminated.reason` first — `OOMKilled` = raise limits; `Error`/exit 0/143 with clean startup logs = probe-kill, widen `startupProbe`, do NOT raise memory. Full diagnose commands, startupProbe fix shape, cold-boot caveat + incident SHAs: load `reference-incidents.md` § CrashLoopBackOff init-timing.

### 8. CrashLoopBackOff that survives its own fix (StatefulSet only)

**Tell:** pod age far exceeds the fix commit, RESTARTS climbing in place, `sts.spec` already holds the fix. An unhealthy StatefulSet pod halts the rollout and is never recreated, so a Flux-applied fix reconciles green while the pod keeps crashing on the old template. Compare pod `controller-revision-hash` to `sts.status.updateRevision`; mismatch = stuck, `kubectl delete pod <name>-0` to force it. Commands + upstream refs: `/gitops-workflow` § 5 Verify.

### 9. Firing Alerts (VMAlert + Alertmanager dual)
Always check both. See `/monitoring-check` for stack details.
```bash
bash ~/.agents/skills/_shared/check-alerts.sh           # VMALERT|... AM|... lines
bash ~/.agents/skills/_shared/check-alerts.sh --json    # structured for processing
```
