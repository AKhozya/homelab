# Executor MCP gateway: design

Date: 2026-12-11. Status: approved by the owner on 2026-12-11, including the backup choice
in section 7. Built on 2026-12-12 (PRs #1738–#1741, #1746, #1753). Corrections from the build
are dated 2026-12-12, and those from the upgrade to beta.92 are dated 2026-12-16;
`apps/executor/README.md` holds the operating steps.

## Intent

The owner wants one place to manage MCP servers. Today each client keeps its own list:
Claude Code and Codex on the Mac, and Percy, the Slack bot that runs Claude in an E2B
sandbox. API keys sit in several config files and in Percy's sandbox environment.

[Executor](https://executor.sh) is an MCP gateway. Clients connect to one Executor
endpoint. Executor holds the upstream servers, their credentials and the per-client tool
limits. This design self-hosts Executor in the homelab and connects the Mac clients and
Percy to it. A later Codex bot (Otto) follows the Percy pattern.

## Goals, non-goals, anti-goals

| Kind | Item |
| --- | --- |
| Goal | One Executor instance in the cluster holds the shared MCP servers and their keys |
| Goal | Claude Code and Codex on the Mac use it over the LAN |
| Goal | Percy uses it from Cloudflare without a public Executor hostname |
| Goal | Each agent sees only the tools chosen for it, per MCP server, and no agent holds an upstream key |
| Non-goal | Moving servers that must run on the Mac (mirroir, the Codex `node_repl`) |
| Non-goal | Moving the claude.ai connectors (Slack, Gmail, Drive, Calendar, Docs); claude.ai manages them |
| Non-goal | High availability. One replica; Executor locks its data directory (`/app/data/.executor.lock`) and refuses a second instance |
| Non-goal | A nightly backup of Executor's volume in phase 1. Executor is rebuilt from Git, the README and 1Password (section 7; owner's decision, 2026-12-11) |
| Anti-goal | A public Executor hostname, even behind Cloudflare Access |
| Anti-goal | A Percy sandbox that holds anything but a per-turn credential. On Percy's side, only its Worker, a trusted service, keeps an Executor token |

## Constraints

| Constraint | Source |
| --- | --- |
| GitOps only; image pinned; NetworkPolicy for every ingress; Kyverno policies (resource limits, seccomp, no privilege escalation, non-root); `readOnlyRootFilesystem` | `AGENTS.md` hard invariants |
| The homelab repo is public. This doc names Percy's interface only; Percy's file paths, storage and scheduling go in Percy's plan | `gh repo view`; owner chose this repo, 2026-12-11 |
| The Mac stays on the home network, so LAN-only access is enough for it | owner, 2026-12-11 |
| Stay on Executor v2 beta, not 1.6.x | owner, 2026-12-11 |
| Percy's code lives in its own repo, which another session owns | owner's repo rules |
| Executor stores everything under `/app/data`; no external database option. On beta.84 and beta.92 the data is SQLite files under `/app/data/product/` and `/app/data/workerd/`, and `hosted.pglite` stays empty (2026-12-12, 2026-12-16). Its docs say to back up `/app/data` with the container stopped or from an atomic snapshot | Executor self-host docs; the first plan's Task 0 |

## Approaches

| Approach | How Percy reaches Executor | Trade-off |
| --- | --- | --- |
| A. Public hostname behind Cloudflare Access (service token) | sandbox → `executor.<domain>` → tunnel | Simple. But Executor's login, OAuth and MCP endpoints face the internet, guarded only by Access; a leaked service token plus an Executor token opens it |
| **B. Private: Workers VPC (picked)** | sandbox → Percy Worker MCP route → VPC Service binding → homelab tunnel → Executor Service | No public hostname. The Worker holds the Executor tokens; the sandbox holds only a per-turn credential. Depends on Workers VPC, in open beta since 2025-11-05 |
| C. Run Executor in Cloudflare (Executor Cloud) | direct | Not self-hosted; the owner asked for the homelab |

The owner picked B on 2026-12-11. If Workers VPC stops working, Percy runs without
Executor tools (section 6); moving to A would need a new decision by the owner. The
comparison page is <https://claude.ai/artifact/5LiGVAH8pgUDQUnYw8quQN>.

## Scope of the first plan (author's call)

| In the first plan (homelab repo) | Later, each with its own plan |
| --- | --- |
| Executor deployed, monitored, and rebuildable from Git, the README and 1Password | Percy's code change, Percy's production grant, and the Bind-permission check (Percy's repo) |
| The owner account; the Exa app from Git | Phase 2 server moves |
| Claude Code and Codex on the Mac added to Executor, beside their current servers | Removing any local server from the Mac, with the edits that "Changes of meaning" lists for it |
| Executor side for Percy: `percy` account, `bots` group, scoped connection, Exa shared to the group, VPC Service; a check with a disposable bot grant, revoked afterwards | Otto |

The first plan is done when:

- Executor runs, and the rebuild drill of section 7 passes on an isolated instance;
- Claude Code and Codex both call an Exa tool through the `mac` connection;
- in each Mac client, a call to an `always()` tool shows the approval link; an approval
  lets the call finish and a decline makes it fail (evidence row 25);
- a disposable grant on the `percy` connection can call the allowed tools, and Executor
  refuses the others.

## Design

### 1. Executor in the cluster

| Item | Decision |
| --- | --- |
| Image | `ghcr.io/usefulsoftwareco/executor-selfhost`, pinned in `apps/executor/deployment.yaml`. Production has run beta.94 since 2026-12-17 (#1811, `835a23c1`). The [upgrade record](../../../apps/executor/README.md#upgrade) covers the rollback risk. |
| Why beta.84 first | On 2026-12-11 the latest release was beta.87, where per-app tools fail in Claude Code (upstream issue #2666). beta.84 has no per-app tools, so the bug cannot occur |
| Why beta.92 | On 2026-12-16 the per-app call from #2666 failed on beta.87 and worked on beta.92, in throwaway containers. The source suggests that the fix arrived in beta.88; nobody here ran beta.88 to beta.91. Since beta.88, per-app tools are also off by default |
| Upgrades | Renovate must not open automerge PRs for this image. Upgrade by hand after reading the release notes and the open-issue list; take a stopped-pod copy first (section 7), because going back needs the old data as well as the old image. beta.84 and beta.92 both have `/bin/sh`; if a new image has no `/bin/sh`, the guard needs its own small pinned image |
| Namespace | `executor`, files in `apps/executor/` per `app-scaffold` |
| Replicas | 1, strategy `Recreate` (Executor holds a lock file in `/app/data`) |
| Pod security | pod: `runAsUser: 1000`, `runAsGroup: 1000`, `fsGroup: 1000`, `runAsNonRoot: true`, `seccompProfile.type: RuntimeDefault`. Container: `allowPrivilegeEscalation: false`, drop all capabilities, `readOnlyRootFilesystem: true` |
| Writable paths | PVC at `/app/data`; emptyDir at `/app/motel-data` and `/tmp` |
| Storage | `local-path` PVC `executor-data`, `prune: disabled` annotation. No nightly backup (section 7) |
| Secrets (SOPS) | `EXECUTOR_ENCRYPTION_KEY` (64 hex), `BETTER_AUTH_SECRET` (≥32 chars). Both in SOPS so a lost volume does not also lose the keys |
| Other env | `BETTER_AUTH_URL=https://executor.h0melab.work`, `EXECUTOR_NO_UPDATE_CHECK=1`, `DO_NOT_TRACK=1`. `EXECUTOR_APPS_ALLOW_PRIVATE_FETCH` stays `false` (default) |
| Owner guard | an init container runs the image's `/bin/sh` and stops the pod unless `/app/data/.owner-set` exists or the Deployment sets `ALLOW_NO_OWNER=true`. The owner writes `.owner-set` with `kubectl exec` after setup (section 2). A file the owner writes, not a database file, because a database exists from first start, before anyone owns it |
| Owner readiness | a sidecar from a small pinned image with `wget`. Its readiness probe reads `http://127.0.0.1:4400/api/auth/self-host/config` and passes only on `"setup":false`. A pod whose database still needs initial setup is never Ready, so the Service has no endpoint for Traefik, Uptime Kuma or the VPC Service. This reads the database itself, so it also covers a database lost while `.owner-set` stays. It does not prove the owner can sign in: owner sign-in is the ownership check, and if the owner cannot sign in, the recovery is a rebuild (section 7) |
| Probes | `/health` on 4400; startupProbe, because first start migrates the database |
| Sizing | Builder's call with `/app-scaffold` (its `reference-resources.md`). Consider lowering `EXECUTOR_APP_WORKERS` (default 64) |
| Sign-in | Owner email and password. Authentik OIDC (`SSO_*` env vars) is a later option, not in this design |

### 2. Rollout order (author's call)

If setup is incomplete, whoever reaches Executor first can become its owner, and
Executor has no setup token. So every step below keeps one rule: **no route through an
ingress rule reaches Executor while it has no owner.** Two layers hold it (section 1): the
owner guard keeps the pod from starting without `.owner-set`, and the owner readiness
sidecar keeps the pod out of the Service while initial setup is open. Kyverno also denies a workload in
a namespace whose NetworkPolicy does not exist yet, and Flux dry-runs a whole revision
before it applies any object. So each step merges only after Flux has applied the step
before it.

| Step | Ships | Gate before the next step |
| --- | --- | --- |
| 1 | namespace, ServiceAccount, NetworkPolicy with egress rules and **no ingress rule** | Flux `apps` Ready on this revision |
| 2 | Secret, PVC, Deployment with `ALLOW_NO_OWNER=true`, Service | the owner-setup steps below are done |
| 3 | `ALLOW_NO_OWNER=false` | a new pod started after this revision and is Ready, so the guard found `.owner-set` and the sidecar saw initial setup done. The owner's sign-in in owner-setup step 3 is the ownership check |
| 4 | ingress rules (Traefik, Uptime Kuma, cloudflared), Ingress, Certificate, the Traefik, Uptime Kuma and cloudflared egress rules | LAN sign-in works for both Mac clients |
| 5 | resource governance entry for `executor` | none |

Owner setup, in step 2. The pod is Running but not Ready until initial setup has
created a user or an organization (row 27). A Ready pod does not prove that the owner
can sign in; step 3 below does. So do not wait for Ready or for the rollout to
finish. If setup takes longer, `DeploymentReplicasMismatch` fires after 10 minutes and
`PodRunningNotReady` after 15; both are expected here.

1. If the Executor container is running, run `kubectl port-forward` to the pod.
   Port-forward does not pass NetworkPolicy.
2. Complete setup on `http://localhost:4400`, in a browser or with `curl`.
3. Sign in with `curl` through the port-forward, with the header
   `Origin: https://executor.h0melab.work`, and check that it returns a session.
4. Check that `/api/auth/self-host/config` returns `"setup": false` (evidence row 27).
5. Write `/app/data/.owner-set` with `kubectl exec`.

If someone else claimed the instance first:

1. Merge a PR that sets `replicas: 0`. Wait until the pod is gone.
2. Delete the PVC's data.
3. Merge a PR that sets `replicas: 1`.
4. Repeat the owner setup.

`BETTER_AUTH_URL` is the https origin from step 2 on. In spike 2, setup from
`http://localhost:4400` returned 200 and its session could list the organization. A later
sign-in and a token creation from that origin returned 403 `INVALID_ORIGIN`. The same
sign-in sent to `localhost:4400` with the https origin header returned 200 (evidence row
23).

After step 4, Git holds open ingress rules and `ALLOW_NO_OWNER=false`. If the volume ever
lacks `.owner-set` (a cluster rebuilt from `main`, a lost PVC), the guard keeps the pod
from starting. If the database is lost but `.owner-set` stays, the pod starts but never
becomes Ready. Either way nobody can claim it through a route, and the Uptime Kuma
monitor alerts. Recovery is the rebuild in section 7.

### 3. Network paths

| Path | Route | Auth |
| --- | --- | --- |
| Mac (Claude Code, Codex) | `executor.h0melab.work` → Blocky → Traefik Ingress → Service `executor:4400` | MCP OAuth (dynamic client registration + PKCE), signed in once per client |
| Owner's browser (dashboard, provider OAuth callbacks) | same Ingress | Executor session |
| Percy | Worker → VPC Service → homelab tunnel → `executor.executor.svc.cluster.local:4400` (http) | bearer access token held by the Worker |
| Uptime Kuma | Service `executor:4400/health` | none |

A VPC Service needs no tunnel hostname, so `cloudflared-config-secret.yaml` gets no row.

Every connection needs an egress rule on the caller and an ingress rule on Executor:

| Policy | Rule |
| --- | --- |
| `executor` ingress | from `traefik`, `cloudflare-tunnel` and `uptime-kuma` namespaces, TCP 4400 (step 4) |
| `executor` egress | DNS via the shared component; TCP 443 to `0.0.0.0/0` except RFC 1918 (npm registry for app installs, upstream MCP servers, Executor catalog) |
| `traefik` egress (`infrastructure/controllers/traefik/networkpolicy.yaml`) | add `executor` namespace, TCP 4400 |
| `uptime-kuma` egress | add TCP 4400 to the app-probe rule |
| `cloudflare-tunnel` egress | add `executor` namespace, TCP 4400 |

**The cloudflared egress policy limits what any VPC Service on this tunnel can reach.**
Traffic through a VPC Service does not pass Cloudflare Access. The spike reached n8n's
`/healthz` this way. This exposure exists today for every origin in that policy
(PRE-EXISTING); this design adds one more origin.

### 4. VPC Service ownership

| Item | Decision |
| --- | --- |
| VPC Service | One, `executor`, created with `wrangler vpc service create` (it is not in Git). `apps/executor/README.md` records its name, type, host and port, and the exact command. It does not record the service ID or the tunnel ID: the repo is public (2026-12-12) |
| Drift check: the service | The monthly review finds the service by name with `wrangler vpc service list` and requires exactly one. It compares host and port with the README, and the tunnel with `CF_TUNNEL_UUID` in the SOPS file `infrastructure/configs/cloudflare/tunnel-mgmt-token.yaml`, decrypted in memory. A difference fails the check |
| Drift check: Worker bindings | Every VPC binding in every Worker must target the `executor` VPC Service; anything else fails the check. A VPC Network is a binding in a Worker, not a resource in the account. The check reads each Worker's bindings with `wrangler versions view`. The list of Workers comes from the dashboard, because wrangler 4.173.1 cannot list them |
| Reach of a VPC Service binding | that service's host and port only |
| Reach of a VPC Network binding to the tunnel | everything cloudflared can reach |
| Reach of a VPC Network binding to `cf1:network` | the routes in the account's default virtual network, which can include the tunnel's private route |
| Percy's deploy token | Connectivity Directory Bind, not Admin. Which services and networks Bind lets that token attach to is unverified (row 18); Percy's rollout must confirm it can attach only the `executor` service |

### 5. Identities and scopes in Executor

| Principal | Account | Connection | Approval mode of its grants |
| --- | --- | --- | --- |
| Owner on the Mac (Claude Code and Codex, both as the owner) | owner | scoped connection `mac` (owner's choice, 2026-12-11) | `browser` |
| Percy | member account `percy` (bot; display name `PercyBot`) in group `bots` | scoped connection `percy`, specific tools only | `automatic` |
| Otto (later) | its own member account | its own connection | `automatic` |

Each agent's connection limits each app (one wrapped MCP server) in one of three ways:

| Limit | Use it when |
| --- | --- |
| all tools | the agent may use everything the server offers |
| only tools marked read-only | the server's own `readOnlyHint` marks are trusted, or the app overrides them with `mcpRouter`'s `kinds` map |
| a named list | the server is not yours, or the agent needs a few tools only |

The app's code sets which tools ask first (`withApprovals` with `always()`) or never run
(`"denied"`), for every caller. The spikes saw both: an `always()` call waited for the
owner (row 22), and a `"denied"` tool did not run. For each agent, the connection's tool
list sets which tools it can call, and its grant's approval mode sets whether an
`always()` call waits for a person. The approval mode belongs to the grant, not to the
connection: the sign-in screen's **Approvals** selector sets it, and `?elicitation_mode=`
in the MCP URL only preselects that selector (2026-12-12). `apps/executor/README.md`
records each connection's tool list, the approval mode its clients' grants use, each
app's audience, and each group's members.

| Rule | Reason |
| --- | --- |
| Each bot gets its own account and connection | a new grant for the same user, URL and client revokes an older grant unused in the last hour |
| A bot's connection lists only tools that need no approval, and no destructive tool | approval mode `automatic` runs an `always()` tool without asking anyone (spike 2), so only the connection's tool list keeps such a tool from a bot |
| Each app's audience lists every group that uses it, the owner's own group included | an audience is a closed list. In spike 2, with an app shared with `bots` only, its access record showed `canUse: false` for the owner, and the owner's calls to its tools returned `UnknownTool` (row 26) |
| The Mac clients sign in with OAuth, not a personal access token | a browser approval needs an OAuth grant in mode `browser`. A token call got an approval link, but the approval page refused it (403) |
| Upstream keys are app-level accounts | every caller of the app uses the key through Executor. No app is shared with `bots` until evidence row 14 passes for it. Exception: Exa, shared with `bots` although row 14 failed (owner, 2026-12-11). The one Exa reply checked in spike 2 held no Exa key |

### 6. Percy's interface

| Part | Decision |
| --- | --- |
| Sandbox → Worker | a Worker route for MCP that carries the turn ID in its path, outside Cloudflare Access like Percy's other sandbox routes |
| Sandbox credential | a per-turn signed credential with its own purpose (`mcp`). The Worker forwards a request only if the credential is valid, its turn matches the path's turn, and that turn is still running |
| Worker → Executor | the Worker drops the sandbox credential and the `host`, `origin`, `cookie`, `authorization` and forwarding headers. It sends the request to the fixed `percy` connection URL with `Authorization: Bearer <access token>` and streams the reply back |
| Token custody | only the Worker keeps the Executor refresh and access tokens, encrypted at rest |
| Refresh | if the access token has less than 10 minutes left; and at least once a day, so an idle Percy never passes the 30-day refresh window |
| Concurrent refresh | safe: replaying the old refresh token within one hour returns the same new tokens |
| Executor unreachable or slow | the Worker gives up after a bounded time, keeps the grant, and the turn continues without Executor tools |
| `invalid_grant` | the Worker does not retry, alerts the owner in Slack, and the turn continues without Executor tools until a new device sign-in |
| Production grant | the owner grants Percy access with a device sign-in as `percy`, if the Worker can receive and store the tokens (Percy's plan) |

### 7. Recovery (author's call)

Executor's docs ask for a backup taken while Executor is stopped, or from an atomic
snapshot. `local-path` has no snapshots, and the shared nightly job copies files while
pods run. A restored archive would also bring back grants, tool lists and app versions
that were removed after it was taken, so a safe restore needs every step a rebuild needs.
Executor keeps nearly all its state in its database. On beta.84 and beta.92 that is SQLite files under
`/app/data/product/` and `/app/data/workerd/`, not `/app/data/hosted.pglite`, which stays
empty (beta.84 on 2026-12-12, beta.92 on 2026-12-16). App builds sit in `/app/data/apps-host`. The state, read in source at
`21bfe4b`:

| State in the database | After a rebuild |
| --- | --- |
| owner and bot accounts, organization, groups, audiences, connections | recreated from the README and 1Password |
| app code and builds | redeployed from Git |
| upstream API keys (encrypted with `EXECUTOR_ENCRYPTION_KEY`) | re-entered from 1Password |
| upstream OAuth sign-ins (none in phase 1) | lost; the owner signs in again |
| client grants and OAuth tokens | lost; each client signs in again |
| approval history and tool-call log | lost; Executor deletes old log rows on its own |
| apps' own records, schedules, workflows, webhooks, events (the Exa wrapper uses none) | lost |

A consistent copy needs Executor stopped. Its `EXECUTOR_STORAGE_EXPORT` mode writes a
database dump, but only from an instance that serves nothing else.

**Backup choice, the owner's decision (2026-12-11).** No nightly backup in
phase 1, and the rebuild is the recovery path, because phase 1 has no state that a
rebuild cannot recreate except client grants. Add a nightly backup that stops Executor
briefly (export mode or a stopped-pod copy) when the first upstream OAuth sign-in or the
first app with its own records, schedules or webhooks arrives. The steps below follow it. Everything a rebuild needs lives outside the volume:

| Data | Kept in |
| --- | --- |
| app sources (for example the Exa wrapper) | Git, `apps/executor/executor-apps/` |
| connections with their owning account and tool lists; the approval mode each client's grant uses; app audiences; groups and their members; bot accounts | `apps/executor/README.md` |
| each connection's ID (a UUID the dashboard assigns) | 1Password, and the client that uses it; the repo is public (2026-12-12) |
| upstream keys; the passwords of the owner and of each bot account | 1Password |
| `EXECUTOR_ENCRYPTION_KEY`, `BETTER_AUTH_SECRET` | SOPS |

What a rebuild loses: every client grant (each client signs in again) and each upstream
OAuth sign-in (none in phase 1).

Rebuild:

1. Merge a PR that removes Executor's ingress rules. Wait until Flux applied it and the
   live `executor` NetworkPolicy has no ingress rule.
2. Merge a PR that sets `replicas: 0`. Wait until the pod is gone.
3. Make sure the PVC is empty: a new PVC, or the old data deleted.
4. Merge a PR that sets `ALLOW_NO_OWNER=true` and `replicas: 1`. Wait until the Executor
   container is running; the pod stays not Ready until setup.
5. Do the owner setup of section 2, including `.owner-set`.
6. Merge a PR that sets `ALLOW_NO_OWNER=false`. Wait until a new pod is Ready and the
   `executor` Service's EndpointSlice lists it as ready.
7. Merge a PR that restores the ingress rules. Wait for LAN sign-in.
8. In the dashboard, deploy the apps from Git, enter the upstream keys, and recreate the
   groups, audiences and bot accounts as the README lists them.
9. Sign in as each account the README lists, the owner included, and recreate its
   connections with the README's tool list. The dashboard assigns a new UUID, which
   changes the URL `/mcp?connection=<id>`. The API accepts a chosen ID (row 28), so a
   connection created through it with the old UUID from 1Password keeps its URL. A UUID
   as the chosen ID has not been tried (2026-12-12); the rebuild drill tries it.
10. Sign each client in again. Percy needs a new device sign-in (section 6). Check one
    call through each connection.

On a cluster rebuilt from `main`, the pod does not start (section 2), so start at step 1.

Upgrade, with the only copy of the volume:

1. Merge a PR that removes Executor's ingress rules. Wait until the live NetworkPolicy
   has no ingress rule. From here on no client can sign in, refresh or be revoked, so
   the copy stays current.
2. Merge a PR that sets `replicas: 0`. Wait until the pod is gone.
3. On the node that holds the PVC, find its directory with the lookup in STEP 2 of the
   PVC restore in `docs/disaster-recovery/README.md`. Copy that directory.
4. Merge the upgrade PR with `replicas: 1`. Wait until the new pod is Ready and the
   Service's EndpointSlice lists it as ready.
5. Only now, after the copy and with the new pod Ready, sign in as the owner through a
   port-forward with the https `Origin` header. With the session it returns, and the
   same https `Origin` header, create a personal access token for this check. With it, call the unscoped `/mcp` endpoint (the scoped `mac` URL refuses
   a token): run `search`, then `call` a read-only tool with no approval rule, such as
   Exa search. This checks tool execution only. A token issues no OAuth grant, so no
   client's grant changes. Delete the token after the check. The copy predates the
   token, so a rollback does not bring it back.
6. If step 4 or 5 fails, roll back. The copy is required: a new version changes the
   database when it starts, and beta.92 removes tables and columns that beta.84 uses
   (read in source, 2026-12-16).
   1. Merge a PR that sets `replicas: 0`. Wait until the pod is gone.
   2. On the node, set the new directory aside and put the copy back.
   3. Merge a PR that pins the old image with `replicas: 1`. Wait until the pod is Ready
      and the EndpointSlice lists it as ready.
7. Merge a PR that restores the ingress rules.

Once step 7 has merged, clients can change the authorization state, so the copy no
longer matches it. A rollback after that is a rebuild.

Rebuild drill: in the first plan, and then with each quarterly DR drill, rebuild an
isolated instance from Git, the README and 1Password. Check one allowed call and one
refused call through a disposable scoped grant. If the drill fails, fix the README or
Git before the next drill.

### 8. Which servers move

| Server today | Where | Moves? | How |
| --- | --- | --- | --- |
| Exa (`exa-key`, Percy's `EXA_API_KEY`) | Mac stdio, Percy | phase 1 | Executor app: `mcpRouter` on `https://mcp.exa.ai/mcp`, provider with `secrets` + `header("x-api-key")`, app-level account |
| Voiceflow | Mac HTTP + OAuth | phase 2 | app with `oauth2({ discover })`, as Executor's Axiom example |
| two other remote MCP servers the owner uses (named in the Mac configs) | Mac + Codex, HTTP | phase 2 | `mcpRouter`; auth to check per server |
| docfork | Mac stdio (`npx`) | phase 2 if a hosted endpoint exists | Executor cannot run stdio servers (upstream #2605 open) |
| Home Assistant (`ha-mcp`) | Mac stdio | later | HA's own MCP server integration is off (404). Needs it turned on, egress to `home-assistant`, and `EXECUTOR_APPS_ALLOW_PRIVATE_FETCH=true`, which widens what any app can reach |
| mirroir, Codex `node_repl` | Mac only | no | local devices and processes |
| claude.ai connectors | claude.ai | no | managed by claude.ai |

Phase 1 adds Executor beside the Mac's existing servers and removes nothing from the Mac.

## Evidence: assumptions and spike results

Spikes ran 2026-12-11 on the Mac with throwaway instances, a throwaway tunnel, VPC
Service and Worker, all deleted afterwards. "Spike 2" is the second round that evening,
on a fresh beta.84 container with three test apps, a member account and a scoped
connection. Docs and source were read at upstream commit
`21bfe4b` (2026-12-11 HEAD), not at the beta.84 tag.

| # | Item | Tier | Evidence |
| --- | --- | --- | --- |
| 1 | beta.84 supports scoped connections and the device flow | ✅ | spike: register, device code, approve, token; scoped search shows only the chosen tools; excluded tool returns GrantForbidden |
| 2 | Claude Code 2.1.346 calls tools through a static bearer and through a Worker proxy | ✅ | `claude -p --mcp-config` both ways; read, 20 s call and GrantForbidden correct |
| 3 | beta.84 exposes no per-app tools, so #2666 cannot occur | ✅ | tool list: search, describe, call, execute, resume, skills. beta.92 shows the same list by default. With `?tool_mode=optimized` on the unscoped `/mcp` URL and a token, a per-app call worked on it (2026-12-16) |
| 4 | Worker → VPC Service → tunnel → Executor carries MCP | ✅ | spike, 100–200 ms per call |
| 5 | A 150 s tool call survives the path | ✅ | 200 after 150.3 s |
| 6 | Refresh through the Worker works; old refresh token replays within 1 h | ✅ | 200, rotated token; replay returned the same tokens; garbage token → 400 `invalid_grant` |
| 7 | The homelab tunnel (cloudflared 2026.12.0, QUIC) serves a VPC Service to a cluster DNS name | ✅ | `n8n.n8n.svc.cluster.local:5678/healthz` 200 three times; service deleted after |
| 8 | Bearer token validity ignores the request Host | ✅ | spike via `localhost` and a spoofed host |
| 9 | Codex 0.177.1 signs in with `codex mcp login` | ✅ | "Successfully logged in"; isolated `CODEX_HOME` |
| 10 | Codex calls tools after that sign-in | ✅ | 2026-12-12: `codex exec` returned Exa results through `mac` |
| 11 | Claude Code's interactive `/mcp` OAuth sign-in against Executor | ✅ | 2026-12-12: the owner signed in with `/mcp`; an Exa search returned results |
| 12 | Exa wrapper app with an app-level key works | ✅ | deployed on beta.84; `web_search_exa` returned results (owner token) |
| 13 | Exa wrapper works through a bot's scoped connection | ✅ | spike 2: the bot's connection named only `web_search_exa`. Search listed that one Exa tool, a search returned results, and `web_fetch_exa` returned `GrantForbidden (HTTP 403)` |
| 14 | No upstream key reaches a caller, including in error, streamed and over-1 MiB replies | ❌ refuted; owner accepted for Exa | spike 2: on success a reply held a placeholder (`exsec2_…`), in a thrown error `[redacted]`. Task 0 (2026-12-11): a 2 MiB reply and a 2.4 MiB streamed reply carried the raw key. The limit is a constant, `credentialBodyLimit = 1024 * 1024` (`packages/sdk/src/implementation/credential-handles.ts:36`), not a setting. The owner shared Exa with `bots` anyway (2026-12-11) |
| 15 | Hot `tar` of `/app/data` restores cleanly | dropped | no nightly backup (section 7). One sample under 40 concurrent calls restored |
| 16 | beta.84 runs as uid 1000, read-only root, no capabilities | ✅ | first plan, Task 0 on Kubernetes: uid 1000 with `fsGroup`, the PVC writable, no write errors |
| 17 | Workers VPC stays available and its API stays compatible | 🟡 | open beta since 2025-11-05; binding API unchanged since launch. An ongoing dependency, not a one-off check |
| 18 | Bind lets Percy's deploy token attach the `executor` service and nothing wider | ⚠️ | not run; error 10196 is the expected failure if Bind is missing |
| 19 | `executor.h0melab.work` over LAN https works for both clients' OAuth | ✅ | 2026-12-12: both clients signed in over LAN https; no CSP block on the consent redirect |
| 20 | beta.84 behaviour matches the HEAD docs read | ✅ for the parts used | Task 0: the setup logic, self-host README, entrypoint and Dockerfile at the beta.84 tag equal HEAD |
| 21 | A connection can limit an app to read-only tools | ✅ | spike 2: with `readOnly`, search showed only the query tool. Calls to a mutation, an `always()` tool and a `"denied"` tool each returned `UnknownTool` |
| 22 | Approval mode `browser` holds a call to an `always()` tool until the owner answers in a signed-in browser | ✅ | spike 2, owner OAuth grant in mode `browser`, with a script as the client: the call returned `approval-required` with a link. `resume` stayed pending until the owner answered. The approval API refused a request without a session (401). The owner's session approved it, and `resume` completed the call. A decline made `resume` return `ApprovalDenied`. Whether Claude Code and Codex show the link to the owner is checked with rows 10 and 11 |
| 23 | Owner setup over `http://localhost:4400` works while `BETTER_AUTH_URL` is the https origin, including a second sign-in | ✅ refuted in part | spike 2: setup returned 200 and its session listed the organization. A second sign-in and a token creation from that origin returned 403 `INVALID_ORIGIN`. The same sign-in sent to `localhost:4400` with the https origin header returned 200. Section 2 uses that |
| 24 | The guard: an init container with the beta.84 image's `/bin/sh` can test for `/app/data/.owner-set` under the pod's security settings | ✅ | Task 0 guard matrix on Kubernetes; production since #1740 |
| 25 | Claude Code and Codex show the approval link for an `always()` tool and finish or fail the call after the owner's answer | ✅ | 2026-12-12, each client signed in with `elicitation_mode=browser`: approve, then `resume`, finished the call; decline, then `resume`, returned `ApprovalDenied`. A grant without `elicitation_mode` ran the tool with no prompt |
| 26 | An app's audience is a closed list | ✅ | spike 2: shared with `bots` only, the app's access record showed `canUse: false` for the owner; the owner's token call to `tools.shared.read` and an owner OAuth grant's call to `tools.shared.asks` each returned `UnknownTool`. After the owner's group joined the audience, the same grant's search listed the app's tools |
| 27 | `/api/auth/self-host/config` returns `"setup":true` until initial setup has created a user or an organization, and `"setup":false` after it, so the readiness sidecar can use it. It does not show that the owner can sign in | ✅ | Task 0 on beta.84: `{"setup":true,"sso":false}` before setup, `{"setup":false,"sso":false}` after |
| 28 | The account that creates a connection chooses its ID, which sets its URL | ✅ | spike 2 created connection `ro` with `id: "ro"`; its grant's resource was `/mcp?connection=ro` |

**Validate before build** (every item below ✅):

| When | Items |
| --- | --- |
| first plan task, on a disposable instance | 16 and 24 (in Kubernetes), 20 (read the docs at the beta.84 release commit), 27 |
| first plan, against the real deployment | 10, 11, 19 |
| first plan, before Exa is shared to `bots` | 14: the over-1 MiB and streamed cases, with an upstream that echoes the key in a large reply |
| first plan, done condition | 25 |
| Percy's plan | 18 |
| every upgrade and monthly review | 17 |

## Changes of meaning

| What changes | Readers | Effect |
| --- | --- | --- |
| `cloudflare-tunnel` egress gains `executor:4400` | cloudflared; any Worker in the account with a VPC binding to this tunnel | such a Worker can reach Executor's port. It still needs an Executor token |
| `traefik` and `uptime-kuma` egress gain TCP 4400 | Traefik, Uptime Kuma | Traefik can reach Executor; Uptime Kuma's 4400 rule applies to any namespace, as its other probe ports do |
| A new app with a PVC and no nightly backup | `docs/BACKUP_STRATEGY.md` and `docs/subsystems/backup-restore.md` (they list what is backed up), the DR README | each says that Executor is rebuilt, not restored, and links section 7's steps from `apps/executor/README.md` |
| Percy's Exa moves from a sandbox key to Executor | Percy's turn runner, its environment and tests (Percy's plan lists them) | Percy's Exa depends on the homelab; if the homelab is down, Percy runs without Exa |
| Mac Exa moves to Executor (after phase 1) | `~/.claude/CLAUDE.md` and its repo copy `agents/rules/CLAUDE.global.md` name `mcp__exa-key__web_search_exa` and `web_fetch_exa`; `~/.claude/reference/tools.md` Exa section; Claude Code's MCP registration in `~/.claude.json`; Codex's `[mcp_servers]` in `~/.codex/config.toml` and its sign-in | tool names change to `mcp__executor__call` for search and fetch; all of these change in the same step |
| A server's tools move behind `mcp__executor__*` | `~/.claude/settings.json` allow list (`mcp__homeassistant__*`, `mcp__docfork__*`) | Claude Code allows `mcp__executor__*`; the `mac` connection and the apps' approval rules become the gate for every tool behind Executor (owner's choice, 2026-12-11) |
| An app shared with `bots` also lists the owner's group | app provisioning steps in `apps/executor/README.md`; the rebuild steps (section 7) | if the owner's group is missing, the owner loses the app while the `mac` tool list still names it |
| The Mac clients sign in with OAuth, not a personal access token | Claude Code's registration in `~/.claude.json`; Codex's `[mcp_servers]` in `~/.codex/config.toml`; the re-sign-in steps in `apps/executor/README.md` | a token config reaches tools, but every approval fails with 403 |
| From step 3 on, a volume without `.owner-set` stops the pod | `docs/disaster-recovery/README.md` (cluster rebuild order), the Uptime Kuma monitor | a rebuilt cluster shows Executor down until the owner runs the rebuild in section 7 |
| App count 17 → 18 | `AGENTS.md`, `docs/HOMELAB_ANALYSIS.md`, `docs/subsystems/apps.md`, `networking.md` | update after merge |
| New secrets | `docs/SECRETS_ROTATION.md` | add the encryption key, the auth secret, and Percy's grant (re-grant on rotation) |

## Check scope

| Check | Failures it must catch |
| --- | --- |
| Uptime Kuma HTTP monitor on `/health` (alerts via VMAlert) | Executor down or not ready |
| Percy's `invalid_grant` alert | Percy's grant revoked, expired or lost in a rebuild |
| Monthly review VPC Service comparison (section 4) | VPC Service deleted or duplicated, or its tunnel, host or port changed; a VPC Network binding, or a binding to another VPC Service, in any Worker (the list of Workers comes from the dashboard: wrangler 4.173.1 cannot list them) |
| Rebuild drill (first plan, then quarterly) | a rebuild that the README, Git and 1Password cannot complete |
| Owner guard and owner readiness | Executor without an owner behind an ingress route, which would let anyone who reaches it claim it |

Not covered:

- a broken upstream MCP server behind Executor. Executor reports that per call;
- a caller in the `traefik`, `cloudflare-tunnel` or `uptime-kuma` namespace that dials
  the pod's IP directly, while the pod runs without an owner (database lost, `.owner-set`
  kept). Readiness guards only the Service. None of those components dials pod IPs
  today. A VPC Network binding could; the monthly VPC check (section 4) fails if any
  Worker has a VPC Network binding.

## Left to the builder

- resource numbers;
- the Renovate rule's exact form;
- file layout inside `apps/executor/`;
- the Uptime Kuma monitor details.
