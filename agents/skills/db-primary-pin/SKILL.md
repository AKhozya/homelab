---
name: db-primary-pin
description: >-
  Pin homelab DB primary (CNPG / Percona MySQL) to a target node. Use when "make sure DB primary on W1" / "switchover Postgres to <node>".
  CNPG: `cnpg promote` with verify, refused while a node-maintenance reboot run is active.
  Percona: prints the root command to run on the CP (`db-switchover.sh mysql-move`).
  Redis is NOT pinnable — operator repairs topology; skill reports Redis placement read-only. Pin is best-effort — operator may re-fail-over under outage.
user-invocable: false
---

# DB primary node-pin

## Fast path

```bash
bash ~/.agents/skills/db-primary-pin/scripts/pin.sh <engine> <cluster> <target-node>
```

- `<engine>`: `cnpg` | `percona` (`redis` = read-only placement report, see Caveats)
- `<cluster>`: ns-qualified for cnpg/percona (`databases/main-postgres`, `databases/main-mysql`), or just cluster ns for redis (`databases`)
- `<target-node>`: e.g. `worker-node`, `worker-node-2`

Examples:
```bash
bash ~/.agents/skills/db-primary-pin/scripts/pin.sh cnpg databases/main-postgres worker-node
bash ~/.agents/skills/db-primary-pin/scripts/pin.sh percona databases/main-mysql worker-node
```

| Exit | Means |
|---|---|
| 0 | done, or the primary already runs on the node |
| 1 | error, for example: a read failed, a wait timed out, no CNPG replica runs on the node, or the MySQL pods do not carry exactly one primary label |
| 2 | bad arguments: no node, a node with no MySQL pod, or a Percona cluster other than `databases/main-mysql` |
| 3 | CNPG refused: a node-maintenance reboot run is active, or its state could not be read |
| 4 | Percona: run the printed command on the CP |

## Percona

`pin.sh` does not move MySQL. A move needs root on the CP, where `db-switchover.sh` holds the node-maintenance lock and restarts the HAProxy pods after the takeover. `pin.sh` reads the `mysql.percona.com/primary` pod label and takes the first row that applies:

| If | Then |
|---|---|
| the cluster is not `databases/main-mysql` | prints no command and exits 2 |
| the node is empty or runs no MySQL pod | prints no command and exits 2 |
| not exactly one pod carries the primary label | exit 1 |
| the primary already runs on the node | exit 0, `already on <node>` |
| the node runs the replica | exit 4; prints `sudo /etc/node-maintenance/bin/db-switchover.sh mysql-move <node of the primary>`. The operator runs it on the CP (`ssh -t -p 65300 akhozya@gmk-k3s-control-plane '<command>'`) |

`mysql-move <worker>` moves the primary off that worker. If the cluster has two MySQL pods, the other pod becomes primary. The header of `db-switchover.sh` gives its result line and exit codes.

## CNPG

If the primary already runs on the node, `pin.sh` exits 0 without any other check. Otherwise it needs a replica on the node, then runs `/etc/node-maintenance/bin/maintenance-state.sh` on the CP over SSH (no sudo):

| If the state check | Then |
|---|---|
| prints `idle` and exits 0 | promote, then wait for the new primary and 2/2 ready instances |
| prints `busy` or `unknown` | exit 3, no promotion |
| fails, or prints anything else | exit 3, `could not check the maintenance state` |

**Residual risk:** `pin.sh` cannot take the CP lock from the Mac. If a reboot run starts after the check, `pin.sh` can still promote the replica. Do not run a CNPG pin near the weekly run (Saturday 04:30 UTC).

If a CNPG pin from the claude-telegram pod reaches the maintenance check, the CP's forced SSH command refuses `maintenance-state.sh` and `pin.sh` exits 3. Run the pin from the Mac.

## Caveats

- **A takeover outside `db-switchover.sh` leaves HAProxy stale.** HAProxy writes its `mysql-replicas` server list when its pod starts, and a role swap keeps the pod IPs. Port 3307 then points only at the new primary, its replica check fails, and `MySQLReplicaExporterDown` fires (2026-11-03). `db-switchover.sh` restarts the proxies itself. After an orchestrator failover, check by hand: `kubectl -n databases exec main-mysql-haproxy-0 -c haproxy -- sed -n '/backend mysql-replicas/,/backend mysql-x/p' /etc/haproxy/mysql/haproxy.cfg` must list the current replica's pod IP. Fix: `kubectl -n databases delete pod main-mysql-haproxy-1`, wait for Ready, then the same for `-0`.
- **Redis pin RETIRED (2026-07-04).** ot redis-operator records `RedisReplication .status.masterNode` and actively repairs topology — 3 consecutive sentinel failovers all bounced back within seconds (W2→W1 attempt); each churns immich/paperless connections. Script's `redis` mode now only REPORTS placement and hard-fails on mismatch. Accept placement (apps use master-following Service — cosmetic while replication healthy); revisit if the CRD ever grows a preferred-master knob (none as of operator chart 2026-07). Diagnostic signature: `master_replid2` non-zero = swap-then-bounce.
- **After any Redis failover, check immich.** ioredis SentinelConnector spews reconnect stacks during the transition — usually self-recovers <3min (2026-06-05: 90 error lines then clean); if errors persist past ~5min it's the stale-connection case (2026-05-31) → `~/.agents/skills/_shared/restart-workload.sh immich app.kubernetes.io/name=immich-server` (immich-server is an app Deployment, not a database, so a pod cycle is fine; the bot has no workload `patch` since 2026-08-06). Verify: `kubectl logs -n immich deploy/immich-server --since=60s | grep -ci ioredis` → expect 0.
- **Percona with no primary is out of scope.** `pin.sh` exits 1 with `expected one pod labelled as the MySQL primary`. Follow `db-operations/reference-ops.md` (two "(replica)" blocks) and memory `gotcha_cp_igc_link_flap`.
- **Percona `downtimed` flag** appears briefly on old primary after orchestrator takeover. Auto-clears within minutes; not an error.
- **CNPG promote** doesn't restart pods, only switches primary role. Spec-change restarts need `/cnpg-full-roll`.
- **Pin drifts SILENTLY on spurious failover.** 2026-06-04: cnpg-operator (leader on wn2, flaky VXLAN) declared the healthy W1 primary dead → failover moved primary to wn2; nothing alerted, found a day later via flannel TX-drop forensics. After ANY node/network incident: `kubectl get cluster main-postgres -n databases -o jsonpath='{.status.currentPrimary}'` + Percona/Redis equivalents, re-pin if drifted. Mitigations live since `47fbf602`: `failoverDelay: 30` + operator nodeAffinity off wn2 (memory: gotcha_worker_node2_flannel_dns).

## Tests

`scripts/pin.test.sh` stubs `kubectl` and `ssh`; it touches no cluster. Run it after any change to `pin.sh`.

## See also

- `[[gotchas]]` "DB primary node-pin patterns" — per-engine command details.
- `/cnpg-full-roll` skill — full instance restart for CNPG spec changes.
- `/db-operations` skill — connection patterns + admin queries.
