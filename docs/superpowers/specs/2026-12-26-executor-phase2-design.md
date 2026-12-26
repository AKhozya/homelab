# Executor phase 2: move the remote MCP servers behind Executor

Date: 2026-12-26. Status: draft for the owner's review. Builds on
[the phase 1 design](2026-12-11-executor-mcp-gateway-design.md) (section 8 lists the servers) and
[`apps/executor/README.md`](../../../apps/executor/README.md), which records the live state.

## Intent

Claude Code and Codex on the Mac, and Percy in Slack, reach every remote MCP server through
Executor instead of connecting to each server directly. One place holds the sign-ins, and the
Mac and Percy see the same servers.

**For now, nothing changes in what each client may do.** The owner's words (2026-12-26): "the
same MCPs and the same permissions, just using Executor rather than connecting directly". The
one exception is Percy, which the owner limits per server (Decisions, below).

## Decisions

| Decision | Who, when |
| --- | --- |
| Percy gets all six servers below, signed in as the owner | owner, 2026-12-26. Percy answers everyone invited to its Slack workspace; the owner accepts that, because only the owner and trusted people are invited |
| Percy may change things on Exa, docfork and Voiceflow; it gets only tools that read on Home Assistant, agentic-coding-school and superlogical | owner, 2026-12-26 (agreed to the author's proposal) |
| The Mac clients keep every tool of every server, and each call is checked as it is today (table "How calls are checked") | owner, 2026-12-26 |
| Claude Code and Codex share the `mac` connection, so Codex also gains Voiceflow, docfork and Home Assistant, and Home Assistant works in every project, not only homelab | owner, 2026-12-26 (agreed) |
| Percy's tool limit is a named list per server, not the servers' own read-only labels | author's call (Approaches) |

## Goals, non-goals, anti-goals

| Kind | Item |
| --- | --- |
| Goal | Each server in the table "Servers" runs as an Executor app, and the Mac and Percy reach it only through Executor |
| Goal | The old direct registrations are removed: `exa-key`, the Exa plugin, `voiceflow`, `docfork`, `homeassistant`, `agentic-coding-school` and `superlogical` in Claude Code, and the last two in Codex |
| Goal | Percy's connection lists exactly the tools in the Decisions table |
| Non-goal | New limits on the Mac clients. Executor approval rules (`always()`) stay unused: with the Mac's `browser` mode each would add a browser prompt that the owner does not have today |
| Non-goal | mirroir, Codex `node_repl` and the claude.ai connectors (phase 1 design, section 8) |
| Non-goal | A nightly backup of Executor's volume (phase 1 decision stands) |
| Anti-goal | A server's sign-in or API key reaching Percy's users in a tool reply |
| Anti-goal | A tool that changes something reaching Percy on a server the owner kept read-only, now or after the server adds tools |
| Anti-goal | A Claude Code call to Voiceflow, agentic-coding-school or superlogical skipping the auto-mode check it gets today |

## Servers

Read on 2026-12-26 from `~/.claude.json`, `~/.codex/config.toml` and the endpoints themselves.

| Server | Today | How it signs in | Executor app | Percy |
| --- | --- | --- | --- | --- |
| Exa | Claude: `exa-key` (local `npx`) and the Exa plugin. Codex and Percy: Executor already | API key | exists (`executor-apps/exa`) | `web_search_exa` and `web_fetch_exa`, as today (owner, 2026-12-12) |
| docfork | Claude, local `npx -y docfork@latest` | unknown: the hosted `https://mcp.docfork.com/mcp` answers 401; the local server failed to connect on 2026-12-23 | new, if a hosted endpoint works (spike S4) | all tools |
| Voiceflow | Claude, `https://mcp.voiceflow.com/mcp` | OAuth; the server asks for `universal.workspace.read universal.workspace.write` | new, `oauth2({ discover })` | all tools |
| agentic-coding-school | Claude and Codex, `https://www.agenticcoding.school/api/mcp` | OAuth (401 with `resource_metadata`) | new, `oauth2({ discover })` | read tools only |
| superlogical | Claude and Codex, `https://www.superlogical.com/rex/community-mcp` | OAuth (401 with `resource_metadata`) | new, `oauth2({ discover })` | read tools only |
| Home Assistant | Claude, homelab project only: local `npx -y ha-mcp` (npm 0.1.6, stdio only) with `HA_MCP_URL` and `HA_MCP_TOKEN` | HA long-lived token | new, last (section "Home Assistant") | read tools only |

Each app uses an app-level account, so one sign-in serves the owner and Percy. Each app's
audience is `owners` and `bots`.

## Approaches

How Percy is kept to read tools on the three read-only servers.

| Approach | Trade-off |
| --- | --- |
| **Named list (chosen).** The author lists each server's tools, marks each as read or change, and the owner approves the list. Percy's connection selects **Specific tools** with only the approved tools. This is how Percy's Exa access works today | A tool the server adds later never reaches Percy until a PR adds it. Each server needs one manual pass over its tools |
| Trust each server's `readOnlyHint` (the connection's read-only scope) | Least work. A server that marks a changing tool read-only, now or later, hands it to Percy unreviewed. |
| Mark every tool in the app code (`mcpRouter`'s `kinds` map) and add a scheduled check that fails when a server offers an unlisted tool | Full record and an alert on new tools, but code per server and a check to run and maintain, for a guarantee the named list already gives |

On the three servers where Percy may change things, its connection still uses a named list
(all tools at the time of the move), for the same reason: a new tool reaches Percy only through
a PR.

## How calls are checked

Read on 2026-12-26.

| Client | Today | Through Executor |
| --- | --- | --- |
| Claude Code | `~/.claude/settings.json` allows `mcp__docfork__*`, `mcp__homeassistant__*` and `mcp__executor__*` with no check. Calls to the other servers go through auto mode's checker (`defaultMode: auto`) | allow with no check only the tools that reach Exa, docfork and Home Assistant. Every other Executor tool goes through auto mode's checker |
| Codex | no per-server rule. Every MCP call goes through its auto-reviewer (`approvals_reviewer = "auto_review"`) | unchanged: Executor's tools go through the same auto-reviewer |
| Percy | `--dangerously-skip-permissions`, grant mode `automatic`: no check | unchanged. The tool list is the only limit |

**Claude Code needs per-app tool names to keep its checks.** With today's URL, every call
goes through the generic `call` and `execute` tools. A rule cannot tell an Exa call from a
Voiceflow call, and `mcp__executor__*` would let both through unchecked. With
`tool_mode=optimized` in the `mac` URL, Executor also lists one tool per app (README, "Add a Mac
client"). Then:

| Rule in `~/.claude/settings.json` | Tools |
| --- | --- |
| allow | the per-app tools of `exa`, `docfork` and `homeassistant`, and `search`, `describe`, `skills` |
| no rule (auto mode checks) | `call`, `execute`, `resume` and the per-app tools of the other apps |

`mcp__executor__*` leaves the allow list. If spike S2 shows that the per-app names do not work
on a connection URL, Claude checks every Executor call, docfork and Home Assistant included.
That is stricter than today, and the owner accepts it as the fallback.

## Home Assistant

Executor runs only remote servers (upstream #2605: no stdio). Two ways in:

| Way | Trade-off |
| --- | --- |
| **A small pod runs `ha-mcp` behind a stdio-to-HTTP bridge (recommended)** | Same tools as today. A new workload: pinned image, the HA token in SOPS, a NetworkPolicy to `home-assistant` only |
| HA's own MCP Server integration (`/api/mcp`, off today: 404) | No new workload, but a different and smaller tool set (Assist), so not "the same MCPs" |

Either way Executor must fetch a private address, so the Deployment sets
`EXECUTOR_APPS_ALLOW_PRIVATE_FETCH=true`. That lets every app reach private addresses, so
Executor's NetworkPolicy egress must allow, inside the cluster, only DNS and the HA endpoint.
Before Home Assistant moves, the owner decides two things; the other servers do not depend on them:

| Decision | Recommendation |
| --- | --- |
| the way | the bridge pod, for the same tools |
| the token | a new long-lived token from an HA user made for this, not the Mac's `HA_MCP_TOKEN`. Percy's read-only limit lives only in Executor's tool list, so the token's own rights bound the damage if that list is ever wrong. HA cannot limit a non-admin user to some devices, so the gain is mainly that the token can be revoked without touching the Mac's |

## Order

Each step is one PR and one dashboard change, and each ends with the old registration removed.

1. Spikes S1–S5 on a throwaway Executor at the live version (beta.114 on 2026-12-26). The owner keeps merging Executor upgrades; if one lands before phase 2 ends, run S1 and S5 again on the new version before the next step.
2. Claude Code's per-app rules (S2), and the removal of `exa-key` and the Exa plugin.
3. Voiceflow.
4. agentic-coding-school and superlogical, the same pattern for both.
5. docfork, if S4 finds a working hosted endpoint. If the endpoint needs a new docfork account or key, the owner creates it and the key goes to 1Password. If docfork is dead, its local registration is removed too (author's call).
6. Home Assistant, after the owner decides the way and the token (section "Home Assistant").

## Spikes

| # | Question | Fails if |
| --- | --- | --- |
| S1 | Do the `apps` package and the Exa app (pinned `0.0.1-beta.151`) still deploy and run on the live version? | the deploy or an Exa call fails; then pin the `apps` version that the live image ships |
| S2 | On a connection URL with `tool_mode=optimized`, which tool names does Claude Code list, and can a per-app tool call only its own app? | a per-app tool reaches another app, or no per-app tools are listed |
| S3 | Does `oauth2({ discover })` with an app-level account sign in to Voiceflow, agentic-coding-school and superlogical, and do the owner and a `bots` member both get the tools? | any server's sign-in fails in Executor |
| S4 | Is docfork alive, and how does its hosted endpoint sign in? | no working endpoint |
| S5 | Does a connection with **Specific tools** refuse an unlisted tool on an OAuth app (expected `UnknownTool`, as on beta.84)? | an unlisted tool runs |

## Readers whose meaning changes

| Reader | Today | After |
| --- | --- | --- |
| `~/.claude/CLAUDE.md`, "Web search and tools": use `mcp__exa-key__*`, then `mcp__plugin_exa_exa__*` | names two servers this design removes | names Executor's Exa tool first, then the Exa plugin for sessions without Executor (the claude-telegram pod) |
| `~/.claude/reference/tools.md`, the Exa server rows | lists `exa-key` and the plugin, and the key in `~/.claude.json` | lists Executor's Exa; the key note goes once `exa-key` is gone |
| The claude-telegram pod, which applies the same dotfiles and cannot reach Executor | gets the Exa plugin from `private_settings.json.tmpl`, and agentic-coding-school and superlogical from the Codex config, outside its `darwin` block | keeps all three: each removal sits inside a `{{ if eq .chezmoi.os "darwin" }}` block (author's call) |
| `apps/executor/README.md` tables "Apps and audiences" and "Connections" | Exa only | every new app, its audience and Percy's tool list |
| The README rule "A bot's connection lists only tools with no approval rule, and nothing destructive" (`apps/executor/README.md`, "Approval modes") | Percy changes nothing | Percy may change things on Exa, docfork and Voiceflow (owner, 2026-12-26). The rule's text changes to match |
| The README's 1 MiB rule: share an app with `bots` only if a reply over 1 MiB carries no key | checked for Exa; the owner accepted the risk for Exa on 2026-12-11 | the masking limit is fixed in Executor, and a third-party server cannot be made to send a large reply on purpose, so the check cannot be proved per app. Owner's decision pending: accept the risk for each new app shared with `bots`, as for Exa, or keep such apps off Percy |

## Left to the builder

- The tool lists per server, for the owner's approval before each Percy change.
- The names of the new apps and the bridge pod, and the bridge image.
- The plan's task split and checks.
