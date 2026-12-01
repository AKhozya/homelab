# db-switchover test fixtures

`kubectl -n databases get pods -o json` captured these bytes from the cluster on 2026-11-29 (`docs/plans/fixtures-2026-11-29-db-switchover/`, local only). The fixture keeps only the fields the script reads.

| File | Source | Edit |
|---|---|---|
| `pods.json` | `before-pods.json` | `jq` keeps `metadata.{name,namespace,uid,labels,creationTimestamp,deletionTimestamp}`, `spec.nodeName` and `status.{phase,podIP,conditions[].{type,status},containerStatuses[].{name,ready,started,state}}` of each pod; it changes no value |

The harness builds the states below at run time, because nobody captured them:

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
| `pending_replica` | `pods.json` | `jq` sets the `spec.nodeName` of `main-mysql-mysql-0` to `""`, as for a Pending pod |
| `worker_read_invalid` | none (hand-written) | the pod-list reply is `null`, a `Status` failure object, `{"items":{}}` or `not json` |
