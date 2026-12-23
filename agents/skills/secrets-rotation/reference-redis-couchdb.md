# Redis and CouchDB rotation (run 2026-10-02)

## Redis (opstree redis-ha): three passes, old and new overlap

Redis accepts several passwords per ACL user, so every user holds OLD and NEW until every reader has
NEW. `rotate-redis-users.sh` edits the SOPS files. After each pass, its `status` command shows the
token counts and whether Redis accepts every copy.

| ACL user | Who logs in with it |
|---|---|
| `immich`, `paperless`, `blocky` | that app |
| `admin` | the replica (`masteruser`), and `redis-master.sh exec` |
| `default` | the operator, its probe, the exporter and the Sentinels. It has the same password as `admin`, and the script keeps the two equal in every pass |

| Pass | `rotate-redis-users.sh` | Then | Done 2026-10-02 |
|---|---|---|---|
| 1 | ACL `>OLD >NEW` for every user; app keys + consumers → NEW | commit, merge, fr; `redis-restart.sh replication <sha>`, then `redis-restart.sh sentinel <sha>`; cycle paperless, immich, blocky (least critical first: blocky is DNS) | yes, but without the Sentinel restart, so automatic failover did not work until pass 2 |
| 2 | `admin-password` → NEW (2nd ACL token; rerun is a no-op) | commit, merge, fr; `redis-restart.sh replication <sha>`, then `redis-restart.sh sentinel <sha>` | Sentinel restart only |
| 3 | ACL keeps only NEW | commit, merge, fr; `redis-acl-drop-old.sh` (no restart) | yes |

What the run showed:

| Observation | Consequence |
|---|---|
| The ACL Secret is mounted with `subPath` | a running pod never sees the new file, so `ACL LOAD` re-reads the old one; only a restart or a runtime `ACL SETUSER` changes the live ACL |
| A replication restart can leave both pods `role:master` until the operator re-attaches the replica (~50s on 2026-10-02) | the label-based `redis-replication-master` Service has no stable target meanwhile; `redis-restart.sh` waits until one master has one replica with the link up |
| A replication restart gives both pods new IPs; the sentinels keep monitoring the dead master IP (`s_down,o_down`, failover stuck) | no automatic failover until the sentinels restart. After a sentinel restart the operator needs ~10s to set the master (`NOQUORUM` until then); `redis-restart.sh sentinel` waits until all three name the current master and quorum is OK |
| The Redis pods read `admin-password` as `REDIS_PASSWORD` only at start | pass 2 needs the replication restart too. `redis-acl-drop-old.sh` refuses to run while a pod still holds OLD |
| `ACL SETUSER <user> !<hash>` removes OLD from a running pod | pass 3 needs no restart. ACL changes do not replicate, so `redis-acl-drop-old.sh` runs on every pod and exits 1 unless every user holds only NEW |
| blocky sets redis `required: false` (since 2026-11-09) | If a blocky pod cannot log in, it still serves DNS, but without the shared cache. Only a WARN log line shows that. Cycle blocky last, and only after Redis accepts NEW |
| Not tried yet: `ACL SETUSER <user> #<sha256(NEW)>` (pass 1) and `SENTINEL SET myMaster auth-pass` (pass 2) at runtime | could make the whole rotation restart-free; test on a scratch Redis before using it live |

Proof per consumer: list the master's connections and look for `user=<app>` from the new pod's IP.
Redis refuses a client that does not log in (`NOAUTH`). `redis-master.sh exec` logs in as `admin`
with the password the Sentinel pod holds, and it asks the Sentinels for the master. So run it only
after `redis-restart.sh sentinel` of the same pass printed `settled:` (not run here against the live
cluster):

```bash
bash ~/.agents/skills/db-operations/scripts/redis-master.sh exec CLIENT LIST | grep 'user=<app>'
```

## CouchDB admin

Three SOPS copies (see `docs/SECRETS_ROTATION.md` Standard section). Rotate them by value (one new
password into every copy that holds the old one). Then, per pod: delete it, wait for the new pod
to be Ready, and require the login and membership proof below before deleting the other pod.

Why a pod restart applies it: the image entrypoint writes `[admins] <user> = <COUCHDB_PASSWORD>`
into `/opt/couchdb/etc/local.d/docker.ini` if no admin of that name is defined, and `local.d` is not
mounted, so every new container starts without one and takes the env value. The data PVC holds no
admin. While one pod has restarted and the other has not, the two nodes disagree for a minute or
two.

Obsidian LiveSync on the operator's devices logs in as this admin user, not as the sync user
(operator, 2026-10-06). The plugin's database-configuration fixes change CouchDB server settings.
The sync user is admin of `obsidian-personal` only. After the 2026-10-02 rotation, CouchDB logged
401 for the devices' sync requests, through Cloudflare and from the LAN.

Proof per pod: `curl -u "$COUCHDB_USER:$COUCHDB_PASSWORD" http://127.0.0.1:5984/_session` inside
the pod (its env holds the new Secret value) returns 200, and `_membership` lists both nodes in `all_nodes` and `cluster_nodes`.

If both pods pass, stop and tell the operator to put the new password into LiveSync on every
device. 1Password holds no copy. The operator reads it with
`sops -d --extract '["stringData"]["adminPassword"]' infrastructure/configs/databases/couchdb/admin-secret.yaml`.

The next morning's `backup-nightly-verify` confirms the backup CronJob.
