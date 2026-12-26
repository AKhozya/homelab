# Executor phase 2: move the remote MCP servers behind Executor

Date: 2026-12-26. Status: draft for the owner's review. Builds on
[the phase 1 design](2026-12-11-executor-mcp-gateway-design.md) (section 8 lists the servers) and
[`apps/executor/README.md`](../../../apps/executor/README.md), which records the live state.

## Intent

Claude Code and Codex on the Mac, and Percy in Slack, reach every remote MCP server through
Executor instead of connecting to each server directly. One place holds the sign-ins, and the
Mac and Percy see the same servers.

The owner's words (2026-12-26): "the same MCPs and the same permissions, just using Executor
rather than connecting directly". The owner accepted these differences from today:

| Difference | Why |
| --- | --- |
| Percy gets six servers, with a limit per server (Decisions) | Percy has only Exa today |
| Codex also gets Voiceflow, Context7 and Home Assistant | Claude Code and Codex share the `mac` connection |
| Context7 replaces docfork | on 2026-12-26 docfork's local server listed its tools, but a `search_docs` call returned "fetch failed". The server calls `api.docfork.com`, which returned NXDOMAIN at 1.1.1.1 and 8.8.8.8. The owner asked for Context7 or better, and created a Context7 API key (1Password, item `Context7`, category API Credential, field `credential`) |
| Home Assistant works in every Claude Code project, not only homelab | the `mac` connection is not per project |

## Decisions

| Decision | Who, when |
| --- | --- |
| Percy gets the six servers below. Percy keeps its own Executor account (`PercyBot`) and its own connection (`percy`). The apps sign in to each server once, as the owner, and Percy's calls use those sign-ins | owner, 2026-12-26. Percy answers everyone invited to its Slack workspace. The owner accepts that, because only the owner and trusted people are invited |
| Percy may change things on Voiceflow. On Exa it keeps its two tools. On Context7 it gets both tools, which only read. On Home Assistant, agentic-coding-school and superlogical it gets only tools that read | owner, 2026-12-26 (agreed to the author's proposal); Exa's two tools, owner 2026-12-12 |
| The Mac clients keep every tool of every server. Each call gets the check it gets today (section "How calls are checked") | owner, 2026-12-26 |
| Percy's tool limit is a named list per server, not the servers' own read-only labels | author's call (section "Approaches") |

## Goals, non-goals, anti-goals

| Kind | Item |
| --- | --- |
| Goal | Each server in the table "Servers" runs as an Executor app, and the Mac and Percy reach it only through Executor |
| Goal | On the Mac, the old direct registrations are gone: `exa-key`, the Exa plugin, `voiceflow`, `docfork` (replaced by Context7), `homeassistant`, `agentic-coding-school` and `superlogical` in Claude Code, and the last two in Codex |
| Goal | Percy's connection lists exactly the tools the owner approved |
| Non-goal | New limits on the Mac clients. The apps set no Executor approval rule (`always()`): with the Mac's `browser` mode, each would add a browser prompt that the owner does not have today |
| Non-goal | mirroir, Codex `node_repl` and the claude.ai connectors (phase 1 design, section 8) |
| Non-goal | A nightly backup of Executor's volume (the phase 1 decision stands) |
| Anti-goal | A server's sign-in or API key reaching Percy's users in a tool reply |
| Anti-goal | A tool that changes something reaching Percy on a server the owner kept read-only |
| Anti-goal | A Claude Code call to Voiceflow, agentic-coding-school or superlogical skipping the auto-mode check it gets today |

## Servers

Read on 2026-12-26 from `~/.claude.json`, `~/.codex/config.toml` and the endpoints themselves.

| Server | Today | How it signs in | Executor app | Percy |
| --- | --- | --- | --- | --- |
| Exa | Claude Code: `exa-key` (local `npx`) and the Exa plugin. Codex and Percy: Executor already | API key | exists (`executor-apps/exa`) | `web_search_exa` and `web_fetch_exa`, as today |
| Context7 (replaces docfork) | docfork in Claude Code, local `npx -y docfork@latest`, broken (Intent). Context7's hosted server is `https://mcp.context7.com/mcp` | API key, header `CONTEXT7_API_KEY`. On 2026-12-26 a call with the key returned results, and a call with a wrong key returned "Invalid API key" | new, the same pattern as Exa | `resolve-library-id` and `query-docs` (both marked read-only by the server) |
| Voiceflow | Claude Code, `https://mcp.voiceflow.com/mcp` | OAuth. The server asks for `universal.workspace.read universal.workspace.write` | new, `oauth2({ discover })` | every tool listed at the move |
| agentic-coding-school | Claude Code and Codex, `https://www.agenticcoding.school/api/mcp` | OAuth (HTTP 401 with `resource_metadata`) | new, `oauth2({ discover })` | read tools only |
| superlogical | Claude Code and Codex, `https://www.superlogical.com/rex/community-mcp` | OAuth (HTTP 401 with `resource_metadata`) | new, `oauth2({ discover })` | read tools only |
| Home Assistant | Claude Code, homelab project only: local `npx -y ha-mcp` (npm 0.1.6, stdio only) with `HA_MCP_URL` and `HA_MCP_TOKEN` | HA long-lived token | new, last (section "Home Assistant") | read tools only |

Each new app uses an app-level account, so one sign-in serves the owner and Percy.

**Each new app starts with an empty audience.** If the app passes the gate in "Order" (before an app joins the `mac` connection), add `owners`. `bots` joins an app's audience only after both of these:

1. The owner approves Percy's tool list for that app.
2. The owner accepts, for that app, the risk in the README's 1 MiB rule. Executor masks a
   sign-in in replies up to 1 MiB only (phase 1, evidence row 14). A third-party server cannot
   be made to send a large reply on purpose, so no test can show an app is safe. The owner
   accepted this risk for Exa on 2026-12-11. If the owner declines for an app, that app stays
   off Percy.

## Approaches

How the author limits Percy to read tools on Home Assistant, agentic-coding-school and superlogical.

| Approach | Trade-off |
| --- | --- |
| **Named list (chosen).** The author lists each server's tools and marks each as read or change. The owner approves the list. Percy's connection selects **Specific tools** with only the approved tools. Percy's Exa access works this way today | A tool the server adds later never reaches Percy until a PR adds it. Each server needs one manual pass over its tools |
| Trust each server's `readOnlyHint` (the connection's read-only scope) | Least work. If a server marks a changing tool read-only, now or later, Percy gets it unreviewed |
| Mark every tool in the app code (`mcpRouter`'s `kinds` map), and add a scheduled check that fails when a server offers an unlisted tool | A full record and an alert on new tools. It needs code per server and a check to run and maintain |

**How the author marks a tool as read.** The author reads each tool's description and every
input field. A tool counts as read only if no input can make it create, change, delete or send
anything. A general-purpose tool that can write, such as one that runs a query or a command,
counts as change.

**What a named list does not catch.** A server can keep a tool's name and later give it a
field that writes. Percy would keep that tool. The author re-reads the tools on Percy's lists
for those three servers and Context7 at each quarterly rebuild drill. Between drills the risk stays open,
and the owner decides whether to accept it (Open decisions).

On Voiceflow, Percy's connection also uses a named list, of every tool at the move. On Context7 it names `resolve-library-id` and `query-docs`. The reason is the same: a new tool reaches Percy only through a PR.

## How calls are checked

Read on 2026-12-26.

| Client | Today | Through Executor |
| --- | --- | --- |
| Claude Code | `~/.claude/settings.json` allows `mcp__docfork__*`, `mcp__homeassistant__*` and `mcp__executor__*` with no check. Auto mode's checker (`defaultMode: auto`) checks calls to Voiceflow, agentic-coding-school, superlogical, `exa-key` and the Exa plugin | the rules in the next table |
| Codex | no per-server rule. Its auto-reviewer (`approvals_reviewer = "auto_review"`) decides each approval Codex asks for. Which MCP calls ask is Codex's own choice | unchanged. Spike S6 records which Executor calls ask, so the owner can compare them with today |
| Percy | `--dangerously-skip-permissions`, grant mode `automatic`: no check | unchanged. The tool list is the only limit |

**Claude Code needs per-app tool names to keep its checks.** With today's URL, every call
goes through the generic `call` and `execute` tools. A rule cannot tell an Exa call from a
Voiceflow call, and `mcp__executor__*` lets both through unchecked. With `tool_mode=optimized`
in the `mac` URL, Executor also lists one tool per app (README, "Add a Mac client"). The rules
become:

| Rule in `~/.claude/settings.json` | Tools |
| --- | --- |
| allow | the per-app tools of `context7` (in place of docfork, allowed today) and `homeassistant`, and any helper tool that spike S2 shows cannot run a tool of another app |
| no rule, so auto mode checks | `call`, `execute`, `resume`, any helper that can run a tool, and the per-app tools of the other apps, Exa included |

`mcp__executor__*` leaves the allow list. Exa stays checked, as `exa-key` and the plugin are today: the `mac` connection has every Exa tool, including `agent_run`, which is billed per run.

If spike S2 fails, the fallback is no allow rule for any Executor tool, so Claude Code checks every Executor call, Context7 and Home Assistant included. That is stricter than today, and the owner accepted it. S2 also tests the fallback. If neither the rules nor the fallback pass, the Mac keeps its direct registrations.

## Home Assistant

Executor reaches only remote servers (upstream #2605: no stdio). Two options:

| Option | Trade-off |
| --- | --- |
| **A small pod runs `ha-mcp` behind a stdio-to-HTTP bridge (recommended)** | The same tools as today. A new workload: a pinned image, the HA token in SOPS, its own NetworkPolicy |
| HA's own MCP Server integration (`/api/mcp`, off today: HTTP 404) | No new workload. A different and smaller tool set (Assist), so not "the same MCPs" |

Either way, Executor fetches a private address, so the Deployment sets
`EXECUTOR_APPS_ALLOW_PRIVATE_FETCH=true`. That lets every app reach private addresses. These
rules limit what it opens:

| Rule | Reason |
| --- | --- |
| If the owner chooses the bridge, it refuses any request without a bearer token. Only the HA app's account holds that token, in Executor's secret store | every app runs in the same Executor pod, so a NetworkPolicy cannot tell the HA app from another app |
| Executor's egress allows, inside the cluster, only DNS (the shared DNS component) and the listening port of the chosen endpoint | `.claude/review-invariants.md`: each side of a connection needs its own rule |
| If the owner chooses the bridge: the bridge's NetworkPolicy allows ingress from Executor only, and egress only to HA on 8123 and to DNS. HA's NetworkPolicy adds ingress from the bridge on 8123 | the same |
| If the owner chooses HA's own integration: HA's NetworkPolicy adds ingress from Executor on 8123 | the same |
| Executor's public HTTPS egress (`networkpolicy.yaml`, today `0.0.0.0/0` except the three RFC1918 ranges, which already hold the cluster's pod and Service ranges) also excludes link-local `169.254.0.0/16` and `100.64.0.0/10` | private fetch would otherwise reach those over 443 |
| Executor listens on `127.0.0.1:4400` inside its own pod. A NetworkPolicy does not cover traffic inside the pod, so only spike S7 can show whether an app can call Executor's own API there | an app that reaches it could act on Executor itself |
| If spike S7 fails, private fetch stays off and Home Assistant stays on the Mac | |

## Order

Each step is one PR plus the dashboard changes it needs.

1. Spikes S1–S6 on a throwaway Executor at the live version (beta.114 on 2026-12-26). Spike S7 runs before step 6.
2. Claude Code's per-app rules (spike S2). Then remove the Mac's direct Exa registrations.
3. Voiceflow.
4. agentic-coding-school and superlogical, the same pattern for both.
5. Context7, in place of docfork. Then remove the Mac's docfork registration.
6. Home Assistant, after the owner decides the option and the token (Open decisions).

**Before an app joins the `mac` connection**, spike S2 (the rules or the fallback) must pass. For agentic-coding-school and superlogical, which Codex uses directly today, the S6 comparison on both routes must match, or the owner must accept the difference. For Voiceflow, Context7 and Home Assistant, which are new to Codex, S6 records whether Codex asks for approval through Executor, and the owner accepts that before the app joins. Until the gate passes, the app's audience stays empty, so no connection can reach it. If a check fails after the app has joined, remove it from `mac` and keep the direct registration.

**Before a step removes a registration**, compare the tool list the old registration shows with the list the Executor app shows. For Codex's registrations, also make the same harmless call through both routes and compare whether Codex asks for approval. If a tool is missing or differs, or Codex asks on one route and not the other, keep the old registration until the owner accepts the difference. Skip the tool comparison for docfork, because Context7 replaces it.

**If the Executor image or the pinned `apps` package changes**, run spikes S1, S2, S3 and S5 again before the next step. The owner merges Executor upgrades as they come.

## Spikes

Each spike runs on a throwaway Executor, never the live one. A spike that fails for an
unrelated reason, such as an upstream sign-in error or a wrong input, proves nothing: fix the
cause and run it again.

| # | Question | Passes only if |
| --- | --- | --- |
| S1 | Do the `apps` package and the Exa app (pinned `0.0.1-beta.151`) still deploy and run on the live version? | the deploy works and an Exa search returns a result. If not, pin the `apps` version that the live image ships, then run S1 again |
| S2 | With `tool_mode=optimized` on a connection URL, which tools does Claude Code list, and which of them can run another app's tool? Use two harmless test apps, A (allowed) and B (not allowed), and the rules from "How calls are checked" | A's own per-app tool runs A, and refuses a request for B without reaching B. A call to B through its per-app tool, through `call`, through `execute` (also mixed with a call to A), and through `resume` each reaches auto mode's checker. Each helper tool on the allow list cannot run B. The app records which calls actually reached B |
| S3 | Does `oauth2({ discover })` with an app-level account sign in to Voiceflow, agentic-coding-school and superlogical? | for each server, the owner and a `bots` member each make one read call that succeeds |
| S4 | Does the Context7 app, with the key in an app-level account, return results through Executor? | a `query-docs` call through the `mac` connection and through a `bots` member returns documentation |
| S5 | Does a connection with **Specific tools** hold on an OAuth app? | a known tool with a valid input succeeds on a connection that allows it. The same call, on a connection that leaves it out, returns `GrantForbidden` (phase 1, evidence rows 1 and 13), and the app records no upstream call. `search` on the limited connection lists exactly the selected tools, on every page |
| S6 | Which Executor calls make Codex ask for approval, compared with the direct route? | recorded for a per-app tool, `call` and `execute`, next to the same call on the direct registration where Codex has one (agentic-coding-school, superlogical). For apps new to Codex, record whether each Executor call prompts for approval. Any difference goes to the owner (section "Order") |
| S7 | With private fetch on and the proposed NetworkPolicies, what can an app other than the HA app reach? Run it before step 6 | the HA app makes an authenticated read. The chosen endpoint (the bridge, or HA's own integration) refuses a missing and a wrong credential. Another test app cannot reach `127.0.0.1:4400`, `169.254.169.254`, or any private address outside the allowed one |

## Readers whose meaning changes

| Reader | Today | After |
| --- | --- | --- |
| `~/.claude/CLAUDE.md`, "Web search and tools": use `mcp__exa-key__*`, then `mcp__plugin_exa_exa__*` | names two servers this design removes from the Mac | names Executor's Exa tool first, then the Exa plugin for sessions without Executor (the claude-telegram pod) |
| `~/.claude/CLAUDE.md`, "Personal": the 1Password items in use | lists `playwright-mcp` and `Exa API` | also lists `Context7` (API Credential, field `credential`). The vault also holds a Login item named `Context7`, so read the key by the item's ID or rename one of them |
| `~/.claude/reference/tools.md`, the Exa server rows | lists `exa-key`, the plugin, and the key in `~/.claude.json` | lists Executor's Exa. The key note goes once `exa-key` is gone |
| The claude-telegram pod, which applies the same dotfiles and cannot reach Executor | gets the Exa plugin from `private_settings.json.tmpl`, and agentic-coding-school and superlogical from the Codex config, outside its `darwin` block | keeps all three: each removal sits inside a `{{ if eq .chezmoi.os "darwin" }}` block (author's call) |
| `apps/executor/README.md`, "Apps and audiences" and "Connections" | Exa only | every new app, its audience and Percy's tool list |
| `apps/executor/README.md`, "Approval modes": "A bot's connection lists only tools with no approval rule, and nothing destructive" | Percy changes nothing | Percy may change things on Voiceflow (owner, 2026-12-26). The rule's text changes to match |
| `apps/executor/README.md`, the 1 MiB rule | checked for Exa | the owner's per-app decision (section "Servers") |
| `apps/executor/README.md`, "Add a Mac client" | the URL has no `tool_mode` | if spike S2 passes, the URL has `tool_mode=optimized`. A rebuild restores that URL |
| `apps/executor/README.md`, "Rebuild" | recreates Exa and Percy's two Exa tools | recreates every app, each upstream sign-in, both connections' tool lists and the Mac URL |
| `apps/executor/README.md`, "Grant a bot", step 3, and `apps/executor/scripts/check-connection.mjs` | the script calls every allowed tool, then checks that one denied tool fails | the script checks Percy's whole tool list against the approved list without calling it, calls only tools the author names as safe to run, and checks denied tools. It must never call a tool that changes something |
| `apps/executor/scripts/lib.mjs`, the `search` parser | reads one page | reads every page, or fails if a reply has more |

## Open decisions

| Decision | Recommendation | Needed before |
| --- | --- | --- |
| For each new app: accept the 1 MiB risk, as for Exa, or keep the app off Percy | accept for Voiceflow, agentic-coding-school and superlogical. A reply leaks the sign-in only if the server copies it into the reply, and nothing shows that any of them does. No test can rule it out | that app joins `bots` |
| Accept that a read-only tool on Percy's list can gain a write field between two quarterly re-reads | accept. Percy's users are trusted, and removing the tool from the list stops it at once | the first read-only server joins `bots` |
| Home Assistant: the bridge or HA's own MCP integration | the bridge, for the same tools. If the owner picks HA's own integration, the owner also accepts the tools it lacks; otherwise the Mac keeps its `ha-mcp` registration | step 6 |
| Add DeepWiki (`https://mcp.deepwiki.com/mcp`: three read tools about public GitHub repos, no key) next to Context7 | add it, for questions about how a public repo works inside | step 5 |
| Home Assistant's token: reuse the Mac's `HA_MCP_TOKEN` or a new one | a new long-lived token from an HA user made for this. HA cannot limit a non-admin user to some devices, so the main gain is that the token can be revoked without touching the Mac's | step 6 |

## Left to the builder

- The tool lists per server, for the owner's approval before each Percy change.
- The names of the new apps and the bridge pod, and the bridge image.
- The plan's task split and checks.
