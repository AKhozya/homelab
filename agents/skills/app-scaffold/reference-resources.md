# App Scaffold — CPU and memory requests and limits

Read this when you size a workload, raise a limit, or look into an OOM kill or CPU throttling.

## Choosing the first values

Copy the `resources` block of a similar app from `apps/<app>/deployment.yaml`. Init containers: `reference-app-patterns.md` § Init container sizing rule of thumb.

**Set the first memory limit above what you expect the app to need, and lower it after 24-48h.** Two apps started too low:

| App | Increases needed |
|---|---|
| PriceBuddy | 4 |
| MySQL | 3 |

After 24-48h, take the highest value seen (`max(container_memory_working_set_bytes)` over 24h, in Grafana). As a starting point, set the request to 1.2 times that value and the limit to 1.5 times. If the app has a known peak that those 24 hours did not include, such as a monthly import, allow for it.

- **CPU limit equal to the request** leaves no room for a burst, so the container is throttled whenever it is busy. A limit of 2-4 times the request is a usual start.
- **Memory that keeps growing** in a straight line for days points to a leak. If it levels off, the app probably needs that much.

## Diagnosis

### OOMKilled

`OOMKilled` is a container's termination reason, not an event reason, so do not search the events for it. Read the container status:

```bash
kubectl get pods -A -o json | jq -r '.items[] | .metadata as $m
  | ((.status.containerStatuses // []) + (.status.initContainerStatuses // []))[]
  | select(.state.terminated.reason == "OOMKilled" or .lastState.terminated.reason == "OOMKilled")
  | "\($m.namespace)/\($m.name) \(.name) restarts=\(.restartCount)"'
```

The status keeps only the last termination, and a deleted pod leaves none. Empty output therefore does not prove that no container was killed.

### CPU throttling

Pod-aggregate throttle rate sorted desc (queries VMSingle):

```bash
bash ~/.agents/skills/app-scaffold/scripts/cpu-throttling.sh                # all ns
bash ~/.agents/skills/app-scaffold/scripts/cpu-throttling.sh -n <ns>        # one ns
bash ~/.agents/skills/app-scaffold/scripts/cpu-throttling.sh -n <ns> -p <pod>
```

## Raising a Limit

Run this before editing the manifest. It exits non-zero if the new pod would not be admitted:

```bash
bash ~/.agents/skills/_shared/preflight-limit-change.sh <ns> <deploy> <new-mem> [container]
bash ~/.agents/skills/_shared/preflight-limit-change.sh claude-telegram claude-telegram 5Gi
```

It prints the pod total before and after, the deployment strategy, the LimitRange ceilings and the
quota headroom. **Exit 2 means it could not establish an answer** — a quota it was not allowed to
list, a quantity it cannot parse, a container with no effective limit — and is never a pass.

It exists because of a 15-minute
claude-telegram outage on 2026-08-02 (3Gi → 5Gi against a 4Gi namespace quota):

- **The quota charges the whole pod**, `max(sum(containers), max(initContainers))` — 5Gi main plus a
  128Mi sidecar asks for 5248Mi, not 5Gi. Editing one container's limit moves the pod total.
- **`strategy: Recreate` deletes the old pod first.** A rejection that would merely stall a
  RollingUpdate instead leaves zero pods. Check the strategy before changing anything that can block
  admission: quota, LimitRange, node capacity, PodSecurity, a nonexistent image tag.
- **After you fix the cause, the new pod can take minutes to appear.** The controller waits longer
  after each failed attempt. First look at the ReplicaSet and its pods:

  ```bash
  kubectl -n <ns> get rs,pod -l <label-selector>
  ```

  If the new ReplicaSet has pods, leave it alone: the rollout has resumed. If it still has none after a
  few minutes, run `kubectl -n <ns> delete rs <failed-rs>`, and the Deployment creates a new one. Do not
  use `rollout restart`: Flux removes its annotation, so it does nothing (`d6d67c20`).
  `restart-workload.sh` does not help either, because it deletes pods and here there is none.
- **An old `ReplicaFailure` condition can mislead.** It keeps the numbers from the moment of the
  failure, so events still name the old quota after you have raised it. Compare it with the live quota.

Raise the quota and the pod limit in the same commit.

After the deploy, check that the rollout finished and that the new pod has the new values:

```bash
kubectl -n <ns> rollout status deploy/<name>
kubectl -n <ns> get pod -l <label-selector> -o jsonpath='{range .items[*].spec.containers[*]}{.name}{"\t"}{.resources}{"\n"}{end}'
```

## Namespace ResourceQuota tiers

Inspect the current quota: `bash ~/.agents/skills/_shared/quota.sh <namespace>`.

Tier values live in `infrastructure/configs/resource-governance/<small|medium|large>-tier/`. Read the actual per-namespace quota files there. The tier is about the namespace's quota, not the size of the app's pod.
