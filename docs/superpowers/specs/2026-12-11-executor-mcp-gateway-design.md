# Executor MCP gateway: design

Date: 2026-12-11. Status: draft for the owner's approval. Nothing is built.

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
| Goal | Each bot sees only the tools chosen for it, and the bot never holds an upstream key |
| Non-goal | Moving servers that must run on the Mac (mirroir, the Codex `node_repl`) |
| Non-goal | Moving the claude.ai connectors (Slack, Gmail, Drive, Calendar, Docs); claude.ai manages them |
| Non-goal | High availability. One replica; PGlite allows no more |
| Anti-goal | A public Executor hostname, even behind Cloudflare Access |
| Anti-goal | Any bot or sandbox that holds a long-lived Executor token or an upstream API key |

## Constraints

| Constraint | Source |
| --- | --- |
| GitOps only; image pinned; NetworkPolicy for every ingress; Kyverno resource limits; `readOnlyRootFilesystem` | `AGENTS.md` hard invariants |
| The homelab repo is public. Keep Percy internals at interface level here | `gh repo view`; owner chose this repo, 2026-12-11 |
| The Mac stays on the home network, so LAN-only access is enough for it | owner, 2026-12-11 |
| Stay on Executor v2 beta, not 1.6.x | owner, 2026-12-11 |
| Percy's code lives in its own repo, which another session owns. This doc gives the interface; Percy's plan is written there | owner's repo rules |
| Executor stores everything in PGlite under `/app/data`; no external Postgres option | Executor self-host docs |

## Approaches

| Approach | How Percy reaches Executor | Trade-off |
| --- | --- | --- |
| A. Public hostname behind Cloudflare Access (service token) | sandbox → `executor.<domain>` → tunnel | Simple. But Executor's login, OAuth and MCP endpoints face the internet, guarded only by Access; a leaked service token plus an Executor token opens it |
| **B. Private: Workers VPC (picked)** | sandbox → Percy Worker `/sandbox/mcp/<turn>` → VPC Service binding → homelab tunnel → Executor Service | No public hostname. The Worker holds the Executor tokens; the sandbox holds only a per-turn key. Depends on Workers VPC, in open beta since 2025-11-05 |
| C. Run Executor in Cloudflare (Executor Cloud) | direct | Not self-hosted; the owner asked for the homelab |

The owner picked B on 2026-12-11, with A as the fallback if Workers VPC breaks. The
comparison page is <https://claude.ai/artifact/5LiGVAH8pgUDQUnYw8quQN>.

## Scope of the first plan (author's call)

| In the first plan (homelab repo) | Later, each with its own plan |
| --- | --- |
| Executor deployed, backed up, monitored | Percy's code change (Percy's repo) |
| The owner account; the Exa app from Git | Phase 2 server moves |
| Claude Code and Codex on the Mac **added** to Executor, beside their current servers | Removing any local server from the Mac, with the dotfiles edits it needs (`CLAUDE.md`, `tools.md`, `settings.json`) |
| Executor side for Percy: `percy` account, `bots` group, scoped connection, Exa shared to the group, first device sign-in, VPC Service | Otto |

Done for the first plan: Executor runs, survives a restore drill, and both Mac clients
call an Exa tool through it. Validation items 13 and 18 move to Percy's plan, because
they need Percy's deploy token.

## Design

### 1. Executor in the cluster

| Item | Decision |
| --- | --- |
| Image | `ghcr.io/usefulsoftwareco/executor-selfhost:2.0.0-beta.84` |
| Why beta.84 | Latest is beta.87. Upstream issue #2666 (per-app tools fail in Claude Code) is open on .87. beta.84 has no per-app tool mode, so the bug cannot occur; .85–.87 notes list only small fixes |
| Upgrades | Renovate must not open automerge PRs for this image. Upgrade by hand after reading the release notes and the open-issue list; back up `/app/data` first |
| Namespace | `executor`, files in `apps/executor/` per `app-scaffold`. New namespace: two-commit bootstrap (app first, resource governance second) |
| Replicas | 1, strategy `Recreate` (PGlite holds a file lock) |
| Pod security | `runAsUser: 1000`, `runAsGroup: 1000`, `fsGroup: 1000`, `runAsNonRoot`, drop all capabilities, `readOnlyRootFilesystem: true` |
| Writable paths | PVC at `/app/data`; emptyDir at `/app/motel-data` and `/tmp` |
| Storage | `local-path` PVC, `prune: disabled` annotation, pod pinned to `worker-node` so the nightly PVC backup finds it |
| Secrets (SOPS) | `EXECUTOR_ENCRYPTION_KEY` (64 hex), `BETTER_AUTH_SECRET` (≥32 chars). Both in SOPS so a lost volume does not also lose the keys |
| Other env | `BETTER_AUTH_URL=https://executor.h0melab.work`, `EXECUTOR_NO_UPDATE_CHECK=1`, `DO_NOT_TRACK=1`. `EXECUTOR_APPS_ALLOW_PRIVATE_FETCH` stays `false` (default) |
| Probes | `/health` on 4400; startupProbe, because first start migrates the database |
| Sizing | Builder's call with `/resource-sizing`. Consider lowering `EXECUTOR_APP_WORKERS` (default 64) |
| First-run setup | Until setup, whoever opens the URL first becomes owner. So the first commit ships no Ingress; the owner runs `kubectl port-forward` to the Service, sets up the owner account at `http://localhost:4400` with `BETTER_AUTH_URL` still the final https origin, and a second commit adds the Ingress (author's call) |
| Sign-in | Owner email and password. Authentik OIDC (`SSO_*` env vars) is a later option, not in this design |

### 2. Network paths

| Path | Route | Auth |
| --- | --- | --- |
| Mac (Claude Code, Codex) | `executor.h0melab.work` → Blocky → Traefik Ingress → Service `executor:4400` | MCP OAuth (dynamic client registration + PKCE), signed in once per client |
| Owner's browser (dashboard, provider OAuth callbacks) | same Ingress | Executor session |
| Percy | Worker → VPC Service → homelab tunnel → `executor.executor.svc.cluster.local:4400` (http) | bearer access token held by the Worker |

There is no tunnel hostname row for Executor in `cloudflared-config-secret.yaml`. A VPC
Service needs none.

NetworkPolicy changes:

| Policy | Rule |
| --- | --- |
| `executor` ingress | from `traefik`, `cloudflare-tunnel` and `uptime-kuma` namespaces, TCP 4400 |
| `executor` egress | DNS via the shared component; TCP 443 to `0.0.0.0/0` except RFC 1918 (npm registry for app installs, upstream MCP servers, Executor catalog) |
| `cloudflare-tunnel` egress | add `executor` namespace, TCP 4400 |

**The cloudflared egress policy decides what a VPC Service can reach.** A VPC Service
or a VPC Network binding can reach any address cloudflared can reach, and that traffic
does not pass Cloudflare Access. The spike reached n8n's `/healthz` this way. This
exposure exists today for every origin in that policy (PRE-EXISTING); this design adds
one more origin and does not widen it further.

### 3. Who can create and bind the VPC Service

| Item | Decision |
| --- | --- |
| VPC Service | One, `executor`, created by the owner with `wrangler vpc service create` (it is not in Git). The plan records its ID and the exact command in `apps/executor/README.md` |
| Drift check | The plan adds a read-only check (`wrangler vpc service list`) to the monthly review |
| Percy's deploy token | Needs the Connectivity Directory **Bind** permission, not Admin. Admin could create a VPC Network binding to the whole tunnel |

### 4. Identities and scopes in Executor

| Principal | Account | Connection | Tools |
| --- | --- | --- | --- |
| Owner on the Mac | owner | scoped connection `mac` (owner's choice, 2026-12-11), approval mode `browser` | per app, as below |
| Percy | member account `percy` (bot) in group `bots` | scoped connection `percy`, tool mode `optimized` | only the tools picked for Percy |
| Otto (later) | its own member account | its own connection | its own list |

Access is set per agent and per MCP server: each agent has its own connection, and the
connection limits each app (one wrapped MCP server) in one of three ways: all tools, only tools marked
read-only, or a named list. A wrapped MCP server marks its own tools read-only
(`readOnlyHint`), so for a server you do not control, use a named list or override the
marks with `mcpRouter`'s `kinds` map. A tool that must ask first, or must never run, is
set in the app's code with `withApprovals` (`always()` or `"denied"`); the spike proved
both. App code applies to every caller, so a per-agent difference comes only from the
connection's tool list. The `mac` connection's approval mode `browser` lets Executor ask
the owner in the browser.

Rules:

- Each bot gets its own account and its own connection. A new grant for the same user,
  URL and client revokes an older grant unused in the last hour, so bots must not share.
- Approval prompts do not work for bots: an approval needs the bot's browser session.
  A bot's connection lists only tools that need no approval and leaves out destructive
  ones.
- Upstream keys are app-level accounts in Executor. Every caller of the app uses the key;
  no caller can read it.

### 5. Percy's interface

Detail belongs in Percy's own repo. The interface:

| Part | Decision |
| --- | --- |
| Sandbox → Worker | `POST /sandbox/mcp/<turnId>`, outside Cloudflare Access like the other `/sandbox/*` doors |
| Sandbox credential | a per-turn signed token with a new purpose `mcp`, in a header. It expires with the turn (45 min limit). The turn ID is in the path because MCP bodies carry no turn ID |
| Claude in the sandbox | `--mcp-config` with one server `executor` pointing at that URL and header. Exa's `EXA_API_KEY` leaves the sandbox once Exa moves |
| Worker → Executor | strip `host`, `origin`, `cookie`, `authorization` and forwarding headers; set `Authorization: Bearer <access token>`; stream the body back |
| Token store | Executor refresh and access tokens in Percy's storage, encrypted with a Worker secret |
| Refresh | when the access token has less than 10 minutes left; and a daily cron refresh so an idle Percy never passes the 30-day refresh window |
| Concurrent refresh | safe: replaying the old refresh token within one hour returns the same new tokens |
| On `invalid_grant` | do not retry. Alert the owner in Slack, run the turn without Executor tools, and wait for a new device sign-in |
| First grant | the owner runs a one-off device sign-in as the `percy` account and stores the result through an admin path the Percy plan defines |

### 6. Backup and restore

| Item | Decision |
| --- | --- |
| Nightly | add `executor/executor-data` to `CRITICAL_PVCS` in `pvc-backup-cronjob.yaml`; raise `PVC_EXPECTED` in `backup-replication/cronjob.yaml` from 14 to 15 |
| Consistency | the job takes a hot `tar` while Executor runs. One spike sample restored cleanly; it is not proof |
| App sources | the source of every custom Executor app (for example the Exa wrapper) lives in Git under `apps/executor/executor-apps/`, so the instance can be rebuilt without a backup |
| Restore effect | refresh tokens rotate. A restored database does not know the refresh token Percy holds, so Percy gets `invalid_grant` and alerts. The DR runbook adds: redo Percy's device sign-in. Mac clients sign in again through `/mcp` or `codex mcp login` |
| Rebuild without a backup | deploy, set up the owner, redeploy apps from Git, re-enter upstream keys, recreate bot accounts and connections, re-grant |

### 7. Which servers move

| Server today | Where | Moves? | How |
| --- | --- | --- | --- |
| Exa (`exa-key`, Percy's `EXA_API_KEY`) | Mac stdio, Percy | **phase 1** | Executor app: `mcpRouter` on `https://mcp.exa.ai/mcp`, provider with `secrets` + `header("x-api-key")`, app-level account |
| Voiceflow | Mac HTTP + OAuth | phase 2 | app with `oauth2({ discover })`, as Executor's Axiom example |
| agentic-coding-school, superlogical | Mac + Codex, HTTP | phase 2 | `mcpRouter`; auth to check per server |
| docfork | Mac stdio (`npx`) | phase 2 if a hosted endpoint exists | Executor cannot run stdio servers (upstream #2605 open) |
| Home Assistant (`ha-mcp`) | Mac stdio | later | HA's own MCP server integration is off (404). Needs it turned on, egress to `home-assistant`, and `EXECUTOR_APPS_ALLOW_PRIVATE_FETCH=true`, which widens what any app can reach |
| mirroir, Codex `node_repl` | Mac only | no | local devices and processes |
| claude.ai connectors | claude.ai | no | managed by claude.ai |

Phase 1 adds Executor beside the Mac's existing servers and removes nothing from the Mac.
Removing a local server is a separate step per server (see "Changes of meaning").

## Evidence: assumptions and spike results

Spikes ran 2026-12-11 on the Mac with throwaway instances, a throwaway tunnel, VPC
Service and Worker, all deleted afterwards. Docs and source were read at upstream commit
`21bfe4b` (2026-12-11 HEAD), not at the beta.84 tag.

| # | Item | Tier | Evidence |
| --- | --- | --- | --- |
| 1 | beta.84 supports scoped connections and the device flow | ✅ | spike: register, device code, approve, token; scoped search shows only the chosen tools; excluded tool returns GrantForbidden |
| 2 | Claude Code 2.1.346 calls tools through a static bearer and through a Worker proxy | ✅ | `claude -p --mcp-config` both ways; read, 20 s call and GrantForbidden correct |
| 3 | beta.84 exposes no per-app tools, so #2666 cannot occur | ✅ | tool list: search, describe, call, execute, resume, skills |
| 4 | Worker → VPC Service → tunnel → Executor carries MCP | ✅ | spike, 100–200 ms per call |
| 5 | A 150 s tool call survives the path | ✅ | 200 after 150.3 s |
| 6 | Refresh through the Worker works; old refresh token replays within 1 h | ✅ | 200, rotated token; replay returned the same tokens; garbage token → 400 `invalid_grant` |
| 7 | The homelab tunnel (cloudflared 2026.12.0, QUIC) serves a VPC Service to a cluster DNS name | ✅ | `n8n.n8n.svc.cluster.local:5678/healthz` 200 three times; service deleted after |
| 8 | Token validity ignores the request Host | ✅ | spike via `localhost` and a spoofed host |
| 9 | Codex 0.177.1 signs in with `codex mcp login` | ✅ | "Successfully logged in"; isolated `CODEX_HOME` |
| 10 | Codex calls tools after that sign-in | ⚠️ | not run |
| 11 | Claude Code's interactive `/mcp` OAuth sign-in against Executor | ⚠️ | not run; needs the owner at a terminal |
| 12 | Exa wrapper app with an app-level key works | ✅ | deployed on beta.84; `web_search_exa` returned results (owner token) |
| 13 | Exa wrapper works through a bot's scoped connection | ⚠️ | not run: the app was never shared to the bot group |
| 14 | The Exa key never appears in tool results | ⚠️ | the spike's check could not fail; untested. Docs say the fetch proxy masks placed secrets in responses up to 1 MiB |
| 15 | Hot `tar` of `/app/data` restores cleanly | 🟡 | one sample under 40 concurrent calls |
| 16 | beta.84 runs as uid 1000, read-only root, no capabilities | 🟡 | spike in Docker; the image's root-owned `/app/data` needed a manual chown there. Kubernetes `fsGroup` should replace that, not yet run |
| 17 | Workers VPC stays available and its API stays compatible | 🟡 | open beta since 2025-11-05; binding API unchanged since launch |
| 18 | Percy's deploy token can bind a VPC Service with Bind only | ⚠️ | not run; error 10196 is the expected failure |
| 19 | `executor.h0melab.work` over LAN https works for both clients' OAuth | ⚠️ | spikes used `http://localhost` |
| 20 | beta.84 behaviour matches the HEAD docs read | 🟡 | docs read at HEAD; behaviour spot-checked on beta.84 only for items above |
| 21 | A connection can limit an app to read-only tools | 🟡 | `ToolScope` in source has `all`, `readOnly`, `selected`; only `selected` was run |
| 22 | Approval mode `browser` asks the owner in the browser when Claude Code or Codex calls a tool marked `always()` | ⚠️ | not run |

**Validate before build** (every item below ✅): 10, 11, 14, 16, 19, 21 and 22 in the
first plan task, against the real deployment where possible; 13 and 18 in Percy's plan; 15 by a restore drill after
the first nightly backup; 17 and 20 by reading the beta's release notes at each upgrade.

## Changes of meaning

| What changes | Readers | Effect |
| --- | --- | --- |
| `cloudflare-tunnel` egress gains `executor:4400` | cloudflared; any Worker in the account with a VPC binding to this tunnel | such a Worker can reach Executor's port. It still needs an Executor token |
| `CRITICAL_PVCS` gains an entry; `PVC_EXPECTED` 14 → 15 | `pvc-backup-cronjob`, `backup-replication`, `backup-nightly-verify` skill, `docs/subsystems/backup-restore.md` | both numbers move in one commit, or replication fails the count check |
| Percy's Exa moves from a sandbox key to Executor | Percy `box/run-turn.mjs`, `src/turn.ts`, `src/env.ts`, its tests and setup docs | Percy's Exa depends on the homelab; if the homelab is down, Percy runs without Exa |
| Mac Exa moves to Executor (after phase 1) | `~/.claude/CLAUDE.md` "Web search and tools" table names `mcp__exa-key__web_search_exa`; `~/.claude/reference/tools.md` Exa section | tool names change to `mcp__executor__call`; both files must change in the same step |
| A server's tools move behind `mcp__executor__*` | `~/.claude/settings.json` allow list (`mcp__homeassistant__*`, `mcp__docfork__*`) | Claude Code allows `mcp__executor__*`; the `mac` connection and the apps' approval rules become the gate for every tool behind Executor (owner's choice, 2026-12-11) |
| App count 17 → 18 | `docs/HOMELAB_ANALYSIS.md`, `docs/subsystems/apps.md`, `networking.md` | update after merge |
| New secrets | `docs/SECRETS_ROTATION.md` | add the encryption key, the auth secret, and Percy's grant (re-grant on rotation) |

## Check scope

| Check | Failures it must catch |
| --- | --- |
| Uptime Kuma HTTP monitor on `/health` (alerts via VMAlert) | Executor down or not ready |
| Percy's `invalid_grant` alert | Percy's grant revoked, expired or lost after a restore |
| Monthly review `wrangler vpc service list` | VPC Service deleted or pointed elsewhere |
| Nightly backup count | `executor-data` missing from the nightly archive |

Not covered: a broken upstream MCP server behind Executor. Executor reports that per call.

## Left to the builder

Resource numbers; the Renovate rule's exact form; file layout inside `apps/executor/`;
the Uptime Kuma monitor details; Percy's storage choice for tokens (in Percy's plan).
