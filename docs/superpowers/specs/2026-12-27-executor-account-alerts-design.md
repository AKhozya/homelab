# Executor app-account alerts: design

**Goal:** an alert within about an hour when one Executor app can no longer reach its upstream service, because its key or sign-in broke. Phase 2 design, D3c; plan Task 6b.

**Route P:** every app gets a probe call, one read tool through a dedicated bot connection. The cluster holds no owner token.

The owner confirmed the route, the hourly schedule, all five apps and the `monitor` account by approving this design on 2026-12-27 ("ok"; merged in PR #1951).

## Monitored set

Every app whose move finished (phase 2 Tasks 3–6, all merged by PR #1950):

| App | Probe tool | Input | Failure the probe reports |
| --- | --- | --- | --- |
| `exa` | `web_search_exa` | `{"query":"executor health probe","objective":"connection check","numResults":1}` | wrong key: `isError: true` (spike S7) |
| `context7` | `resolve-library-id` | `{"query":"Kustomization dependsOn","libraryName":"flux"}` | wrong key: `isError: true` (spike S7) |
| `voiceflow` | `vf_workspace_list` | `{}` | not tested: a wrong key is expected to give `isError: true`, as for Exa. Step 6 does not cover it; a separate check is still to come |
| `agentic-coding-school` | `list_classes` | `{}` | not tested: no service offers a way to break the sign-in on purpose (accepted gap, owner 2026-12-27) |
| `superlogical` | `list_changelog` | `{}` | as agentic-coding-school |

Hourly, that is 24 calls a day per app (owner's schedule, 2026-12-27).

## Parts

| Part | What | Where |
| --- | --- | --- |
| member | `monitor` (owner keeps its password in 1Password), in a new group `monitors` | Executor dashboard |
| audiences | `monitors` added to each app in the monitored set | Executor dashboard |
| connection | `monitor`, signed in as `monitor`, Specific tools: the probe tool of each app only. Never added to `mac` or `percy` | Executor dashboard |
| grant | a device sign-in. The owner runs a new script, `scripts/seed-monitor-grant.mjs`, and approves the sign-in as `monitor`, with Approvals "Automatic" and Tools "All tools" | the owner's Mac |
| seed Secret | `executor-monitor-seed` (SOPS): `client_id`, `refresh_token`, `seed_id`: the UTC time the script ran, as `YYYY-MM-DDTHH:MM:SSZ`, so later seeds sort higher | `apps/executor/` |
| runtime Secret | `executor-monitor-grant`: the same three keys. The Job rewrites them each run. Git holds it with empty values and the annotation `kustomize.toolkit.fluxcd.io/ssa: IfNotPresent`, so Flux creates it once and never overwrites it | `apps/executor/` |
| push Secret | `executor-monitor-push` (SOPS): one Uptime Kuma push token per app, and the `monitor` connection UUID | `apps/executor/` |
| Job | CronJob `executor-account-health`, `schedule: "17 * * * *"`, `concurrencyPolicy: Forbid`, `startingDeadlineSeconds: 900`, `activeDeadlineSeconds: 600`, `backoffLimit: 0`. Its pod template carries the label `app.kubernetes.io/name: executor-account-health`, which the NetworkPolicy rules select (Job names change each run). A pinned `node` image runs `scripts/account-health.mjs` with `scripts/lib.mjs` and the probe list `scripts/account-health-probes.json`, all from a `configMapGenerator` | `apps/executor/` |
| RBAC | ServiceAccount `executor-account-health`; a Role with two rules: `get` and `update` on the Secret `executor-monitor-grant`, and `get` on `executor-monitor-seed`, each by `resourceNames`. The Job mounts the push Secret as a volume and has no API access to it. Task 6b asked for one Secret only; the seed read is a deliberate addition, which the takeover rule needs | `apps/executor/` |
| push monitors | one Uptime Kuma push monitor per app, named `executor: <app>`, heartbeat interval 5400 s, 0 retries | Uptime Kuma; the author made them on 2026-12-27, paused so they cannot alert before the Job is deployed. The Job never resumes a monitor: resume all five before the first run |
| alert | none new: `UptimeKumaMonitorDown` fires after a monitor is down for 5 min. A run that exits 1 also fires the existing `JobFailed` after 5 min. Telegram shows only an alert's summary, so for these monitors and Jobs the summary names the README's next step, as the Job's `FAIL:` line does (owner, 2026-12-28) | `monitoring/configs/victoria-metrics/vmrules.yaml` |

## One run

1. Read both grant Secrets. If a `seed_id` that is not empty does not match `YYYY-MM-DDTHH:MM:SSZ`, stop: push nothing, exit 1.
2. Pick the grant. Use the seed's `client_id` and `refresh_token` if the runtime Secret is empty or the seed's `seed_id` sorts after the runtime's. Otherwise use the runtime Secret's. A new seed takes over on the next run. An older seed, for example after a Git revert, never replaces a newer runtime grant. If the runtime Secret is only partly filled and no newer seed exists, stop: push nothing, exit 1.

   Tests:
   - an empty runtime Secret
   - a newer seed
   - an older seed
   - an equal `seed_id`
   - a malformed `seed_id`
   - a partly filled runtime Secret with an older, equal or newer seed

3. Refresh: `POST` the token endpoint with `grant_type=refresh_token`. The token endpoint and the MCP URL are Executor's public URLs; the Job sends them to `http://executor.executor.svc.cluster.local:4400`. `lib.mjs`'s `endpoint()` does this today only for a `localhost` base (the drill); `isLocal()` gains that Service host, with a test.
4. Write the new refresh token, the `client_id` and the `seed_id` it came from to `executor-monitor-grant`, with an `update` that carries the `resourceVersion` it read.
5. If the refresh or the write fails, stop: push nothing, exit 1. Every monitor then misses its heartbeat and goes down. Executor rotates refresh tokens, so after a failed write the grant may be lost. The owner then runs the README's re-grant step, which makes a new seed.
6. For each app: one `call` of its probe tool on `/mcp?connection=<monitor UUID>`, 60 s timeout.

   The reply is `structuredContent.execution`, whose `value` is an array with one entry per call (fixtures `call-ok.json`, `call-grant-forbidden.json`). Rows apply in order; the first that fits decides:

   | Result | Push |
   | --- | --- |
   | HTTP error, timeout, unreadable reply, `execution.ok` not true, `value` not an array of exactly one entry, or that entry's `ok` not true (Executor's own errors, `GrantForbidden` included) | nothing: the monitor goes down by missed heartbeat |
   | the entry's `value.isError` is true: the upstream refused | `down`, with the fixed message `upstream error`. The Job never logs or pushes the reply text: an Exa reply over 1 MiB can carry the key (README, 1 MiB rule) |
   | the entry's `value.content` is an array | `up` |
   | anything else | nothing |

   Tests:
   - the recorded `call-grant-forbidden.json` reply: nothing
   - the recorded `call-ok.json` reply: `up`
   - a reply with `isError: true`: `down`

7. Push: `GET http://uptime-kuma.uptime-kuma.svc.cluster.local:3001/api/push/<token>?status=up|down&msg=<text>`.

**Timing.** The heartbeat interval is 5400 s. A healthy monitor stays up if each run starts within 900 s of its hour (`startingDeadlineSeconds`) and ends within 600 s: 3600 + 900 + 600 = 5100 s. Kubernetes skips a run that cannot start within 900 s. One skipped run, or one failed run, misses a heartbeat: the monitor goes down 5400 s after the last push and alerts 5 min later. The owner gets that alert even when every service is fine; it means the monitoring itself missed an hour.

| Failure | Alert after |
| --- | --- |
| the upstream refuses the key or sign-in | the next hourly run, then 5 min of `UptimeKumaMonitorDown` |
| an Executor error, or no run at all | up to 5400 s after the last push, then 5 min |

## Network

| Rule | Policy | Owner kustomization |
| --- | --- | --- |
| Job egress: DNS (the shared `allow-dns-egress` component skips Job pods), Executor 4400, Uptime Kuma 3001, Kubernetes API on the node IPs, TCP 6443 | new `executor-account-health` NetworkPolicy, `podSelector` on the Job's pod label | `apps/executor/` |
| Executor ingress from the Job on 4400 | a rule in `apps/executor/networkpolicy.yaml` | `apps/executor/` |
| Uptime Kuma ingress from the Job on 3001 | a rule in `apps/uptime-kuma/networkpolicy.yaml`: `namespaceSelector` `executor` AND `podSelector` the Job's label | `apps/uptime-kuma/` |

## Failure checks before the merge counts as done

| Check | How | Expected |
| --- | --- | --- |
| healthy (plan step 5) | resume the five push monitors and check that Uptime Kuma shows them active; then two scheduled runs, the second using the grant the first saved | every monitor up; the first log shows `grant: seed`, the second `grant: saved`; each shows `grant saved` and one `<app>: up` per app |
| 6.1 missed heartbeat | suspend the CronJob through a PR, then resume it through a PR | every monitor goes down after 5400 s and the alert fires; after the resume, all come back up and the alert clears |
| 6.2 wrong key | on the live instance, a copy of the Context7 app (`health-probe`, audience `monitors` only) with a push monitor; the owner swaps in a wrong key, then restores it | its log shows `health-probe: down`, Uptime Kuma shows the message `upstream error`, the monitor goes down and the alert fires; after the restore it comes back up |
| 6.3 failed save | drop `update` from the Role through a PR; after the next run, suspend the CronJob through a PR and wait until no Job runs; restore `update` and re-grant with the README steps in one PR; once every monitor has alerted, resume through a PR | the first run exits 1 and pushes nothing; every monitor goes down by missed heartbeat and alerts; after the resume, the re-grant brings them back up |

The plan's step 6 gives the actions in order. Step 6 does not test a wrong Voiceflow key: assumption 5 stays open until a separate check.

## Rebuild

A rebuild loses the `monitor` member, group, audiences, connection and its tool selection. The README's rebuild steps gain these steps:

1. Remake the `monitor` member, the `monitors` group and the audiences.
2. Remake the `monitor` connection with its old UUID, through the API route in rebuild step 9, with Specific tools: only the five probe tools in "Monitored set". A new connection allows every tool by default, so check the selection before step 4.
3. If the connection gets a new UUID, put it in `executor-monitor-push`.
4. The owner runs `seed-monitor-grant.mjs` and approves the sign-in as `monitor`.
5. If Uptime Kuma loses its monitors too, the owner remakes them.
6. If the owner remakes the monitors in step 5, put their new push tokens in `executor-monitor-push`.
7. Encrypt the new seed with SOPS. If step 3 or step 6 changes the push Secret, encrypt it with SOPS too. Merge all changes in one PR.
8. Check that every push monitor is up after the next run.

## Assumptions

| # | Assumption | State |
| --- | --- | --- |
| 1 | Executor rotates the refresh token on each refresh and the old one stops working (A22) | ⚠️ assumed; the Job's design does not depend on the old token staying valid |
| 2 | Flux honours `kustomize.toolkit.fluxcd.io/ssa: IfNotPresent` on a Secret and never reverts the Job's writes | ✅ for the controller behaviour: on 2026-12-27, on a throwaway k3s v1.37.4 with Flux kustomize-controller v1.10.3 (the live versions), another field manager changed two ConfigMaps; the one with `IfNotPresent` kept the change across reconciles, and Flux reverted the control ConfigMap. ✅ for a Secret: on 2026-12-27 the 23:17 run read the grant that the 22:17 run saved, after Flux reconciles |
| 3 | The token and MCP endpoints work through the Service URL with the public URLs rewritten, as in the drill on `localhost` | ✅ the live runs at 22:17 and 23:17 on 2026-12-27 refreshed and called through the Service URL, and so did every later run that got past the save |
| 4 | A refresh token from the device grant lasts at least the gap between two runs, about one hour, unused | ✅ the hourly runs, and the missed-run drill of 2026-12-28: a saved token unused for two hours (23:17 to 01:17) still refreshed |
| 5 | A wrong Voiceflow key gives `isError: true` | ⚠️ not in step 6; a separate check is still to come |
