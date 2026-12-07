# n8n liveness restart — proof at a planned switchover

**Created**: 2026-12-07

Since 2026-12-07 the kubelet restarts n8n if `/healthz/readiness` fails 20 liveness samples in a row, 30 s apart (`apps/n8n/deployment.yaml`). No run has shown yet that this restart clears a stuck database pool. Run this checklist at the next planned `main-postgres` switchover. The switchover needs the operator's approval.

Until a run records outcome B, delete the stuck pod by hand if n8n stays NotReady after a Postgres event: `kubectl -n n8n delete pod -l app=n8n`. `restart-workload.sh` refuses this case, because the only replica is already unready. During a proof run, collect the evidence below before you delete the pod. If service needs an earlier delete, record it; the run is then E.

## Checklist

1. Before the run, record the n8n pod name, pod UID, container ID and restart count (the baseline). The container must show `started: true` and `ready: true`.
2. Before the run, record the UID and `count` of each existing liveness `Unhealthy` event for the pod. The kubelet merges repeated events into one and raises its `count`, so only increments after this baseline count.
3. From the baseline to the end of the run, watch the pod's Ready condition and record each change:
   `kubectl -n n8n get pod -l app=n8n -w -o custom-columns='UID:.metadata.uid,READY:.status.conditions[?(@.type=="Ready")].status,SINCE:.status.conditions[?(@.type=="Ready")].lastTransitionTime'`
4. At the baseline, start a timestamped copy of the n8n container's log and keep it to the end of the run: `kubectl -n n8n logs -f --timestamps "$pod" -c n8n`, with `$pod` set to the step 1 pod name.
5. During the run, record each liveness `Unhealthy` event with its UID, `count`, `firstTimestamp` and `lastTimestamp`.
6. If the old container logs "no pooled connection free" and readiness returns 503, check the route n8n uses:
   - the CNPG cluster reports healthy
   - a pooler-backed app other than n8n (mealie, paperless-ngx or linkwarden) is Ready
   - a fresh connection from the n8n pod's network namespace runs `SELECT 1` as user `n8n` against database `n8n` at `main-postgres-rw-pooler.databases.svc:5432`, with the credentials from the `n8n-env` Secret. `SELECT 1` must return `1`. Use an ephemeral debug container in the pod with the pinned postgres image, or `node` in the n8n container with its bundled `pg` module. Record the time
7. If the kubelet emits a `Killing` event "failed liveness probe", record it with the baseline pod UID and its time.
8. If the replacement container starts, record its container ID and `startedAt`. Check that the ID differs from the baseline and that the restart count is the baseline plus 1.
9. After the replacement is Ready, check that readiness returns 200 for at least 1 min and that the n8n editor loads its workflow list. The monitor sets `connected` only after a ping through the pool succeeds, every 2 s.
10. At the end of step 9, check again that the pod UID is the baseline UID, the container ID is the one from step 8, and the restart count is the baseline plus 1.
11. Record three intervals:
    - from the first failed liveness sample of the unbroken run that led to the kill, to the kill. If the events do not show where that run started, record it as unknown
    - from the successful `SELECT 1` to the kill
    - from the kill to Ready
12. If no `Killing` event occurs, check the evidence for outcome D:
    - T0 is the first "Database ping failed" line after the last "Database connection recovered" line in the step 4 log, or the first "Database ping failed" line if there is no recovery line
    - the step 4 log has no gap from T0 to the end, so `connected` stays false, readiness answers 503 and no liveness sample can pass after T0
    - the liveness `Unhealthy` count increases by at least 20 after T0, above the step 2 baseline
    - a "no pooled connection free" line and a full set of step 6 route checks come at or after T0. If none does, rule out D
    - the pod's events, complete for the window, hold no `Killing` event
    - the restart count equals the baseline
    - the baseline container still runs 30 s (the grace period) after the 20th failure after T0

## Outcomes

Each outcome needs all of its evidence. Evaluate U and A to D first. E is the fallback: a run that matches none of them, or more than one. B, C and D need step 6; U and A do not.

| Outcome | Evidence | Then |
|---|---|---|
| U: n8n never lost readiness | step 3 shows Ready true for the whole run; identity and restart count equal the baseline | record it; the restart path stays unproven |
| A: n8n recovers by itself | step 3 shows Ready false, then true, before any `Killing` event; identity and restart count equal the baseline | record it; the restart path stays unproven |
| B: the kubelet restarts a stuck n8n and it recovers | steps 6 to 10 all hold; no manual delete | update the memory notes and the cluster-reboot incident record; the manual delete above stops being the first remedy |
| C: the restart does not bring n8n back | steps 6 to 8 hold; the step 6 `SELECT 1` from the pod returns `1` again after the replacement starts, and repeats every 5 min keep returning `1`; no Ready within 30 min of the replacement's `startedAt`; to the end of that window the pod UID, the step 8 container ID and the baseline-plus-1 restart count stay the same | revert or redesign |
| D: the kubelet does not restart n8n | step 1 records `started: true` and `ready: true`; every check in step 12 holds | find why |
| E: none of the above, or more than one | | inconclusive; keep the manual delete as the remedy |
