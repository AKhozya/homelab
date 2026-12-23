# App Scaffold — running 2 or more replicas

Read this before you give a workload a second replica, and after any rollout of a workload with required anti-affinity.

## Before

1. **Storage.** Look at how the workload stores its data before you change the replica count:

   | Storage | A second replica |
   |---|---|
   | none | can run on any node |
   | one `local-path` volume | cannot run on another node, because the data exists on one node only. If you require anti-affinity, the second replica stays Pending. Do not add the replica until the data has moved to shared storage or to one volume per replica |
   | a shared volume (NFS) | can mount the volume from any node. Check that the app supports two instances on the same files |
   | a StatefulSet with one volume per replica | gets its own volume. The app must copy the data between them itself, as CNPG and Percona do |

   If a new replica stays Pending because of its volume, set the replica count back in Git.

2. **Quota.** Rolling updates need 2x resources temporarily. Check the namespace, increase its quota 2x before you add replicas, and reduce it after the rollout is stable:

   ```bash
   bash ~/.agents/skills/_shared/quota.sh <namespace>
   bash ~/.agents/skills/_shared/quota.sh <namespace> --json   # parse via jq
   ```

3. **Anti-affinity.** Copy an existing block:

   | If | Form | Example |
   |---|---|---|
   | there are at least as many nodes as replicas, and one Pending replica is better than two on one node | required | `apps/authentik/server-deployment.yaml` |
   | there are fewer nodes than replicas, or two replicas on one node are better than one that stays Pending | preferred | `infrastructure/controllers/traefik/release.yaml` |

4. **NetworkPolicy.** If the replicas form a cluster, open the cluster ports between the pods. `/networkpolicy-helper` has the template.

   | Component | Ports |
   |---|---|
   | Alertmanager | 9094, TCP and UDP |
   | Loki | 7946, TCP |
   | Redis Sentinel | 26379, TCP. The Sentinels and the data pods also need 6379, TCP, between them |

5. **VictoriaMetrics.** These components are custom resources, not Helm sub-chart values. Edit the file under `monitoring/configs/victoria-metrics/` and deploy it through `/gitops-workflow`.

   | Component | More replicas |
   |---|---|
   | VMAgent, VMAlert | set `spec.replicaCount` |
   | VMSingle | not possible: it is a single instance by design. To scale the metrics store, replace it with a VMCluster |

## Pod placement after a rollout

**Hard-anti-affinity reroll race (hit 2× on 2026-06-05: coredns spread, cnpg-operator):** during a
rolling update the OLD **Terminating** pod still counts for anti-affinity → blocks its node → the
new pod lands on whatever node is left, IGNORING any soft nodeAffinity preference. Placement after
any reroll/helm-upgrade of hard-anti-affinity workloads is therefore semi-random and NEVER
self-heals (scheduler only decides at admission). Post-rollout: check `kubectl get pods -o wide`;
wrong node → `kubectl delete pod <p>` once — reschedules cleanly when nothing is Terminating.
Also: a soft nodeAffinity pref is **dead config** unless every preferred node is actually
schedulable (taints/tolerations) — verify with the toleration math, not assumption.

## Verify

```bash
# Pod-spread check (PASS = replicas across distinct nodes)
bash ~/.agents/skills/app-scaffold/scripts/verify-spread.sh -n <ns> -l <label-selector>
# example: -n monitoring -l app.kubernetes.io/name=alertmanager
# example: -n databases -l cnpg.io/cluster=main-postgres,cnpg.io/podRole=instance
#   (bare cluster label also matches pooler pods → spread can PASS while both PG instances co-locate)
```

Check that the Service endpoints list every replica. A failover test that drains a node is destructive, so run it only in a maintenance window. After the test, make the node schedulable again:

```bash
kubectl drain <node> --ignore-daemonsets --delete-emptydir-data   # not run here
# check that the service still answers
kubectl uncordon <node>                                           # not run here
```
