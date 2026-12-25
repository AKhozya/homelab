# DB Operations — backup / replication / common-ops recipes

Loaded on demand from `db-operations/SKILL.md`. Each section = one operation's full command set. SKILL.md holds connection patterns + safety + credential access; load this when you actually do a backup check, replication check, or create/restart/scale.

## Backup Verification

### Check Status
```bash
# List backup jobs
kubectl get cronjobs -A | grep -i backup

# Recent backup job status (for last night's run with its logs, use /backup-nightly-verify)
kubectl get jobs -A --sort-by=.metadata.creationTimestamp | grep -i backup

# Check backup files on worker node (if the NAS copy verifies, Step 4 of backup-replication deletes them)
ssh -p 65300 akhozya@worker-node "ls -la /mnt/k8s-storage/backups/"
```

### Schedules
| Job | Namespace | Time (UTC) | Notes |
|---|---|---|---|
| PostgreSQL | `databases` | daily 03:00 | 30-day retention |
| CouchDB | `databases` | daily 03:05 | 30-day retention |
| PVC | `kube-system` | daily 03:10 | 30-day retention (matches NAS retention policy 2026-05-22) |
| MySQL | `databases` | daily 03:15 | 30-day retention |
| Immich library (`immich-backup`) | `backup-replication` | Sunday 03:00 | keeps the newest 2, on worker-node-2 and on the NAS |
| Replication | `backup-replication` | daily 03:30 | worker-node → NAS only (`infrastructure/configs/backup-replication/cronjob.yaml`) |

## Replication Status

### PostgreSQL (CNPG)
```bash
kubectl get cluster -n databases main-postgres -o jsonpath='{.status.instances}'
kubectl get pods -n databases -l cnpg.io/cluster=main-postgres -o wide
```

### MySQL (Percona)
Ask each mysql pod on `127.0.0.1`, not HAProxy. HAProxy routes to the primary, and the primary
returns an empty set for `SHOW REPLICA STATUS`, which looks healthy. The replica returns the rows.
The pod reads the root password from its own mounted users secret, so it appears in no argv,
neither kubectl's on this host nor mysql's in the pod. MySQL 8.4 deprecates `MYSQL_PWD` but still honours it.
```bash
rc=0
pods=$(kubectl get pods -n databases -l app.kubernetes.io/instance=main-mysql,app.kubernetes.io/name=mysql -o name) || pods=""
[ -n "$pods" ] || { echo "ERROR: no mysql pods listed — replication NOT checked"; rc=1; }
while IFS= read -r p; do
  [ -n "$p" ] || continue
  # shellcheck disable=SC2016 # expands inside the pod
  if ! out=$(kubectl exec -n databases "$p" -c mysql -- bash -c \
    'MYSQL_PWD=$(</etc/mysql/mysql-users-secret/root); export MYSQL_PWD; exec mysql -h 127.0.0.1 -uroot -e "SHOW REPLICA STATUS\G"'); then
    echo "== $p: query FAILED"
    rc=1
  elif [ -z "$out" ]; then
    echo "== $p: no replica status (the primary)"
  else
    echo "== $p (replica)"
    printf '%s\n' "$out" | grep -E "(Replica_IO|Replica_SQL|Seconds_Behind)"   # MySQL 8 field names — Slave_* matches nothing
  fi
done <<<"$pods"
[ "$rc" = 0 ]   # the snippet's status: non-zero if discovery or any query failed
```
| Output | Meaning |
|---|---|
| one "(the primary)" line and one "(replica)" block with both threads `Yes` | healthy |
| two "(the primary)" lines | no replication: neither pod replicates |
| two "(replica)" blocks | no primary: each pod replicates from the other (2026-09-12 incident). Compare `gtid_executed` on both pods before you promote either; the recovery steps are in memory `gotcha_cp_igc_link_flap` |
| "query FAILED" or the ERROR line | replication NOT checked |

#### MySQL primary repair

What `mysql-fix-primary.sh` repairs and refuses. `SKILL.md` § MySQL has the symptoms and both commands.

The script reads the roles from replication state, so either pod can be the primary. It repairs a pair only if all of these hold:
- the primary replicates from nobody
- the replica replicates from the primary, is read-only, and has its SQL thread ON
- the primary is read-only, or the replica's IO thread is OFF, or both

With `--apply` it makes a read-only primary writable, and restarts an IO thread that is OFF. Before each change it reads both pods again and decides from that read.

If the MySQL roles could change, do not run `--apply`. A role change after the final read can make the script act on stale roles. Role changes can come from:
- `db-switchover.sh mysql-move` on the CP (the command `db-primary-pin` prints)
- a node-maintenance reboot run (`/etc/node-maintenance/bin/maintenance-state.sh` prints `busy`)
- an orchestrator failover

If any of these holds before the first change, the script changes nothing and exits 10:
- both pods replicate, or neither does
- the replica's configured source is not the primary's name under the headless Service
- the replica is writable
- a pod has a named replication channel, or an empty source host
- the replica's SQL thread is not ON, or its IO thread is CONNECTING or in an unknown state
- the replica holds GTIDs that the primary lacks
- a DNS check before any change command finds that the replica's configured source does not resolve from it (the script checks DNS only if the IO thread is OFF)
- the roles change, the IO thread turns CONNECTING or unknown, or the GTID check fails, between the first read and the first change

The other outcomes of `--apply`:

| If | The script |
|---|---|
| a state read fails before any change command runs | exits 3 |
| after a change command ran, a check refuses, a change command fails or a state read fails | stops, prints both pods' states if a re-read succeeds, and exits 13 |
| the pair becomes healthy before the first change | changes nothing, prints `RECOVERED` and exits 0 |

The header lists every exit code. `mysql-fix-primary-selfcheck.sh` tests each check against a stub `kubectl`.

#### MySQL replica ahead of the primary

The replica holds transactions that the primary lacks, usually from a takeover (homelab `node-maintenance/README.md` § How a move avoids losing writes). `mysql-fix-primary.sh` refuses this case. Two signs:

- a MySQL pod crash-loops, and its `/var/lib/mysql/bootstrap.log` says `local data is ahead of the primary`
- `db-switchover.sh mysql-move` stops at postcondition 7

If the replica still runs, do not restart its pod or reboot its node before step 5 passes: after a restart it cannot rejoin.

1. List the extra transactions.

   | If | Then |
   |---|---|
   | the replica runs | read `@@gtid_executed` on the replica first, then run on the primary `SELECT GTID_SUBTRACT('<replica set>', @@gtid_executed)` |
   | the replica crash-loops | in its `pt-heartbeat` container, read the last `bootstrap failed: primary is missing <extra set>` line of `/var/lib/mysql/bootstrap.log` |

   | Result | Then |
   |---|---|
   | a GTID set | go to step 2 |
   | empty | nothing is missing. Check that both replication threads are `Yes`, then clear the stop as the alert says |
   | the query fails, for example after a stop with `postcondition 7 not checked` | keep the stop, repair the read, and repeat step 1. Replay nothing |

2. Read what the extra transactions changed, in the replica's pod. If the `mysql` container is down, use `pt-heartbeat`: it mounts the same data directory.
   ```bash
   cd /var/lib/mysql && mysqlbinlog --include-gtids='<extra set>' --base64-output=decode-rows -vv $(sed 's#^\./##' binlog.index)
   ```
3. Compare each changed row with the primary. If the primary has changed the same row since, stop and ask the owner which value wins.
4. This step writes to the production database, so get the owner's approval for the exact statements. For each extra transaction, run its change on the primary under its own GTID, one GTID at a time:
   ```sql
   SET GTID_NEXT='<uuid>:<n>'; BEGIN; <the same change>; COMMIT; SET GTID_NEXT='AUTOMATIC';
   ```
   A blank transaction (`BEGIN; COMMIT;`) drops the write for good. If the owner accepts that loss, and only then, use one.
5. Check the result.

   | If | Then |
   |---|---|
   | the replica runs | repeat the comparison of step 1: it must be empty |
   | the replica crash-loops | run on the primary `SELECT GTID_SUBTRACT('<extra set>', @@gtid_executed)`: it must be empty. The pod rejoins at its next restart, up to 5 minutes later. Then make the comparison of step 1 |

### CouchDB (StatefulSet, multi-master, ns: `databases`)
```bash
kubectl get pods -n databases -l app=couchdb -o wide
# Cluster membership / replication health
bash ~/.agents/skills/db-operations/scripts/couchdb-exec.sh /_membership   # creds on stdin, not argv
```

### Redis (Sentinel) — use helper
```bash
bash ~/.agents/skills/db-operations/scripts/redis-master.sh info   # INFO replication on current master
```
Or raw via Sentinel API:
```bash
kubectl exec -n databases sts/redis-sentinel-sentinel -- \
  redis-cli -p 26379 SENTINEL master myMaster | head -20   # sentinel port: no password
```
NOTE: `| head -1` under `set -o pipefail` SIGPIPE-kills upstream — use `| awk 'NR==1'` if scripting.

## Common Operations

### Create New Database (PostgreSQL)
```yaml
# Use CNPG Database CRD
apiVersion: postgresql.cnpg.io/v1
kind: Database
metadata:
  name: newdb
  namespace: databases
spec:
  cluster:
    name: main-postgres
  name: newdb
  owner: newuser
```

### Restart Database Pod (Safe)
WORKSTATION ONLY. The bot has no workload `patch` since 2026-08-06.
Never force-delete a DB pod (`--force`, `--grace-period=0`; AGENTS.md). A graceful delete is the
Redis method only, as the table says.

| Engine | Restart method |
|---|---|
| PostgreSQL (CNPG) | CNPG owns the pods directly, so there is no StatefulSet to restart. Use `bash ~/.agents/skills/db-operations/scripts/roll.sh databases main-postgres`; see PostgreSQL restart below |
| Redis (opstree operator) | NEVER `rollout restart` its StatefulSets: the `restartedAt` template annotation restarts the operator's non-convergent reconcile loop (2026-07-17 incident, upstream OT-CONTAINER-KIT/redis-operator#1840). Delete one pod at a time; see Redis restart below. Never `--force` |
| MySQL (Percona) | Restart it through its CR in Git; see MySQL restart below. `cluster-roll` keeps Percona in SKIP |
| CouchDB (Helm, 2 replicas) | `kubectl rollout restart statefulset/couchdb-couchdb -n databases`, then confirm `/_membership` lists both nodes before anything else touches it |

#### PostgreSQL restart

`roll.sh <ns> <cluster>` restarts every CNPG instance: it rolls the replica, promotes it, then rolls
the old primary.

- **A spec change can need it.** CNPG v1.29.x (seen on 1.29.1; not re-tested on later versions) does
  not treat `Cluster.spec.priorityClassName` and certain other soft spec fields as a rolling-update
  trigger. The edit lands in the CR, but the instance pods keep the old spec until a manual restart.
  `kubectl cnpg restart` alone rolls only the replica.
- **Writes stop briefly** at the switchover, while the primary is demoted. The Pooler and the
  Services redirect connections.
- **If `kubectl cnpg promote` fails** (for example, no eligible replica), the script aborts. The
  replica is then rolled and the primary is still on the old spec. Investigate, then run it again.
- **The script does not touch the Pooler CR.** The operator rolls the Pooler pods itself when Flux
  applies a change to it.

#### Redis restart

The data pods and the Sentinel pods need different steps. If you restart the data pods, restart the
Sentinels too: the data pods get new IPs, the Sentinels keep the old master IP, and no automatic
failover works until they restart (seen on 2026-10-02).

Data pods, `redis-replication-0` and `-1`:

1. Find the master: `redis-master.sh --label`. Restart the other pod, the replica, first.
2. `kubectl delete pod -n databases <pod>`.
3. Before the next step, wait until the new pod is Ready and both data pods agree. One must print
   `role:master` with `connected_slaves:1`, and the other `role:slave` with `master_link_status:up`.
   Ask the pods themselves. `redis-master.sh info` asks the Sentinels for the master, and they can
   still hold the old IP:

   ```bash
   for p in redis-replication-0 redis-replication-1; do
     echo "== $p"
     kubectl exec -n databases "$p" -c redis-replication -- sh -c '[ -z "${REDIS_PASSWORD:-}" ] || export REDISCLI_AUTH="$REDIS_PASSWORD"; exec redis-cli INFO replication' | grep -E '^(role|connected_slaves|master_link_status)'
   done
   ```
4. Repeat steps 2 and 3 for the master. Writes fail for a few seconds. For up to a minute both pods
   can print `role:master`, until the operator attaches the replica again.
5. Restart the Sentinels.

Sentinel pods, `redis-sentinel-sentinel-0`, `-1` and `-2`, in that order:

1. `kubectl delete pod -n databases redis-sentinel-sentinel-<n>`, then wait until the new pod is Ready
   before the next one.
2. After the last pod, all three must name the IP of the current master, and the quorum check must
   print `OK`. The operator needs about 10 seconds to set the master; until then the check prints
   `NOQUORUM`.

   ```bash
   kubectl -n databases get pod -l app=redis-replication,redis-role=master -o jsonpath='{.items[0].status.podIP}{"\n"}'
   for s in 0 1 2; do
     kubectl exec -n databases "redis-sentinel-sentinel-$s" -- redis-cli -p 26379 sentinel get-master-addr-by-name myMaster
   done
   kubectl exec -n databases redis-sentinel-sentinel-0 -- redis-cli -p 26379 sentinel ckquorum myMaster
   ```

If any check in this section still fails after 3 minutes, delete no more pods and ask the operator.
That includes a quorum check that still prints `NOQUORUM`, and Sentinels that agree on an IP that is
not the current master's.

#### MySQL restart

Restart MySQL through its CR in Git, never on the pods.

The Percona docs and the live cluster (operator 1.3.1, `crVersion` 1.3.0), both read on 2026-12-24, and the history
confirm the first four rows. Only the v1.2.0 source backs the last two. Steps 1 and 3 compare the pod
UIDs, so they show whether the restart happened.

| Source | Fact |
|---|---|
| Percona docs, "About upgrades" | with `updateStrategy: SmartUpdate`, which this cluster uses, the operator restarts the pods in order and the primary last |
| live StatefulSet `main-mysql-mysql` | its update strategy is `OnDelete`, so Kubernetes restarts no pod by itself: the operator deletes them |
| the `crVersion` 1.3.0 roll on 2026-11-03 (`HOMELAB_HISTORY.md`) | the roll moved the primary to the other node, and PriceBuddy logged read-only errors for about two minutes |
| live 1.3.1 CRD | the field `spec.mysql.annotations` exists. The options page of the Percona docs does not list it |
| operator v1.2.0, `pkg/mysql/mysql.go` | the operator merges `spec.mysql.annotations` into the MySQL pod template, so a new value gives the StatefulSet a new revision |
| operator v1.2.0, `pkg/controller/ps/upgrade.go` (`smartUpdate`) | if a backup runs or any MySQL pod is not ready, the operator waits. It retries on the next reconcile |

1. Record both pods' UIDs:
   `kubectl -n databases get pods -l 'app.kubernetes.io/instance=main-mysql,app.kubernetes.io/name=mysql' -o 'custom-columns=NAME:.metadata.name,UID:.metadata.uid,READY:.status.containerStatuses[*].ready' --no-headers`
2. Outside the nightly MySQL backup (03:15 UTC), in `infrastructure/configs/databases/mysql/cluster.yaml`, set
   `spec.mysql.annotations.homelab/restarted-at` to the current UTC time, and deploy it with
   `/gitops-workflow`.
3. Run the step 1 command until both pods show new UIDs and `true,true`. The cluster reads `ready`
   and writable before the restart too, so only the new UIDs prove it happened. If no UID changes within
   15 minutes of the reconcile, the restart can still be pending. Leave Git and the pods as they are, run
   these reads, and give their output to the operator:

   | Read | It shows |
   |---|---|
   | `kubectl -n databases get perconaservermysqlbackups,jobs` | whether a backup runs. The operator's own backups are the `perconaservermysqlbackups`. Nobody has checked whether it also waits for the nightly dump job |
   | `kubectl -n databases get sts main-mysql-mysql -o jsonpath='{.spec.template.metadata.annotations}'` | whether the new `homelab/restarted-at` value reached the pod template |
   | `kubectl -n databases get sts main-mysql-mysql -o jsonpath='{.status.currentRevision} {.status.updateRevision}'` | two different names: a template change waits for a restart, but not necessarily this one |
   | `kubectl -n percona-mysql logs deploy/ps-operator --since=30m` | a possible reason for the delay |

4. Then check `kubectl -n databases get ps main-mysql -o jsonpath='{.status.state}'` prints
   `ready`, and `mysql-exec.sh mysql "SELECT @@read_only"` prints `0` through HAProxy.
5. If the primary must go back to its node, use `/db-primary-pin`. For MySQL the skill prints the
   command. The operator runs it on the control plane.

### Scale Database
Edit the CR in Git and deploy it with `/gitops-workflow`. A live patch on these CRs is a
GitOps violation, and Flux reverts it on the next reconcile.

| Engine | File | Field |
|---|---|---|
| PostgreSQL | `infrastructure/configs/databases/postgres/cluster.yaml` | `spec.instances` |
| MySQL | `infrastructure/configs/databases/mysql/cluster.yaml` | `spec.mysql.size` |
