# Executor

[Executor](https://executor.sh) is an MCP gateway. Each client connects to one Executor endpoint. Executor holds the upstream MCP servers as apps, their API keys, and each client's tool list. The design is [`docs/superpowers/specs/2026-12-11-executor-mcp-gateway-design.md`](../../docs/superpowers/specs/2026-12-11-executor-mcp-gateway-design.md); this file holds the operating steps and the state that a rebuild must recreate.

| Item | Value |
| --- | --- |
| Image | `ghcr.io/usefulsoftwareco/executor-selfhost`, pinned in `deployment.yaml`, one replica, `strategy: Recreate` |
| Dashboard and MCP endpoint | `https://executor.h0melab.work`, LAN only. No Cloudflare Tunnel hostname |
| Bot path | a Workers VPC Service named `executor` (below). It reaches the Service over the homelab tunnel |
| Data | PVC `executor-data` (`local-path`, 5Gi), mounted at `/app/data`. On beta.84 and beta.92 the data is under `/app/data/product/` and `/app/data/workerd/` |
| Backup | none. Executor is rebuilt from Git, this file and 1Password (owner's decision, 2026-12-11) |
| Monitoring | Uptime Kuma monitor `Executor` on `http://executor.executor.svc.cluster.local:4400/health`, every 60 s. `UptimeKumaMonitorDown` fires after 5 minutes down |
| Drill instance | [`drill/README.md`](drill/README.md): a disposable copy on Rancher Desktop |

## Where things live

| What | Where |
| --- | --- |
| `EXECUTOR_ENCRYPTION_KEY`, `BETTER_AUTH_SECRET` | SOPS, `executor-env-secret.yaml` |
| App sources | `executor-apps/` (one wrapper per upstream server) |
| Scripts | `scripts/deploy-app.mjs` deploys an app; `scripts/check-connection.mjs` proves a connection's tool list; `scripts/account-health.mjs` is the account-health CronJob; `scripts/seed-monitor-grant.mjs` makes its first grant |
| The `monitor` bot's grant | SOPS, `monitor-seed-secret.yaml` (the seed), and the Secret `executor-monitor-grant` in the cluster (the rotated grant, never in Git). See "Account alerts" |
| The Uptime Kuma push tokens and the `monitor` connection UUID | SOPS, `monitor-push-secret.yaml` |
| Owner, PercyBot and `monitor` passwords and email addresses; the Exa API key (item `Exa API`); the Context7 API key (item `Context7_API`, field `credential`); the RevenueCat key (item `RevenueCat Executor key`, field `credential`); the Home Assistant token (item `Home Assistant Executor token`, field `credential`) | 1Password |
| The Home Assistant token | a long-lived access token named `executor` on Home Assistant's admin account (2027-01-01), entered in the `homeassistant` app's account. Home Assistant logs every call through Executor as that account |
| The RevenueCat key's scope | a RevenueCat API v2 secret key, read-only, limited to the Optivide project. The owner made it and entered it in the `revenuecat` app's account (2026-12-31) |
| The Voiceflow key | only in the `voiceflow` app's account. It is a personal key of the owner's Voiceflow account, named `executor-homelab`: all workspaces and projects, read and write, expires 2027-12-27. To replace it, create a new one in Voiceflow (Settings → Personal keys), enter it in the app's account (Apps → voiceflow → Accounts), and run `vf_workspace_list` from the app's Tools tab. If it returns the workspace, delete the old key in Voiceflow |
| The UUID of each connection | 1Password item `Executor connections` (the owner creates it; not there yet on 2026-12-12), and the client that uses it (below). The repo is public, so this file names connections, not their UUIDs |
| The VPC Service ID | the Cloudflare account. `wrangler vpc service list` shows it |
| The homelab tunnel ID | SOPS, `infrastructure/configs/cloudflare/tunnel-mgmt-token.yaml`, key `CF_TUNNEL_UUID` |

## State to recreate after a rebuild

The dashboard is the source of these objects. If you change one in the dashboard, change these tables in the same week.

### Organization

Slug `executor`. The owner created it in the owner setup.

### Accounts

| Account | Role | Groups | How it was made |
| --- | --- | --- | --- |
| the owner | owner | `owners` | owner setup |
| `PercyBot` | member | `bots` | an invite link: Organization → Add member → email and role Member → Create invite link → Copy link. The recipient opens the link and selects **Join with this invitation** on the sign-in page |
| `monitor` | member | `monitors` | an invite link, as for `PercyBot` (2026-12-27) |

### Groups

| Group | Members | Use |
| --- | --- | --- |
| `owners` | the owner | the owner's own clients |
| `bots` | `PercyBot` | bot accounts (Percy; Otto later) |
| `monitors` | `monitor` | the account-health CronJob's bot ("Account alerts") |

### Apps and audiences

An audience is a closed list: if an app is shared only with `bots`, the owner's tool calls to it fail with `UnknownTool`. So every audience lists `owners` too.

| App | Source | Audience | Account |
| --- | --- | --- | --- |
| `Executor` | built in | everyone in the organization | none |
| `exa` | `executor-apps/exa` | groups `owners`, `bots` and `monitors` | app-level account with the Exa API key |
| `voiceflow` | `executor-apps/voiceflow` | groups `owners`, `bots` and `monitors` | app-level account with the Voiceflow key. Voiceflow refuses Executor's OAuth callback URL (`invalid_redirect_uri` at client registration, 2026-12-27), so the app uses a key, which Voiceflow's MCP server accepts as `Authorization: Bearer <secret-key>` |
| `agentic-coding-school` | `executor-apps/agentic-coding-school` | groups `owners`, `bots` and `monitors` | app-level OAuth account: the owner signs in to Agentic Coding School and approves Executor (2026-12-27) |
| `superlogical` | `executor-apps/superlogical` | groups `owners`, `bots` and `monitors` | app-level OAuth account: the owner signs in with Discord and approves "Superlogical Beta" (2026-12-27) |
| `context7` | `executor-apps/context7` | groups `owners`, `bots` and `monitors` | app-level account with the Context7 API key, sent as the header `CONTEXT7_API_KEY` |
| `revenuecat` | `executor-apps/revenuecat` | groups `owners` and `monitors`. Not `bots`: Percy does not get it | app-level account with the RevenueCat key ("Where things live"), sent as `Authorization: Bearer <key>`. RevenueCat's OAuth accepts only clients it has allowlisted: Executor's sign-in got `invalid_client`, "The client is not registered" (2026-12-31) |
| `expo` | `executor-apps/expo` | groups `owners` and `monitors`. Not `bots` | app-level OAuth account `service`: the owner signs in to Expo and, on Expo's consent page, sets the role limit to All accounts / Developer (2026-12-31). The app registers its own secret client ("Deploy an app from Git", step 4) |
| `homeassistant` | `executor-apps/homeassistant` | groups `owners` and `monitors`. Not `bots` | app-level account with the Home Assistant token ("Where things live"), sent as `Authorization: Bearer <token>`. Home Assistant's built-in "Model Context Protocol" server, with all AI tools exposed, administrator account required and read-only off. `ha.h0melab.work` is LAN-only ("Network") |

Exa replies larger than 1 MiB can carry the raw Exa key to the caller: Executor masks keys only in replies up to 1 MiB (spec, evidence row 14). The owner accepted this for Exa on 2026-12-11, for Voiceflow, Context7, agentic-coding-school and superlogical on 2026-12-26, and for RevenueCat and Expo with `monitors` on 2027-01-01, and for Home Assistant with `monitors` on 2027-01-01. Share any other app with `bots` or `monitors` only if a reply over 1 MiB from it carries no key (design spec, section 5).

### Connections

A connection sets the apps and tools one account's clients can use.

| Connection | Account | Apps and tools | Clients |
| --- | --- | --- | --- |
| `mac` | the owner | `exa`, `voiceflow`, `agentic-coding-school`, `superlogical`, `context7`, `revenuecat`, `expo` and `homeassistant`: all tools. `Executor` app off | Claude Code and Codex on the Mac. Claude Code allows `mcp__executor__homeassistant_*` without asking (owner, 2027-01-01). Claude Code has no direct RevenueCat server left, and dotfiles deny the Expo plugin's server (`deniedMcpServers`, `serverUrl` `https://mcp.expo.dev/*`), so both go through Executor |
| `monitor` | `monitor` | specific tools: the probe tool of each app in `scripts/account-health-probes.json`, nothing else. `Executor` app off | the account-health CronJob, through the Service |
| `percy` | `PercyBot` | `exa`: specific tools `web_search_exa` and `web_fetch_exa`. `voiceflow`, `agentic-coding-school`, `superlogical` and `context7`: specific tools, the names in each app's `percy-tools.txt`. `Executor` app off | Percy's Worker, through the VPC Service, since 2026-12-13 |

A new connection allows all tools of each app. For a bot, select **Specific tools**. `percy` leaves out `agent_run` and `agent_run_status`: an agent run is open-ended research billed per run (owner's decision, 2026-12-12). On `voiceflow`, Percy may change things (owner, 2026-12-26) but not spend money or delete a project or workspace (owner, 2026-12-27).

## Approval modes

An app's code decides which tools ask for approval: `withApprovals` with `always()`. The Exa app sets no approval rule. Each grant decides how an approval reaches a person. Source: [Executor's approval-modes page](https://executor.sh/docs/mcp/approval-modes), read 2026-12-12, and the checks on 2026-12-12.

| Mode | Sign-in label | What happens to a call that needs approval | Used by |
| --- | --- | --- | --- |
| `browser` | In your browser | the call returns an approval link. The owner approves it in a signed-in browser, then the client calls `resume` | the Mac clients |
| `model` | Through your agent | the client answers with `resume`; Executor accepts the client's answer | nobody |
| `native` | In your client | the client shows its own form; Executor cannot check that it asked anyone | nobody |
| `automatic` | Automatic | approved with no Executor prompt | Percy |

| Gotcha | Detail |
| --- | --- |
| An OAuth grant keeps the mode chosen on the sign-in screen | `?elicitation_mode=` in the URL only preselects the **Approvals** selector on that screen, for the browser sign-in and the device sign-in alike. A later URL change does not change the grant. To change the mode, revoke the grant in the dashboard (Connections → Connected agents → Revoke) and sign in again |
| A grant that is not `browser` can approve without asking | on 2026-12-12 Claude Code, signed in with no `elicitation_mode` in the URL, ran an `always()` tool with no prompt. Activity recorded "Approved by" the owner |
| A personal access token reads the mode from each request | a bare token request runs as `automatic` |
| A `browser` request resumes only in the MCP session that started it | a new `codex exec` cannot resume an earlier run's approval. Approve, then resume in the same session |
| A bot's connection lists only the tools the owner approved for it | `automatic` runs an `always()` tool, or one that writes or deletes, without asking anyone. The owner approved Voiceflow tools that change and delete things for Percy ("Grant a bot", Percy's tool list) |

## Add a Mac client

The MCP URL is `https://executor.h0melab.work/mcp?connection=<mac UUID>&elicitation_mode=browser`. Copy the UUID from 1Password or from the connection's Connect dialog in the dashboard.

| Client | Register | Sign in |
| --- | --- | --- |
| Claude Code | `claude mcp add --scope user --transport http executor '<URL>'` | `/mcp` → executor → Authenticate. On the sign-in screen set **Tools** to "All tools" |
| Codex | `[mcp_servers.executor]` with `url = "<URL>"` in `~/.codex/config.toml`. The dotfiles template `dot_codex/private_config.toml.tmpl` keeps it inside `{{ if eq .chezmoi.os "darwin" }}`: the claude-telegram pod applies the same file and cannot reach the LAN | `codex mcp login executor`. Leave **Tools** on "Legacy" |

On the sign-in screen, check that **Approvals** shows "In your browser" before you approve. The URL only preselects it. If a grant has another mode, revoke it in the dashboard (Connections → Connected agents → Revoke) and sign in again.

An OAuth grant also keeps the **Tools** mode chosen on the sign-in screen (beta.114). The URL's `tool_mode` does not reach an OAuth grant: Executor's source reads it only for personal access tokens. The `mac` connection's own mode stays "Legacy", so a grant that picks nothing stays on the generic tools. If you need to change a grant's mode, revoke the grant and sign in again. The dashboard does not show a grant's mode. Check the tool list in a new session.

| Tools mode | The client lists | Used by |
| --- | --- | --- |
| Legacy | `search`, `describe`, `call`, `execute`, `resume`, `skills` | Codex. In spike S6, Codex's auto-reviewer checked every `call` and `execute` the operator tried |
| Optimized | the same tools and one tool per app, which runs any tool of that app | nobody |
| All tools | the same tools and one tool per upstream tool, named `<app>_<tool>`, for example `mcp__executor__exa_web_search_exa`. A tool name with a character outside letters, digits and `_` gets an 8-character hash suffix | Claude Code, since 2026-12-27 |

Claude Code runs only these Executor tools without its auto-mode check (`~/.claude/settings.json`, dotfiles):

- `mcp__executor__search`
- `mcp__executor__describe`
- `mcp__executor__skills`
- `mcp__executor__context7_resolve_library_id_04eb522f`
- `mcp__executor__context7_query_docs_9fb3c07b`

Every other Executor tool, Exa's included, goes through the check. In spike S2 on a throwaway instance (2026-12-27), none of `search`, `describe` and `skills` ran the upstream tool a request named. The check saw every tested call through `call`, `execute`, `resume` and through individual tools outside the allow list. The operator did not try every Exa tool (phase 2 design, spike S2).

Sign in with OAuth, not a personal access token. With a token the tools work, but the approval page refuses every approval (403).

| If | Then |
| --- | --- |
| the connection's UUID changed (a rebuild) | update both registrations and sign in again |
| Claude Code keeps asking for the old URL after `claude mcp remove` and `add` | the old OAuth state survives the re-add, and Executor answers 401. Call the `mcp__executor__authenticate` tool from a session; it asks for the new resource |
| a call stops after 60 s | the client's timeout, not Traefik's or Executor's: Traefik logs status 499. Executor finishes the call anyway. The settings are `MCP_TOOL_TIMEOUT` (Claude Code) and `tool_timeout_sec` (Codex). The owner left both at their defaults (2026-12-12) |

## Deploy an app from Git

1. Get the organization ID and a token. Do not read the ID from `GET /api/context`: on beta.124 it answers `OrganizationForbidden` to an organization token.

   | Route | Steps |
   | --- | --- |
   | With a browser | In the dashboard, at `/account/tokens`, create a personal access token with the organization scope ("Full account" is not needed). For the ID, open `https://executor.h0melab.work/api/auth/organization/list` in the same signed-in browser: it is `[0].id` |
   | Without a browser | Follow [`drill/README.md`](drill/README.md), "Recreate the state by API", in its order, with `https://executor.h0melab.work` in place of `localhost:14400`: sign in for a session cookie, read the ID from `GET /api/auth/organization/list` (`[0].id`), then create the token with that ID. These calls have run only against the drill (beta.84), not against production on beta.124 |

2. Check the token: `GET /api/organizations/<org>/apps` with it answers 200. The organization list itself answers 401 to a token (beta.124, 2027-01-01), so it needs the session cookie.
3. Deploy. Run it from the repo root, with the token in `EXECUTOR_TOKEN`:

   ```sh
   node apps/executor/scripts/deploy-app.mjs --url https://executor.h0melab.work --org <organization ID> --name exa apps/executor/executor-apps/exa
   ```

   It prints the app ID. To deploy a new version of an existing app, pass `--app <app ID>` in place of `--name`.
4. Enter the upstream key in the app's account. These API calls did it on 2026-12-12, with the same token:

   | Call | Body |
   | --- | --- |
   | `POST /api/organizations/<org>/apps/<app>/accounts/app/exa/connections` | `{}`. The reply's `id` is the account request |
   | `POST /api/organizations/<org>/connections/<request id>/submit` | `{"method":"apiKey","fields":{"apiKey":"<Exa key>"}}` |

   For Context7, RevenueCat and Home Assistant, put the app's provider name in place of `exa` in the first path: `accounts/app/context7/connections`, `accounts/app/revenuecat/connections` or `accounts/app/homeassistant/connections`; Home Assistant's submit body is `{"method":"token","fields":{"token":"<token>"}}`. The owner runs a script that reads the RevenueCat key from 1Password (item `RevenueCat Executor key`, field `credential`) and sends both calls. No agent sees the key.

   For an OAuth app (`agentic-coding-school`, `superlogical`, `expo`), skip the calls. The owner opens the app in the production dashboard and signs in its account, named `service` in the app's `index.ts`, through the upstream sign-in page.

   The `expo` app sets `tokenEndpointAuthMethod: "client_secret_basic"`. That makes Executor register a client with a secret (RFC 7591 dynamic registration). Without it, Executor names its client by a metadata document URL, which Expo must fetch. Expo cannot reach this LAN-only host, so it answers `invalid_client`, "The client is not registered".

5. Set the audience (the table above), in the dashboard or with `GET` and then `PATCH /api/organizations/<org>/apps/<app>/access`, body `{"audience":{"kind":"groups","groups":[<group IDs>]},"revision":<revision from the GET>}`.
6. Delete the token.

## Grant a bot

1. Make the bot's account (invite link, above) and add it to `bots`. Its password goes to 1Password.
2. Signed in as the bot, create its connection with **Specific tools**. Store the UUID in 1Password.
3. Check it. The device sign-in prints a code; approve it as the bot, with Approvals set to Automatic:

   ```sh
   ALLOW=$(for a in voiceflow agentic-coding-school superlogical context7; do
     sed "s/^/$a./" "apps/executor/executor-apps/$a/percy-tools.txt"; done | paste -sd, -)
   node apps/executor/scripts/check-connection.mjs --url https://executor.h0melab.work --connection <percy UUID> \
     --allow "exa.web_search_exa,exa.web_fetch_exa,$ALLOW" \
     --call exa.web_search_exa,exa.web_fetch_exa,voiceflow.vf_workspace_list,agentic-coding-school.list_classes,superlogical.list_changelog,context7.resolve-library-id,context7.query-docs \
     --input 'exa.web_search_exa={"query":"executor mcp gateway","objective":"connection check","numResults":1}' \
     --input 'exa.web_fetch_exa={"urls":["https://example.com"],"maxCharacters":300}' \
     --input 'voiceflow.vf_workspace_list={}' \
     --input 'agentic-coding-school.list_classes={}' \
     --input 'superlogical.list_changelog={}' \
     --input 'context7.resolve-library-id={"query":"Kustomization dependsOn","libraryName":"flux"}' \
     --input 'context7.query-docs={"libraryId":"/fluxcd/flux2","query":"Kustomization dependsOn"}' \
     --input 'exa.agent_run_status={"runId":"check-connection-none"}' \
     --deny exa.agent_run_status
   ```

   Expected: `PASS`. The script revokes its grant at the end.

   | Option | Means |
   | --- | --- |
   | `--allow` | the tools the connection must list, no more and no fewer. The script reads every `search` page |
   | `--call` | the allowed tools the script runs, each with an `--input`, or `none`. Name only tools that are safe to run: a tool that writes stays in `--allow` and out of `--call` |
   | `--deny` | a tool outside the grant. The script calls it for real if the grant lets it through, so name one that is safe to run |

   If a `--call` tool is not in `--allow`, has no `--input` or is named twice, or if `--call` is given twice, the script exits 2 before it signs in.

   The script expects the `--deny` call to fail with `GrantForbidden`. For a tool of an app that is not in the connection, Executor answers `UnknownTool` instead, and the script prints `FAIL: deny call failed with UnknownTool, not GrantForbidden`. On a connection with all tools of each app, such as `mac` or a check connection, every possible `--deny` tool is of that kind (beta.124, 2027-01-01). If the connection holds all tools, pick as `--deny` a real, safe tool of an app outside the connection, and confirm its name from another connection's tool list first. A misspelled name also gives `UnknownTool`. Then, if `UnknownTool` is the only reason after `FAIL:`, read the result as a pass. The exact-list and revocation checks still must pass.

   **Percy's tool list.** Each task that adds an app to `percy` adds its rows here and to the check above.

   | App | Tool | Called by the check | `--input` |
   | --- | --- | --- | --- |
   | `exa` | `web_search_exa` | yes | `{"query":"executor mcp gateway","objective":"connection check","numResults":1}` |
   | `exa` | `web_fetch_exa` | yes | `{"urls":["https://example.com"],"maxCharacters":300}` |
   | `voiceflow` | the 294 names in `executor-apps/voiceflow/percy-tools.txt`: every tool the app listed on 2026-12-27 except `vf_billing_top_up_credits`, `vf_billing_update_credits`, `vf_billing_update_subscription`, `vf_project_delete` and `vf_workspace_delete` (owner, 2026-12-27). A tool Voiceflow adds later stays off `percy` until a PR that the owner approves adds it to that file | `vf_workspace_list` only | `{}` |
   | `agentic-coding-school` | all 15 tools the app listed on 2026-12-27, in `executor-apps/agentic-coding-school/percy-tools.txt`. Five of them change the owner's account (owner, 2026-12-27: "all permissions"); the table below lists them | `list_classes` only | `{}` |
   | `superlogical` | all 11 tools the app listed on 2026-12-27, in `executor-apps/superlogical/percy-tools.txt`; all of them only read (owner, 2026-12-27) | `list_changelog` only | `{}` |
   | `context7` | `resolve-library-id` and `query-docs`, in `executor-apps/context7/percy-tools.txt`. Both only read. The other seven tools the app listed on 2026-12-27 stay off (owner, 2026-12-26) | both | `{"query":"Kustomization dependsOn","libraryName":"flux"}`; `{"libraryId":"/fluxcd/flux2","query":"Kustomization dependsOn"}` |

   The agentic-coding-school tools on Percy's list that change the owner's account:

   | Tool | Effect |
   | --- | --- |
   | `set_my_note` | replaces or deletes a lesson note. There is no history and no undo |
   | `set_my_progress` | marks lessons watched or unwatched |
   | `ask_course` | opens a thread with the course assistant. The school keeps the thread. Opening it counts against the owner's daily limit |
   | `start_thread` | opens a thread with the course assistant. The school keeps the thread. Opening it counts against the owner's daily limit |
   | `send_message` | sends a message in a thread. It counts against the owner's daily limit |
4. Give the bot's service the URL `https://executor.h0melab.work/mcp?connection=<UUID>&elicitation_mode=automatic`, or the VPC Service path below. For Percy, select **Gateway → Connect** in Percy's web UI, then approve the grant as `PercyBot`.

## Account alerts

An app's upstream key or sign-in can break while Executor itself stays up, and then the Mac and Percy get errors from that app. The CronJob `executor-account-health` catches this (schedules in the table under "What alerts"). Design: `docs/superpowers/specs/2026-12-27-executor-account-alerts-design.md`.

**How it works.** At minutes 2, 7, ... 57 of each hour (UTC) the Job:

1. picks the `monitor` bot's grant: the seed in `monitor-seed-secret.yaml` if the Secret `executor-monitor-grant` is empty or the seed is newer, otherwise the saved grant;
2. refreshes it through the Executor Service and saves the rotated refresh token to `executor-monitor-grant` before any call. If the refresh or the save fails, it pushes nothing and exits 1;
3. picks the due apps in `scripts/account-health-probes.json`. An app without `everyMinutes` is due on every run. An app with `everyMinutes: 60` is due only on the run scheduled at minute 2. An app with `everyMinutes: 360` is due only on the runs scheduled at 00:02, 06:02, 12:02 and 18:02 UTC. The Job reads its scheduled minute from its own name, so a slow pod start does not skip an app;
4. makes one read call per due app, all at once, through the `monitor` connection;
5. pushes to that app's Uptime Kuma push monitor `executor: <app>`: `up` if the call returned content, `down` if the upstream refused (its result has `isError: true`). For an Executor error (`GrantForbidden` included), a timeout or an unreadable reply it pushes nothing.

**What alerts.** `UptimeKumaMonitorDown` fires after a monitor is down for 5 minutes. Alertmanager sends both alerts below to Telegram, not Slack. Telegram shows only an alert's summary. If the alert is about an `executor:` monitor or an `executor-account-health-` Job in `executor`, its summary ends with `Next step: apps/executor/README.md, "When an alert fires"`. The Job's `FAIL:` line and its count of apps without a push end the same way:

| Failure | Monitor goes down | Alert |
| --- | --- | --- |
| the upstream refuses the key or sign-in | at the next successful probe's `down` push: within 11 minutes of the break for a five-minute app, 66 minutes for an hourly one, 6 hours 6 minutes for a 6-hourly one (a run starts up to 120 s late and lasts up to 240 s) | 5 minutes later |
| an Executor error, a timeout, a failed push, or a skipped or failed run | for each monitor that got no push, when its heartbeat since its last push runs out (1200 s for a five-minute app, so one missed run does not expire it; 5400 s for an hourly one; 23400 s for a 6-hourly one), even if every service is fine | 5 minutes later |
| a run exits 1 (a failed step before the probes, a probe with no push, or a push that failed twice) | monitors that got no push follow the heartbeat rule above; an explicit `down` push still takes effect at once | `JobFailed` also fires after 5 minutes |

The Job logs the grant source and `grant saved`. Once the grant is saved, it logs one line per app: `<app>: up`, `<app>: down` or `<app>: no push (<reason code>)`. If a push fails, the Job waits 1 s and tries once more. If the second try works, the line ends `, push retried (<first reason>)` and that push counts as confirmed. If both fail, the line ends `, push failed (<reason>)`, for example `<app>: up, push failed (HTTP 404)`: the probe worked but the Job could not confirm the push. A failure before that, such as a refused refresh, logs one `FAIL:` line and stops. It never logs a token or reply text.

| Part | Where |
| --- | --- |
| route | a probe call per app through a bot connection; no owner token in the cluster (owner, 2026-12-27) |
| credentials | the `monitor` grant (seed in SOPS, rotated copy in `executor-monitor-grant`); the push tokens and connection UUID in `monitor-push-secret.yaml` |
| monitored set | `exa`, `context7`, `voiceflow`, `agentic-coding-school`, `superlogical`, `revenuecat`, `expo`, `homeassistant` |
| schedules | every 5 minutes: `voiceflow`, `agentic-coding-school`, `superlogical`, `revenuecat`, `expo`, `homeassistant` (owner, 2027-01-01). Hourly (`everyMinutes: 60`): `exa`, which charges per search. Every 6 hours (`everyMinutes: 360`, owner, 2027-01-01): `context7`, whose free plan allows 1,000 calls a month; hourly would use about 720 of them |
| push monitors | Uptime Kuma, `executor: <app>`, push type, 0 retries; heartbeat 1200 s, 5400 s for an hourly app, 23400 s for a 6-hourly app |

**When an alert fires.** Read the log of the latest Job that probed the app: `kubectl -n executor get jobs`, then `kubectl -n executor logs job/<name>`. For `exa` and `context7`, find it by the schedule in the table above ("schedules"); each log's first line gives the Job's scheduled time (`slot:`).

The cluster keeps only the last 3 successful and 3 failed Jobs, so with a run every 5 minutes the one you need may be gone:

| Alert | Where the result is if the Job is gone |
| --- | --- |
| the app's monitor went down on a `down` push | the monitor's last heartbeat message in Uptime Kuma gives the reason, for example `upstream error`. The run succeeded, so its Job is deleted after 15 minutes |
| the heartbeat ran out (no push) | a run that leaves an app without a push fails, so it stays among the 3 failed Jobs. If newer failures replaced it, or no run started, read the pod logs in Loki (`{namespace="executor"}` around the alert time) and the CronJob's events | If a run passed the grant step but left an app without a push, its last line counts those apps, for example `2 apps without a push`. Then take the first row that fits:

| The log or the cluster shows | Likely cause | Fix |
| --- | --- | --- |
| all six five-minute `executor:` monitors are down, and the latest Job started more than 10 minutes ago, or no account-health Job is left (the cluster deletes a finished Job after 24 hours) | the CronJob is suspended or cannot start. `CronJobNotScheduled` does not fire for a suspended CronJob, because kube-state-metrics drops its next-schedule metric | run `kubectl -n executor get cronjob executor-account-health` and `kubectl -n executor get events`. If `SUSPEND` is `True`, remove `suspend: true` in a PR. If a resume lands within 120 s of a missed slot, that slot runs at once |
| `FAIL: refresh: HTTP 400 invalid_grant` | the `monitor` grant was revoked, or its refresh token is no longer valid | Re-grant (below) |
| `FAIL: save grant: <reason>` | the run refreshed the grant but could not store the new token, so the stored one may no longer be valid. A 403 means the API server refused the write; in the drill below, the Role lacked `update` on `executor-monitor-grant` | fix the cause, then Re-grant. If the cause is in Git, put both in one PR, as the failed-save drill below did |
| `FAIL: seed grant has a malformed seed_id` or `FAIL: no grant: …` | the seed file holds a broken grant | Re-grant |
| `FAIL: saved grant has a malformed seed_id` or `FAIL: the saved grant is incomplete …` | the Secret `executor-monitor-grant` holds a broken grant. A new seed cannot replace a saved grant whose `seed_id` is malformed or empty, and Flux never overwrites this Secret (`IfNotPresent`) | first run `kubectl -n executor delete secret executor-monitor-grant`, then `fr`: Flux recreates the Secret empty. Then Re-grant; the next run takes the new seed. Delete the Secret before you re-grant. The Job cannot use the broken grant. If you delete the Secret after the new seed goes live, you may discard a token the Job has already rotated and saved. The drill below confirmed recovery when Flux recreated the Secret before the new seed went live. |
| another `FAIL:` line (`read Secrets`, `config`, `metadata`, or `refresh` with a timeout) | a Secret, a Role rule or the Executor Service is missing or down | compare `account-health-*.yaml` and the Secrets with Git, and check that the `executor` pod is ready |
| `<app>: up, push failed (<reason>)` or `<app>: down, push failed (<reason>)` | the Job could not confirm the push after two tries: Uptime Kuma refused it or did not answer | check that the push monitor `executor: <app>` exists and is active, that its token in `monitor-push-secret.yaml` matches, and that Uptime Kuma is up. If the probe said `down`, also follow the next row |
| `<app>: down` | the upstream answered the probe with an error. That is often a refused key or sign-in, but an upstream outage or a probe input it no longer accepts gives the same result | from Claude Code, call the app's probe tool (`scripts/account-health-probes.json`) through Executor and read the error. If it refuses the key, enter a new one in the app's account (Apps → `<app>` → Accounts); "Where things live" says where each key comes from. If it refuses the sign-in (agentic-coding-school, superlogical, expo), the owner signs the app's account in again there |
| `<app>: no push (<code>)` | Executor refused the call, or the call timed out or gave an unreadable reply. `GrantForbidden` means the `monitor` connection cannot reach the app | for `GrantForbidden`, check steps 1-2 of "Add an app to the monitored set" for that app. Otherwise check the `executor` pod and the app's upstream |

| App | `down` path |
| --- | --- |
| `agentic-coding-school`, `superlogical` | untested. The owner accepted this gap (2026-12-27): neither service offers a way to make its sign-in fail on purpose |
| `revenuecat`, `expo`, `homeassistant` | untested. The owner has neither run nor waived the failure drill: revoke the key, token or sign-in at the provider, see the alert, reconnect |

**Add an app to the monitored set.**

1. Add `monitors` to the app's audience.
2. Signed in as `monitor`, add the app's read tool to the `monitor` connection with **Specific tools**.
3. Add a push monitor `executor: <app>` in Uptime Kuma (push type, 0 retries, heartbeat 1200 s, 5400 s if the probe sets `everyMinutes: 60`, 23400 s for `everyMinutes: 360`), and check that it is active, not paused. If the upstream bills or counts each call, set `everyMinutes` to an interval its quota or cost allows, and the matching heartbeat from the table below.
4. In one PR: add the probe to `scripts/account-health-probes.json` and to the test that pins that list, and add the push token under the app's slug to `monitor-push-secret.yaml` (`sops edit`).

The Job runs the due probes in parallel, so its length does not grow with the number of apps. Its worst case is 190 s:

- 120 s before the probes: four stages with 30 s timeouts; the two Secret reads run together;
- 60 s for the calls;
- 10 s for the pushes.

`activeDeadlineSeconds: 240` stops a run that hangs. A run that starts 120 s late and hits that deadline still overlaps the next start by 60 s. `concurrencyPolicy: Forbid` then delays the next run until it ends, so two runs never overlap. Heartbeats:

| Monitor | Longest gap between two pushes of a healthy app | Heartbeat |
| --- | --- | --- |
| five-minute app | one missed run: 300 + 300 s periods + 120 s late start + 240 s run = 960 s | 1200 s |
| hourly app | 3600 + 120 + 240 = 3960 s | 5400 s |
| 6-hourly app | 21600 + 120 + 240 = 21960 s | 23400 s |

The Job reads a push token for every app in `scripts/account-health-probes.json` before it refreshes the grant. If the Secret lacks one, the run logs `FAIL: config: ENOENT` and pushes nothing for any app. So the probe and its push token must reach the cluster in the same PR.

**Re-grant.** Use it after a run logs a failed refresh or save, or after a rebuild:

1. In a worktree, run `node apps/executor/scripts/seed-monitor-grant.mjs --connection <monitor UUID> --out <new file outside the repo>`. The UUID is the `connection` key of `monitor-push-secret.yaml` (`sops -d`).
2. The owner, signed in to the dashboard as `monitor`, opens the printed link and approves the code with Approvals "Automatic" and Tools "All tools".
3. Move the file over `apps/executor/monitor-seed-secret.yaml`, run `sops -e -i` on it, and merge it in a PR. The script prints no token, and the plaintext file must not stay on disk.
4. The next run logs `grant: seed`, the one after it `grant: saved`, and every push monitor reports `up`.

**Failure drills, 2026-12-27 to 2026-12-30 (UTC).** PR CI runs `scripts/account-health.test.mjs` with `lib.test.mjs` (PR #1956).

| Drill | Result |
| --- | --- |
| a missed run: the CronJob suspended after the 23:17 run (PR #1954) | passed. All five monitors went down at 00:48 and `UptimeKumaMonitorDown` fired at 00:53. `CronJobNotScheduled` did not fire (see "When an alert fires"). After the resume (PR #1955) the 01:17 run logged `grant: saved` and the alerts cleared |
| a wrong key on a copy of an app | the owner waived this drill as too much work. A spike before this design saw a refused key come back as `isError: true`, the shape that pushes `down`, and the tests replay a live upstream error of that shape. A wrong key on the live instance stays untested |
| a failed save: `update` removed from the Role (PR #1957) | passed. The 10:17 run logged `FAIL: save grant: HTTP 403; pushed nothing`. `JobFailed` fired at 10:23 and the five monitor alerts at 10:53, 96 minutes after the last push at 09:17. PR #1959 re-granted and restored `update`; PR #1960 resumed the CronJob. The 16:21 run logged `grant: seed`, the 17:17 run `grant: saved`, both with five `up`, and the alerts cleared |
| a deleted saved grant. The owner approved a new device grant at 21:37 on 2026-12-29. At 22:19 an operator deleted `executor-monitor-grant` and ran `fr`. Flux applied the new seed at 22:23 (PR #1970) | passed. Flux recreated the Secret empty. The 23:17 run logged `grant: seed (seed_id 2026-12-29T21:37:02Z)` and `grant saved`, and the 00:17 run logged `grant: saved` with the same `seed_id`. Both pushed five `up`, and all five monitors read 1 in vmsingle. The 22:17 run still refreshed the old grant after the approval |

## VPC Service

Percy's Worker reaches Executor through a Workers VPC Service, not a public hostname. The service is in the Cloudflare account, not in Git.

| Field | Value |
| --- | --- |
| Name | `executor` |
| Type | `http` |
| Host | `executor.executor.svc.cluster.local` |
| HTTP port | `4400` |
| Tunnel | the homelab tunnel |

It was created on 2026-12-12 with wrangler 4.173.1. Read the tunnel ID from SOPS into a variable; do not print it:

```sh
TUNNEL_ID=$(sops -d infrastructure/configs/cloudflare/tunnel-mgmt-token.yaml | yq '.stringData.CF_TUNNEL_UUID')
npx wrangler@4.173.1 vpc service create executor --type http --tunnel-id "$TUNNEL_ID" \
  --hostname executor.executor.svc.cluster.local --http-port 4400
```

Check, monthly. A difference fails the check:

| Check | How |
| --- | --- |
| exactly one service named `executor` | `npx wrangler@4.173.1 vpc service list` |
| its host and port equal the table above | the same list, or `vpc service get <ID>` |
| its tunnel equals `CF_TUNNEL_UUID` | `vpc service get <ID>`, compared in the shell with the variable above, never printed |
| every VPC binding in every Worker targets the `executor` VPC Service | the loop below, for every Worker on the dashboard's Workers & Pages page. wrangler 4.173.1 cannot list Workers: no command in its `--help` does |

A VPC Network is a binding in a Worker's configuration, not a resource in the account. A binding to the tunnel ID reaches everything cloudflared can reach. A binding to `cf1:network` reaches the routes in the account's default virtual network, and the tunnel's private route (`192.168.1.129/32`, rustdesk) can be one of them. The dashboard's Workers VPC → Networks tab lists the targets a Worker could bind. It does not show which Workers bind them.

The loop passes if it prints no `FAIL` line and every binding ends in `-> executor`. It reads the service ID into `SID` without printing it:

```sh
WORKERS="<names>"  # every Worker on the dashboard's Workers & Pages page, space-separated
SID=$(set -o pipefail; npx wrangler@4.173.1 vpc service list | awk -F'│' '$3 ~ / executor / {gsub(/ /,"",$2); print $2}') &&
  [ ${#SID} -eq 36 ] || echo "FAIL, executor service ID not read"
for w in $WORKERS; do
  vs=$(set -o pipefail; npx wrangler@4.173.1 deployments status --name "$w" --json 2>/dev/null |
    jq -r '.versions[].version_id') && [ -n "$vs" ] || { echo "$w: FAIL, deployment not read"; continue; }
  for v in $vs; do
    out=$(set -o pipefail; npx wrangler@4.173.1 versions view "$v" --name "$w" --json 2>/dev/null |
      jq -r --arg w "$w" --arg sid "$SID" '[.resources.bindings[] | select(.type | test("vpc"))]
        | "\($w): \(length) VPC binding(s) \(map(.type + " " + .name + (if .service_id == $sid then " -> executor" else " -> OTHER" end)))"') &&
      [ -n "$out" ] && echo "$out" || echo "$w: FAIL, version $v not read"
  done
done
```

| Run | Result |
| --- | --- |
| 2026-12-12 | two Workers, Percy's and one unrelated to the homelab; each printed `0 VPC binding(s)`. The dashboard's Bindings pages agreed |
| 2026-12-13 | `slack-agent: 1 VPC binding(s) ["vpc_service MCP_GATEWAY -> executor"]`; the other Worker printed `0 VPC binding(s)` |
| a name with no Worker | prints `FAIL, deployment not read` |
| a version ID that does not exist | prints `FAIL, version <ID> not read` |
| `vpc service list` exits non-zero, or `SID` is empty | prints `FAIL, executor service ID not read` |
| the classifier on hand-made bindings: one holding the service ID, one holding another ID | `-> executor`, then `-> OTHER` |
| a hand-made `vpc_networks` binding whose `tunnel_id` holds the service ID (2026-12-13) | `-> OTHER` |

On 2026-12-13, `versions view --json` showed Percy's binding with these fields:

| Field | Value |
| --- | --- |
| `type` | `vpc_service` |
| `name` | `MCP_GATEWAY` |
| `service_id` | the `executor` service ID |

The loop compares only `service_id`. If it searched the whole binding, the ID in an unrelated field, such as a `vpc_networks` binding's `tunnel_id`, would also print `-> executor`.

The cloudflared egress policy limits what any VPC Service on the tunnel can reach. Traffic through a VPC Service skips Cloudflare Access.

## Network

Executor reaches two LAN-only names through Traefik (design `docs/superpowers/specs/2027-01-01-executor-mirroir-homeassistant-design.md`):

| Part | Setting |
| --- | --- |
| Names | CoreDNS answers `ha.h0melab.work` and `iphone.h0melab.work` with Traefik's ClusterIP (`infrastructure/coredns/configmap.yaml`). TLS and the HTTP Host keep the original name |
| Egress | `networkpolicy.yaml` allows Traefik's pods on TCP 443, besides public addresses on 443. The policy lets Executor connect to every route Traefik serves. Executor itself lets apps reach only the private origins listed in the next row, and each route keeps its own sign-in |
| App requests | `EXECUTOR_APPS_ALLOW_PRIVATE_ORIGINS` lists the two origins exactly. Without it, Executor refuses an app request to a private address |
| Executor's own MCP import and OAuth | `EXECUTOR_URL_ALLOW_HTTP_ORIGINS` lists `https://iphone.h0melab.work`, because mirroir's app uses Executor's OAuth. Home Assistant's app uses a key, so it needs no entry |
| Percy's path | Percy's Worker reaches Executor through the VPC Service, which skips Cloudflare Access. A connection that holds `homeassistant` or `mirroir` can use them over that path. `percy` holds neither (owner, 2027-01-01) |

To add another private origin, add a CoreDNS rewrite for it and list it in `EXECUTOR_APPS_ALLOW_PRIVATE_ORIGINS`. If Executor itself talks to it, because the app uses OAuth or Executor imports an MCP server from it, list it in `EXECUTOR_URL_ALLOW_HTTP_ORIGINS` too.

## Owner guard

Executor has no setup token: whoever completes setup first owns the instance. Two checks keep an unowned instance off every route:

| Check | What it does | If it fails |
| --- | --- | --- |
| init container `owner-guard` | the pod starts only if `/app/data/.owner-set` exists, or if `ALLOW_NO_OWNER` is `"true"` in `deployment.yaml` | the pod stays in `Init:Error`, and the guard logs `owner guard: no /app/data/.owner-set` |
| sidecar `owner-ready` | the pod is Ready only if `/api/auth/self-host/config` returns `"setup":false` | the pod runs but is never Ready, so the Service has no endpoint |

Git keeps `ALLOW_NO_OWNER: "false"`. If the volume lost its data, do not clear the guard by hand: follow the rebuild below.

## Upgrade

Renovate opens an Executor image PR only after the owner ticks it on the Dependency Dashboard. Read the release notes and the open issues first. If a new image has no `/bin/sh`, the owner guard needs its own small pinned image.

Renovate ignores `executor-apps/`, so pin its `apps` package by hand. The Exa app pins `0.0.1-beta.151`:

| Executor image | `apps` version | An app pinned to `0.0.1-beta.151` |
| --- | --- | --- |
| beta.84 | `0.0.1-beta.151` | deploys and runs |
| beta.92 | `0.0.1-beta.153` | a test app deployed and ran (2026-12-16) |
| beta.94 | `0.0.1-beta.155` in the [release source](https://github.com/UsefulSoftwareCo/executor/blob/executor%402.0.0-beta.94/packages/apps/package.json) | The existing Exa app returned a search result on 2026-12-17. A fresh deployment remains untested. |
| beta.100 | `0.0.1-beta.158` in the [release source](https://github.com/UsefulSoftwareCo/executor/blob/executor%402.0.0-beta.100/packages/apps/package.json) | not checked |
| beta.114 | `0.0.1-beta.165` in the [release source](https://github.com/UsefulSoftwareCo/executor/blob/executor%402.0.0-beta.114/packages/apps/package.json) | a fresh deployment on a throwaway instance returned a search result (2026-12-26) |

`deployment.yaml` holds the running version. The table lists only the versions whose source or behaviour someone checked.

**Pinning the old image is not enough to go back: the old data must come back too.** A new version changes the database when it starts. From beta.84 to beta.92 it removes tables and columns that beta.84 uses (read in source, not run). If there is no copy from before the upgrade, going back is a rebuild.

The upgrade to beta.92 on 2026-12-16 did not use the steps below. The owner merged the Renovate PR (#1794) with the ingress rules in place, about a minute after a copy of the running volume went to the Mac. Claude Code, Codex and Percy kept their sign-ins. Going back to beta.84 from here is a rebuild: clients can have changed the grant state since that copy, and nobody has started Executor from it.

The owner approved a direct upgrade to beta.94 (#1811, `835a23c1`). It and every later upgrade were merged Renovate PRs, and nobody recorded a data copy for any of them. So going back from any of them is a rebuild.

The steps below have not run yet. They copy the data while Executor is stopped, so nothing writes to it during the copy. They change production. Each "merge a PR" step goes through `merge-worktree.sh` and `fr`.

1. Merge a PR that removes the `ingress:` rules from `networkpolicy.yaml`. Wait until `kubectl -n executor get networkpolicy executor-network-policy -o json | jq '.spec.ingress // [] | length'` prints `0`. From now on no client can sign in, refresh or revoke, so the copy in step 3 stays current.
2. Merge a PR that sets `replicas: 0`. Wait until `kubectl -n executor get pods -l app=executor` lists no pod.
3. On the node that holds the PVC, copy its directory. Find the directory with the lookup in STEP 2 of "App volumes (PVCs)" in [`docs/disaster-recovery/README.md`](../../docs/disaster-recovery/README.md). The copy needs root on the node, so the owner runs it.
4. Merge the upgrade PR with `replicas: 1`. Wait until the pod is Ready and the Service's EndpointSlice lists it as ready: `kubectl -n executor get endpointslice -l kubernetes.io/service-name=executor -o json | jq '[.items[].endpoints[] | select(.conditions.ready)] | length'` prints `1`.
5. Check tool calls. Through a port-forward, sign in as the owner and create a personal access token. Send both requests with the header `Origin: https://executor.h0melab.work`: from a `localhost` origin, Executor answers 403 `INVALID_ORIGIN` (design spec, evidence row 23). Call the unscoped `/mcp` endpoint with the token: `search`, then an Exa search. The scoped `mac` URL refuses a token. A token makes no OAuth grant, so no client's grant changes. Delete the token.
6. If step 4 or 5 fails, roll back:
   1. Merge a PR that sets `replicas: 0`. Wait until no `app=executor` pod is left, as in step 2. Flux applies `apps` with `wait: false`, so a finished reconcile does not prove the pod has stopped.
   2. On the node, set the new directory aside and put the copy back.
   3. Merge a PR that pins the old image with `replicas: 1`. Wait until the EndpointSlice check in step 4 prints `1`.
7. Merge a PR that restores the `ingress:` rules.

After step 7, clients change the grant state, so the copy no longer matches it. A rollback after step 7 is a rebuild.

## Rebuild

Use it when the volume is lost or empty, the owner cannot sign in, or a cluster was rebuilt from `main`. On a rebuilt cluster the guard stops the pod, so start at step 1. A rebuild loses every client grant: each client signs in again.

The rollout PRs #1738–#1741 (2026-12-12) ran steps 4–7 once on an empty volume. Steps 1–3 and 8–10 have not run in production. The quarterly drill (`backup-restore-drill` skill) brings up an empty instance with [`drill/README.md`](drill/README.md), which covers steps 4–6, then runs steps 8 and 9 and the bot check of step 10 against it. The drill skips the Mac sign-ins: those clients point at production.

1. Merge a PR that removes the `ingress:` rules from `networkpolicy.yaml`. Wait until the check in Upgrade step 1 prints `0`.
2. Merge a PR that sets `replicas: 0`. Wait until no `app=executor` pod is left. The account-health Job's pods do not count: they keep running every 5 minutes and stay for up to a day.
3. Empty the volume: the owner deletes the old data, or the PVC.
4. Merge a PR that sets `ALLOW_NO_OWNER: "true"` and `replicas: 1`. Wait until the `executor` container is running. The pod stays not Ready until setup: `DeploymentReplicasMismatch` and `PodRunningNotReady` fire after 10 and 15 minutes, and that is expected.
5. Owner setup: follow "Set up the owner" in [`drill/README.md`](drill/README.md) with `--context default` in place of `--context rancher-desktop`, the owner's email and organization name, and a password the owner keeps in 1Password. Then sign in once with `POST /api/auth/sign-in/email` through the port-forward, with the header `Origin: https://executor.h0melab.work`, and check that it returns a session. Write the marker:

   ```sh
   kubectl --context default -n executor exec deploy/executor -c executor -- /bin/sh -c ': > /app/data/.owner-set'
   ```

6. Merge a PR that sets `ALLOW_NO_OWNER: "false"`. Wait until all of these hold:
   - `flux get kustomization apps` shows the merge commit applied and Ready;
   - exactly one `app=executor` pod exists, it is Ready, and its `owner-guard` env reads `false`;
   - the ready endpoint in the EndpointSlice (Upgrade step 4) has `targetRef.uid` equal to that pod's UID.
7. Merge a PR that restores the `ingress:` rules. Sign in to the dashboard from the Mac.
8. Recreate the state in "State to recreate after a rebuild":
   - Deploy the apps from Git and enter the Exa, Context7 and RevenueCat keys and the Home Assistant token ("Deploy an app from Git", step 4). The owner enters the RevenueCat key and the Home Assistant token with a script that reads them from 1Password ("Where things live").
   - The owner signs in the `service` account of agentic-coding-school, superlogical and expo ("Deploy an app from Git", step 4).
   - Make the groups and audiences, and invite the bot accounts (`monitor` included).
   - The Voiceflow key was only in the lost volume: create a new personal key in Voiceflow ("Where things live"), enter it in the `voiceflow` app's account, and delete the old `executor-homelab` key in Voiceflow. In the quarterly drill, production still uses `executor-homelab`: never delete it there. Use a temporary key, as [`drill/README.md`](drill/README.md) says.
9. Recreate each connection, signed in as its account. In the dashboard, a new connection gets a new UUID, so each client's URL changes. To keep the old URL, create the connection through the API with the old UUID as its `id`: `POST /api/organizations/<org>/mcp-connections`, with the account's session cookie (a personal access token gets 401 on beta.124) and the header `Origin: https://executor.h0melab.work`, body `{"id":"<UUID>","name":"<name>","apps":[<one entry per app>]}`, where each entry is `{"app":"<app ID>","runsAs":[{"kind":"app"}],"tools":<tools>}`:

   | Connection | Signed in as | Apps and `<tools>` |
   | --- | --- | --- |
   | `mac` | the owner | `exa`, `voiceflow`, `agentic-coding-school`, `superlogical`, `context7`, `revenuecat`, `expo` and `homeassistant`, each `{"kind":"all"}` |
   | `monitor` | `monitor` | for each app in `scripts/account-health-probes.json`: `{"kind":"selected","names":["<tool>"]}`. A new connection allows every tool, so check the selection before the sign-in in step 11 |
   | `percy` | `PercyBot` | `exa`: `{"kind":"selected","names":["web_search_exa","web_fetch_exa"]}`. `voiceflow`, `agentic-coding-school`, `superlogical` and `context7`: for each, the output of `jq -R -s -c '{"kind":"selected","names":(split("\n") \| map(select(. != "")))}' apps/executor/executor-apps/<app>/percy-tools.txt` |

   The drill on 2026-12-13 created `mac` and `percy` this way, with `exa` only, each with a fresh UUID as its `id`. `check-connection.mjs` passed on the bot's UUID, with Exa only. Nobody has run the eight-app `mac` body or the five-app `percy` body. If the drill finds `percy` granting a tool not in that app's `percy-tools.txt`, remove it and rerun the bot check.
10. Sign each client in again (Add a Mac client). On the sign-in screen, set **Tools** to "All tools" for Claude Code and leave "Legacy" for Codex. The grant keeps that choice. Claude Code's allow list names `<app>_<tool>` tools, which a Legacy grant does not list. From each Mac client, run one call per app:

    | App | Tool | Input |
    | --- | --- | --- |
    | `exa` | `web_search_exa` | any search |
    | `voiceflow` | `vf_workspace_list` | `{}` |
    | `agentic-coding-school` | `list_classes` | `{}` |
    | `superlogical` | `list_changelog` | `{}` |
    | `context7` | `query-docs` | any library |
    | `revenuecat` | `list-projects` | `{}` |
    | `expo` | `simulator_list` | as in `scripts/account-health-probes.json` |
    | `homeassistant` | `llm__GetDateTime` | `{}` |

    Percy needs a new device sign-in. Run the bot check in "Grant a bot", step 3.
11. Account alerts:
    1. If `monitor` got a new connection UUID, put it in the `connection` key of `monitor-push-secret.yaml`.
    2. If Uptime Kuma lost its push monitors, remake them ("Account alerts") and put the new tokens in `monitor-push-secret.yaml`.
    3. Run the re-grant steps in "Account alerts", and merge the new seed with any push Secret change in one PR.
    4. Check that every `executor: <app>` monitor is up after the next run.
