# db-switchover test fixtures

Spike S2 captured most of these bytes from the cluster on 2026-11-29 (`docs/plans/fixtures-2026-11-29-db-switchover/`, local only; `spike-s2-capture.sh` there holds the commands).

| State | Files | Writer | Replica |
|---|---|---|---|
| default snapshot, every predicate term holds | the files without `-refreshed` | `main-mysql-mysql-0` on `worker-node-2` | `main-mysql-mysql-1` on `worker-node` |
| after the takeover and the HAProxy refresh | the `-refreshed` files | `main-mysql-mysql-1` on `worker-node` | `main-mysql-mysql-0` on `worker-node-2` |

| File | Source | Edit |
|---|---|---|
| `pods.json` | `before-pods.json` | `jq '{apiVersion, kind, metadata: {}, items: [.items[] \| {apiVersion, kind, metadata: (.metadata \| {name, namespace, uid, labels, creationTimestamp} + (if .deletionTimestamp then {deletionTimestamp} else {} end)), spec: {nodeName: .spec.nodeName}, status: (.status \| {phase, podIP, conditions: [.conditions[]? \| {type, status}], containerStatuses: [.containerStatuses[]? \| {name, ready, started, state}]})}]}'` keeps per pod its name, namespace, uid, labels, `creationTimestamp`, `deletionTimestamp`, `nodeName`, phase, `podIP`, each condition's type and status, and each container status's name, ready, started and state; it changes no value |
| `pods-refreshed.json` | `after-refresh-pods.json` | the same `jq` program |
| `orc-raft-health.json` | `raft-health.json` | none |
| `orc-raft-leader.json` | `raft-leader.json` | none |
| `orc-master.txt` | `before-orc-which-cluster-master.txt` | none |
| `orc-master-refreshed.txt` | `after-takeover-orc-which-cluster-master.txt` | none |
| `orc-cluster.json` | `before-orc-cluster.json` | none |
| `orc-cluster-refreshed.json` | `after-refresh-orc-cluster.json` | none |
| `orc-audit.json` | `audit-recovery-2026-11-29T1935.json` | none |
| `orc-blocked.json` | `before-orc-blocked-recoveries.json` | none |
| `hap0.txt`, `hap1.txt` | `before-haproxy-0-replicas.txt`, `before-haproxy-1-replicas.txt` | none |
| `hap0-refreshed.txt`, `hap1-refreshed.txt` | `after-refresh-haproxy-0-replicas.txt`, `after-refresh-haproxy-1-replicas.txt` | none |

No spike captured these files; each copies the shape the script reads:

| File | Content | Why it has this shape |
|---|---|---|
| `nodes.json` | `kubectl get nodes -o json` with the four node names and an empty `spec` each | the script reads only `metadata.name` and `spec.unschedulable` |
| `orc-raft-state.json` | `"Follower"` | the 2026-11-29 probe saw one `Leader` and two `Follower` pods (plan A13); the script reads `main-mysql-orc-1` by default |
| `sql-writer.tsv` | `0 0 - - - <gtid> 0 -`, tab-separated: no default channel (`-`) and no named channel (`0`) | one row of the state query from `db-operations/scripts/mysql-fix-primary.sh` (`-N -B`) for a server that replicates from nobody; `<gtid>` is `ExecutedGtidSet` from `before-orc-cluster.json` with its newlines removed |
| `sql-replica-of-0.tsv`, `sql-replica-of-1.tsv` | `1 1 <source> ON ON <gtid> 0 -` | the same row for a read-only replica; `<source>` is the `MasterKey.Hostname` form that orchestrator writes, `main-mysql-mysql-<N>.main-mysql-mysql.databases` |

The harness builds the states below at run time:

| Test | Source | Edit |
|---|---|---|
| `unknown_worker` | `pods.json` | `jq` drops `main-postgres-12`, so `worker-node` runs only the MySQL database pod `main-mysql-mysql-1` |
| `unknown_worker` | `pods.json` | `jq` drops `main-mysql-mysql-1`, so `worker-node` runs only the Postgres instance pod `main-postgres-12` |
| `unknown_worker` | `pods.json` | `jq` drops both, so `worker-node` runs only HAProxy, orc, pooler and other pods |
| `worker_read_retry` | none (hand-written) | the first `kubectl` call exits 1 with stderr `Unable to connect to the server`; in a second case its reply is `{"items":[1]}` |
| `worker_read_retry` | `pods.json` | first reply only: `jq` sets the `spec.nodeName` of `main-mysql-mysql-1` to `junk`, newline, `immich-vm` |
| `worker_read_retry` | `pods.json` | first reply only: `jq` drops `main-postgres-12` and sets the `app.kubernetes.io/component` label of `main-mysql-mysql-1` to the number 5 |
| `worker_read_retry` | `pods.json` | first reply only: the whole file, followed by a second document `{"items":[]}` |
| `worker_read_retry` | `pods.json` | first reply only: `jq` sets the `spec.nodeName` of `main-mysql-mysql-1` to `immich-QQvm`, then `perl` replaces `QQ` with a NUL byte |
| `pending_replica` | `pods.json` | `jq` sets the `spec.nodeName` of `main-mysql-mysql-1` to `""`, as for a Pending pod |
| `worker_read_invalid` | none (hand-written) | the pod-list reply is `null`, a `Status` failure object, `{"items":{}}` or `not json` |
| `missing_pod`, `empty_node_name`, `replica_same_node`, `replica_pod_starting` | `pods.json` | `jq` drops `main-mysql-mysql-1`, or sets the `spec.nodeName` of one MySQL pod to `""` or to the writer's node, or empties its `status.podIP` |
| `replica_not_ready`, `replica_rejoins` | `pods.json` | `jq` sets the `Ready` condition of `main-mysql-mysql-1` to `"False"` |
| `replica_pod_starting` | `pods.json` | `jq` sets the `mysql` container state of `main-mysql-mysql-1` to `{"waiting": {"reason": "PodInitializing"}}` |
| `orc_pod_on_worker_uses_other` | `pods.json` | `jq` sets the `Ready` condition of `main-mysql-orc-1` to `"False"`; or moves it to `worker-node-2` and gives `main-mysql-orc-2` a `deletionTimestamp` |
| `raft_*` | none (hand-written) | `"unhealthy"`, `null`, an error object, `"10.43.120.256:10008"`, `"10.43.120.25:0"`, `"10.43.120.25"`; and the valid `"Leader"` and `"192.168.1.127:65535"` |
| `recovery_*` | none (hand-written) | the audit reply is `{"Code":"OK"}`, `[{}]`, empty or `null` |
| `recovery_active_ours`, `recovery_active_other_cluster`, `state_changes_during_catchup` | `orc-audit.json` | `jq` sets `IsActive` of the first record to `true`, and for the other cluster its `ClusterAlias` to `other.databases` |
| `blocked_*` | none (hand-written) | one element with the fields of `BlockedTopologyRecovery` (orchestrator `v3.2.6-19`, `go/logic/topology_recovery.go:84-90`): `ClusterName` `main-mysql-mysql-1.main-mysql-mysql.databases:3306`, the same with a trailing `x`, `other-db-0.other:3306`, `""`, or no `ClusterName` |
| `replica_downtimed`, `catchup_poll_logs_term` | `orc-cluster.json` | `jq` sets `IsDowntimed` of `main-mysql-mysql-1` to `true` and `DowntimeReason` to `lost-in-recovery`, as `after-takeover-orc-cluster.json` shows for a demoted master |
| `orc_replica_record` | `orc-cluster.json` | `jq` drops the record of `main-mysql-mysql-1`; or adds a second copy of it; or removes its `Key.Port`; or replaces it with a copy whose `IsDowntimed` is `true` and a healthy copy with `Key.Port` 3307, in both orders. The first two edits also run with `report`, and with `mysql-move` while the `spec.nodeName` of `main-mysql-mysql-1` is `""` |
| `replica_lagging_*`, `replica_catches_up`, `mysql_check_on_cordoned_worker` | `orc-cluster.json` | `jq` sets `SecondsBehindMaster` of `main-mysql-mysql-1` to `{"Int64": 12, "Valid": true}`, or to `Valid: false` |
| term 2 and term 7 tests | `sql-*.tsv` | one field of the row changes: `read_only`, `super_read_only`, the source host, the IO state (`CONNECTING`), the applier state (`OFF`) or the named-channel count |
| `circular_at_start` | `sql-writer.tsv` | the writer's source becomes the replica's FQDN, the replica's IP `10.42.1.172` or `?`, or its named-channel count becomes 1; each also with the `spec.nodeName` of `main-mysql-mysql-1` set to `""`; its phase stays `Running` |
| `deadline_keeps_writer` | none | the SQL read of `main-mysql-mysql-1` stalls past the deadline |
| `snapshot_pod_list_retry` | `pods.json` | first snapshot reply only: `main-mysql-mysql-1` gets the `podIP` `10.42.1.256`, the `mysql` container state `{"running": false}`, the name `main-mysql-mysql-1x`, or the boolean `true` as its `Ready` status |
| `orc_master_lines` | `orc-master.txt` | its line followed by a blank line; its line with no newline |
| `catchup_bound_cuts_a_poll`, the raft-leader read | `orc-cluster.json` | The replica lags 12 s, and the `raft-leader` read of poll 2 stalls. The catch-up wait is 300 s; when poll 2 starts that read, the test sets the bound 1 s ahead and gives the read a 1 s timeout. The bound cuts the read, and the script skips with poll 1's code |
| `catchup_bound_cuts_a_poll`, the writer's SQL read | the `*-refreshed` files, `orc-cluster-refreshed.json` | The replica `main-mysql-mysql-0` lags 12 s, and the SQL read of the writer `main-mysql-mysql-1` in poll 2 stalls. The timer setup is the same as for the raft-leader read. The bound cuts the read, and the script skips with poll 1's code |
| `catchup_bound_cuts_a_poll`, attempt 3 | `orc-cluster.json` | The replica lags 12 s. In poll 2, attempts 1 and 2 of the `raft-leader` read exit 1 and attempt 3 stalls. When attempt 3 starts, the test sets the bound and that attempt's limit 1 s ahead and gives it a 1 s timeout. The bound cuts the read, and the script skips with poll 1's code |
| `catchup_late_resume`, poll 2 never starts a read | `orc-cluster.json` | The replica lags 12 s. When poll 2 starts, the test sets the catch-up bound 2 s in the past and the deadline 1 s in the past. Poll 2's first read does not start, and the script skips with `deadline` |
| `catchup_late_resume`, the bound kills a read | `orc-cluster.json` | The replica lags 12 s, and the `raft-leader` read of poll 2 stalls. When poll 2 starts that read, the test sets the catch-up bound 1 s ahead, the deadline 1 s after the bound, and a 1 s timeout for the read. The bound kills the read; the test then waits for the deadline before the script goes on. The script skips with `deadline` |
| `reply_trailing_newlines` | `pods.json` | the whole file followed by 20000 newlines |
| `catchup_deadline_in_sleep`, a capped pause | `orc-cluster.json` | The replica lags 12 s, with the production interval. After poll 1 the test sets the catch-up bound and the deadline to the same second, at most 1 s ahead, and gives the pause 1.234567 s left. The script requests a 1.234567 s sleep and skips with `deadline` |
| `catchup_deadline_in_sleep`, no time left | `orc-cluster.json` | The replica lags 12 s, with the production interval. After poll 1 the test sets the catch-up bound and the deadline to the current second and gives the pause 0 s left. The script requests no sleep and skips with `deadline` |
| `catchup_bound_computed` | none | The default snapshot, with a catch-up wait of 7 s. The test records the second that mysql_catchup's first clock read returns. The logged bound is that second plus 7 |
| `catchup_completed_after_bound` | `pods.json`, `orc-audit.json`, `orc-cluster.json` | The replica lags 12 s in poll 1. In poll 2, `main-mysql-mysql-1` has the `spec.nodeName` `""` and no `podIP` (its phase stays `Running`), and the first audit record is active. The catch-up wait is 300 s; when poll 2 completes, the test moves the bound to the current second. The script skips with `recovery-in-progress` |
| `replica_io_stops_after_catchup` | `orc-cluster.json`, `sql-replica-of-0.tsv` | The replica lags 12 s in poll 1; from poll 2 on its lag is 0 and its IO state is `CONNECTING`. The catch-up wait is 300 s; when poll 2 completes, the test moves the bound to the current second. The script skips with `replica-unhealthy`, and the last wait names IO |
| `replica_pod_starting` | `orc-cluster.json` | in poll 1 the replica's record has `SecondsBehindMaster` `{"Int64": 7, "Valid": true}` |
| `poll_interval`, read retries | none (hand-written) | The first two pod-list reads exit 1. The test runs once with the production interval and once with 0.1 s. The `log-sleep` stub records each pause between the three reads |
| `poll_interval`, catch-up poll | `orc-cluster.json` | The replica lags 12 s in poll 1. The test runs once with the production interval and once with 0.1 s. The `log-sleep` stub records the pause between poll 1 and poll 2 |
| `poll_interval`, a retry near the deadline | none (hand-written) | Every pod-list read exits 1, with the production interval. After attempt 1 the test sets the deadline at most 1 s ahead and gives the pause 1.234567 s left; in a second case, the deadline is the current second and the pause has 0 s left. The script requests a 1.234567 s sleep, or no sleep, and the read ends with `deadline` |
| `poll_interval`, a poll near the bound | `orc-cluster.json` | The replica always lags 12 s, with the production interval. After poll 1 the test sets the catch-up bound at most 1 s ahead and gives the pause 1.234567 s left; in a second case, the bound is the current second and the pause has 0 s left. The script requests a 1.234567 s sleep, or no sleep, and skips with `replica-unhealthy` |
| `orc_http_error` | none (hand-written) | the blocked-recoveries body `[]` with an `.http` file holding the status `500`, `302`, `200` or `203` |
| `read_failure_hides_reply` | none (hand-written) | a fake reply, a fake reply with a NUL byte, or a fake stderr line, each holding the fixture password of the client that reads it |
| `orc_sql_disagree` | `orc-master-refreshed.txt` | none: orchestrator names `main-mysql-mysql-1` while SQL shows `main-mysql-mysql-0` writable |
| `haproxy_stale_before_move` | `hap1-refreshed.txt` | none: the list names the writer; also a list with no `server` line, `hap0.txt` cut after its seventh line, `hap0.txt` with only field 3 of its `server` line naming the writer `10-42-2-103`, and `hap0.txt` with its `server` line twice |
| `writer_moves_during_catchup`, `retry_after_completed_move` | the `*-refreshed` files and `sql-replica-of-1.tsv`, `sql-writer.tsv` | none: the writer is `main-mysql-mysql-1` on `worker-node` |
| `source_node_cordoned`, `replica_node_unschedulable` and other cordon tests | `nodes.json` | `jq` sets `spec.unschedulable` of one node to `true` |
| `replica_node_unschedulable` | `pods.json` | `jq` moves `main-mysql-mysql-1` to `immich-vm`, which runs no HAProxy pod |
| `no_orc_answers` | the pod's secret files | the file holds `wrong` while the fake server expects the fixture password |
