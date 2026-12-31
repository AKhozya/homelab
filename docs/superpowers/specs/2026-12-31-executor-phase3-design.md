# Executor phase 3: every shared MCP server behind Executor

Date: 2026-12-31. Status: draft for the owner's approval. Builds on
[the phase 2 design](2026-12-26-executor-phase2-design.md),
[the account alerts design](2026-12-27-executor-account-alerts-design.md) and
[`apps/executor/README.md`](../../../apps/executor/README.md), which records the live state.

## Intent

Every MCP server that more than one machine or agent can use moves into Executor. Any AI client
then gets the same tools from one place: Claude Code and Codex today, other clients such as
Gemini later.

The owner is moving work to T3 Code and plans worker hosts beside the Mac. The Mac will do iOS
work only, so only tools that must run on the Mac stay there. The worker hosts are a later design.

T3 Code needs no change. It starts each agent with that agent's own settings, so an agent that
reaches Executor in a terminal reaches it in T3 Code too (T3 Code docs, `docs/user/tools.md`,
read 2026-12-31).

## Decisions

| Decision | Who, when |
| --- | --- |
| Move every server where a move makes sense (table "Servers") | owner, 2026-12-31: "everything that makes sense" |
| Percy gets the new servers. Percy's connection lists named tools per app, as in phase 2 | owner, 2026-12-31: "percy should have"; the named-list method is the phase 2 decision |
| The owner approves each Percy tool after reading its scope (section "Percy's lists"). A tool stays off Percy until then | author's call, from the phase 2 rule |
| The owner controls what each agent may do in Executor, through each connection's list of apps and tools | owner, 2026-12-31: "we should control what agents can and can't do in executor" |
| No app sets an approval rule, so Executor itself asks nobody before a call. Whether Codex asks on its own is spike N6; Claude Code's checks are spike S2 | owner, 2026-12-31, same answer |
| Claude Code on the Mac stops loading the claude.ai connectors that duplicate a moved server | owner, 2026-12-31: "I'd have universal ones so any ai can use those (claude, codex, in future gemini, etc)" |
| Those connectors stay in the owner's claude.ai account, for claude.ai on the web and the phone | author's call |
| The builder switches Executor back on for the Optivide project in Claude Code. The cause of the switch-off is unknown. If it turns off again, the builder looks for the cause | owner, 2026-12-31: "not sure - seems like a bug" |
| RevenueCat, Expo and koji reach every project on the Mac, not only Optivide | owner, 2026-12-31: "universal ones" |
| koji moves too, though it is switched off in Optivide today. Optivide's `disabledMcpServers` list also held Executor, which the owner thinks is a mistake. The owner may drop koji | author's call |
| One Executor app for all Google services, with one sign-in | author's call: one Google client and one consent cover every Google MCP server |
| Each future worker host gets its own connection, so the owner can revoke one host alone | author's call |
| Phase 2's D3c covers the new servers: Claude Code and Codex lose them while Executor is down, and the alerts report it. The Mac stays on the home network. claude.ai on the web and the phone keeps its own connectors | author's reading of D3c and of the owner's "Mac is always at home"; for the owner to confirm |
| The builder records Codex's approval behaviour on each new app (spike N6). The owner accepts it before the app joins `mac`. Claude Code and Codex share `mac`, so an app joins both or neither | phase 2 rule |
| The account alerts get one probe per new app. With one Google app and one Slack workspace that makes ten probes, and `activeDeadlineSeconds` goes from 600 to 850 (section "Alerts") | author's proposal, an amendment to the approved alert design; for the owner to approve |
| For each new app and each of the audiences `bots` and `monitors`, the owner accepts the README's 1 MiB rule before that audience joins (section "Audiences") | phase 2 rule |
| Which Slack workspace the Slack app serves, and whether it is the one Percy answers in. An app-level account covers one workspace, so a second workspace needs a second app | pending, owner. Phase 3 covers one workspace: a second Slack app needs another timing review of the alerts |

## Goals, non-goals, anti-goals

| Kind | Item |
| --- | --- |
| Goal | Each server in "Servers" runs as an Executor app on the `mac` connection with all tools. Claude Code and Codex on the Mac call it through Executor |
| Goal | The Mac's direct routes to those servers are gone: Optivide's `revenuecat` and `koji` registrations, the Expo plugin's MCP server, and the claude.ai connectors Slack, Gmail, Google Calendar and Google Drive in Claude Code |
| Goal | Executor works in the Optivide project again |
| Goal | Each new app has an hourly probe in the account alerts |
| Goal | Percy's connection lists exactly the tools the owner approved |
| Non-goal | The worker hosts and how they run (VM or image) |
| Non-goal | Approval prompts (Decisions) |
| Anti-goal | A server's sign-in, client secret or key reaching a tool reply. The 1 MiB rule is a residual risk the owner accepts per app and audience, not a guarantee |
| Anti-goal | A tool reaching Percy that the owner did not approve with its scope |
| Anti-goal | Losing a tool the Mac has today without the owner knowing |

These stay where they are:

| Server | Why it stays |
| --- | --- |
| mirroir | drives the iPhone from the Mac. Executor apps cannot start local processes (Executor docs, "Services and API imports") |
| Playwright | starts a local browser; same reason |
| Home Assistant | phase 2 decision |
| claude.ai Claude Docs, and the servers of Claude Code's built-in plugins (Claude Platform docs, easel) | Claude-only; no other client can use them |

On 2026-12-31 a new `claude mcp list` showed no other direct server. `docfork`, `exa-key` and
`superlogical` appear only in sessions started before phase 2 removed them.

## Servers

Read on 2026-12-31 from `~/.claude.json`, `claude mcp list`, `codex mcp list` and each server's
OAuth metadata.

| Server | Today | How Executor signs in | Owner's part |
| --- | --- | --- | --- |
| RevenueCat, `https://mcp.revenuecat.ai/mcp` | Claude Code, Optivide project | OAuth. The server's metadata lists a registration endpoint, so Executor can try to register itself. Spike N1 checks that the server accepts Executor's callback: Voiceflow refused it in phase 2 | sign in once |
| Expo, `https://mcp.expo.dev/mcp` | the Claude Code Expo plugin | OAuth with a registration endpoint | sign in once |
| koji, `https://www.koji.so/api/mcp/mcp` | Claude Code, Optivide project, switched off there | OAuth with a registration endpoint | sign in once |
| Slack, `https://mcp.slack.com/mcp` | claude.ai connector in Claude Code | OAuth. Slack's metadata lists no registration endpoint. Slack serves its MCP server only to an internal or published Slack app with the MCP feature on, the callback as a redirect URL, and the user scopes for the tools (Slack docs, "Connect the Slack MCP server to agent harnesses"). Executor's docs name Slack among the services that need the user's own client | create the app, enter its client ID and secret on Executor's connect page, sign in |
| Google: Gmail, Calendar, Drive, Docs, Sheets, Slides, Tasks (hosts `*mcp.googleapis.com`) | claude.ai connectors for Gmail, Calendar and Drive in Claude Code | OAuth with the owner's own client: Executor's docs name Google among the services that need one. Google's "personal mode" creates a client that works only for the owner's account and needs no app verification (Google docs, "Configure the Google Workspace MCP servers", 2026-12-18) | create the client with Executor's callback, enter its ID and secret, sign in |

Executor's callback is `https://executor.h0melab.work/api/oauth/callback`. Executor saves a
client the owner enters and reuses it (Executor docs, "Services and API imports"). The owner also
keeps each client ID and secret in 1Password, because a rebuild loses Executor's volume.

Google Chat needs a Workspace account, and People has no use yet, so both stay out. If N2
passes, adding one later is one more URL in the Google app.

## Audiences

Each new app starts with an empty audience. Each audience joins on its own condition:

| Audience | Joins when |
| --- | --- |
| `owners` | the builder has deployed the app and the owner is ready to sign in. It reaches only the check connection until the gate in "Order" passes |
| `bots` | the owner approves Percy's list for the app (section "Percy's lists") and accepts the 1 MiB rule for the app and `bots` |
| `monitors` | the owner accepts the 1 MiB rule for the app and `monitors`, and the probe is ready (section "Alerts") |

**The 1 MiB rule.** Executor masks a sign-in in replies up to 1 MiB only (README, "Apps and
audiences"). No test can show that an upstream server never sends a larger reply that carries the
credential, so the owner accepts the risk per app and audience, as for the phase 2 apps. If a
reply ever carries a credential, the builder removes that audience, the owner revokes the
credential at the service (and the client secret, for Slack and Google), and the owner signs the
account in again.

## Percy's lists

Percy answers everyone invited to its Slack workspace and calls tools as the owner, with no
approval step (phase 2 design, Decisions). A named list limits which operations run, but a tool
can still reach the owner's whole account. A Gmail search, for example, lets any member read the
owner's mail.

For each tool the builder proposes to Percy, the proposal states:

| Field | Example |
| --- | --- |
| who can call it | anyone invited to Percy's Slack |
| whose data it reaches | the owner's Gmail |
| how far it reaches | every message the owner's account can read |
| whether it changes anything, and as whom | sends mail as the owner |

The owner approves or rejects each tool on these facts. A revoked tool stops further calls, but
nothing recalls what Percy already showed.

## Alerts

The Job runs its probes one after another. Its worst case is 120 s plus 70 s per app (README,
"Account alerts"). Ten probes give 820 s, so `activeDeadlineSeconds` goes to 850. The CronJob may
start up to 900 s late (`startingDeadlineSeconds`), so a healthy monitor can wait 3600 + 900 +
850 = 5350 s between pushes. That fits inside the 5400 s heartbeat with 50 s to spare. The
README's detection bound becomes 89 min 10 s before the 5-minute alert delay.

If N2 fails and Google splits into seven apps, sixteen probes take 1240 s, and serial probes no
longer fit. The builder then stops before any split Google app joins an audience, and brings the
owner an alert change that probes every Google app, for example probes that run at the same time.
Every Google grant needs a probe, because N3 reads its result from the probes.

Each probe calls one read tool that changes nothing.

## Approaches

| Approach | Trade-off |
| --- | --- |
| **Executor app per server (chosen)**, written like the phase 2 apps (`mcpRouter` plus `oauth2`) and deployed from Git | every app's code, its sign-in settings (endpoints and scopes) and Percy's list are in Git. After a rebuild the owner enters the client IDs and secrets from 1Password and signs in again. Slack and Google need their sign-in endpoints and scopes written out |
| Import each server from the dashboard | no code, but nothing in Git: a rebuild depends on memory. Phase 2 chose Git for that reason |
| Keep the claude.ai connectors and move only the rest | no Slack or Google setup, but Codex and later clients never get Slack or Google. The owner wants every client to have both |

## Readers whose meaning changes

| Reader | Today | After |
| --- | --- | --- |
| dotfiles `dot_claude/private_settings.json.tmpl`, the darwin `deniedMcpServers` | blocks the Exa plugin's server | also blocks `https://mcp.expo.dev/*`, then the claude.ai connectors, in the order of "Connector stages". The Expo plugin keeps its skills; none names an Expo MCP tool (checked 2026-12-31). The claude-telegram pod cannot reach Executor, so the denies stay inside the darwin block |
| dotfiles `tests/bash-migration/test-settings.sh` | expects a darwin deny list with only the Exa entry | expects the new list |
| `~/.claude.json`, Optivide project | `revenuecat` and `koji` registrations; `executor` in `disabledMcpServers` | no `revenuecat` or `koji`; Executor on |
| Optivide's allow rule `mcp__koji__koji_publish_study` | lets that tool run unchecked | matches nothing. Auto mode checks the Executor tool unless the owner asks to allow it |
| `apps/executor/README.md`: "Apps and audiences", "Connections", "Rebuild" | five apps | the new apps, their audiences, Percy's lists, and the rebuild steps for the Slack and Google clients from 1Password |
| `apps/executor/README.md`, "Grant a bot", step 3: the `--allow`, `--call` and `--input` lists, and Percy's tool table | five apps | each new app's approved list, one safe call and its input. Without them the exact-list check fails on a correctly extended `percy` |
| `apps/executor/scripts/account-health-probes.json` and the test that pins it (`scripts/account-health.test.mjs`) | five probes | one probe per new app, in the same PR as the test change |
| `apps/executor/monitor-push-secret.yaml` and the Uptime Kuma push monitors | five | one push token and one `executor: <app>` monitor per new app ("Add an app to the monitored set") |
| `apps/executor/account-health-cronjob.yaml`: `activeDeadlineSeconds` and its comment; the README's "six apps fit" and the 85-minute bound | 600 s, six apps, 85 min | 850 s, ten apps, 89 min 10 s |
| Percy's tool lists, `executor-apps/<app>/percy-tools.txt` | five apps | one per new app |
| `docs/HOMELAB_ANALYSIS.md`, `docs/HOMELAB_HISTORY.md`, `docs/subsystems/apps.md` | five servers | the new servers |
| claude.ai on the web and the phone | has the connectors | unchanged |

## Order

1. Rerun phase 2's spikes S1, S2, S3 and S5 on a throwaway at the image tag in `apps/executor/deployment.yaml` (beta.123 on 2026-12-31; phase 2 ran on beta.114). Phase 2 requires the rerun, and requires it again if the image or the pinned `apps` package changes before the next step.
2. RevenueCat, Expo and koji, one PR.
3. Google, after the owner creates the client. One PR.
4. Slack, after the owner creates the app. One PR.
5. Percy: per app, the builder proposes the list, the owner approves, `bots` joins.
6. Probes and docs.

Steps 2–4 each take these gates in order:

1. Deploy the app with an empty audience.
2. Add `owners`, and add the app to a check connection: a connection of the owner's that has only the new apps. It is not `mac`.
3. The owner signs in the app's account through the live callback.
4. Spikes N1, N2 or N4, and N6, run through the check connection. For N6, a Codex client with its own `CODEX_HOME` points at the check connection. The builder copies the Mac's approval settings (`approvals_reviewer`, the approval and sandbox settings) into its `config.toml`. The builder then signs that client in to Executor with no tool mode, as the Mac's Codex is. The builder records those settings with the result. If the Mac's settings change before the app joins `mac`, N6 runs again.
5. The owner accepts N6's result.
6. Add the app to `mac`. Check one read call from Claude Code and one from Codex.
7. Compare the direct route's tool list with the app's list (rule below), then remove the direct route.

For Google, step 7 waits until N3 passes or the owner accepts weekly sign-ins ("N3" below). The
tool comparison and N5 run in both cases. An N3 failure follows "N3", not the rule in the next
paragraph.

If a check fails after the app joined `mac`, remove it from `mac` and keep the direct route
(phase 2 rule).

**Before a direct route goes**, compare its tool list with the Executor app's list. If the
direct route is active, also make one harmless call through both routes from each client that has
it. If the owner has switched the route off (koji in Optivide), compare the lists only: the
builder does not switch it on to test it. If a tool is missing or differs (another description or input schema), keep the direct route until the
owner accepts the difference.

The builder switches Executor back on in Optivide at the start of step 2, not after the
comparison.

## Spikes

| # | Question | Passes only if | Status |
| --- | --- | --- | --- |
| S1, S2, S3, S5 | Do phase 2's results hold on the deployed image? | each passes as phase 2 defines it, on a throwaway | ⚠️ not run |
| N1 | Do RevenueCat, Expo and koji accept Executor's live callback at client registration? And does adding `owners` leave `mac` unchanged until the builder adds the app? | the owner's sign-in completes, a read call through the check connection returns data, and `mac`'s app list is unchanged | ⚠️ not run. All three list a registration endpoint (✅ 2026-12-31) |
| N2 | Can one Executor app join the tools of several Google MCP servers under one `oauth2` account with the owner's client? | one read call to each of the seven Google services returns data through the check connection. If any fails, the builder fixes the shared app or takes the split fallback before any audience but `owners` joins | ⚠️ not run |
| N3 | Does a Google personal-mode grant keep refreshing past 7 days? Google's testing mode stops refresh tokens after 7 days, and the docs do not say whether personal mode does | see "N3" below | ⚠️ not run |
| N4 | Does Executor's `oauth2` work with Slack's user-token endpoints (`/oauth/v2_user/authorize`, `oauth.v2.user.access`) and its user scopes? | a Slack read call returns data through the check connection | ⚠️ not run |
| N5 | Does each `deniedMcpServers` entry with `serverUrl` block exactly its server and keep the settings file loading? | runs before each deny change ships. `claude mcp list` shows the expected servers ("Connector stages"). For the Expo deny, the Expo plugin's MCP server is gone and the plugin's skills are still listed. If not, the builder restores the previous settings and keeps the direct route | ⚠️ not run. Claude Code docs say the denylist covers connectors (🟡) |
| N6 | Which calls to the new apps make Codex ask for approval? | recorded per app for the owner, as phase 2's S6 | ⚠️ not run |

If N2 fails, each Google service becomes its own app with the same client, and "Alerts" applies.
If N4 fails, Slack stays a claude.ai connector, and Codex goes without Slack until Executor
supports it.

**Connector stages.** The builder adds each deny entry only after its server passes the gates in
"Order", and runs N5 before each change ships. The Slack and Google entries go in whichever order their
servers pass, or not at all.

| Deny entry | Added after | Server it blocks |
| --- | --- | --- |
| Exa plugin (today) | phase 2 | `https://mcp.exa.ai/*` |
| Expo plugin | step 2 passes | `https://mcp.expo.dev/*` |
| Slack connector | step 4 passes, N4 included | claude.ai Slack |
| Google connectors | N3 passes, or the owner accepts weekly sign-ins | claude.ai Gmail, Google Calendar, Google Drive |

After each deny, `claude mcp list` must show every claude.ai connector except the ones denied so
far, plus Claude Docs, and none of the denied servers.

**N3.** While N3 runs, Google is on `mac`, so Codex has it, and Claude Code has both routes. Slack
and the other steps do not wait. The builder records when the owner signed in each Google grant
(one, or one per app if Google split).

A Google access token lasts one hour (Google's OAuth documentation), so a successful call more than
7 days and 2 hours after the sign-in used a token that Executor refreshed after day 7. The
probes make such calls every hour. For each grant, read the outcome from this table:

Take the first row that fits:

| If | Then |
| --- | --- |
| a call through the grant gets an upstream sign-in error after day 7 | N3 fails for that grant |
| the owner signed the grant in again | the 7 days start again from that sign-in |
| a call through the grant succeeded more than 7 days and 2 hours after its sign-in. A probe logged `up` in the Job log counts, even if its push failed: the missing push is a separate monitoring fault | N3 passes for that grant |
| none of the above, for example because runs were missed | N3 is inconclusive. The builder restores the monitoring, or makes one read call through the grant, and the connectors stay |

N3 passes when it passes for every grant.

If N3 fails, Claude Code keeps or gets back the Google connectors, and the owner picks one:

| Choice | Google app | Claude Code connectors |
| --- | --- | --- |
| sign in again every week | stays on `mac`, `bots` and `monitors`; the probe goes down when the week runs out and alerts | denied, as after a pass |
| Google only through claude.ai | removed from `mac`, `bots` and `monitors`; its probes and push monitors removed; the owner deletes its grant | kept. Codex goes without Google |
| publish the client | stays as it is; N3 runs again with the published client. Whether publishing needs Google's review for these scopes is unverified | kept until the new N3 passes |

## Left to the builder

- App names, and Percy's proposed lists for the owner.
- The probe tool per app.
- The name of the check connection.
- The plan's task split and checks.
