# Executor phase 2: move the remote MCP servers behind Executor

Date: 2026-12-26. Status: approved by the owner on 2026-12-26; amended 2026-12-27 with the spike results and the owner's decisions D1, D2 and D3c. Builds on
[the phase 1 design](2026-12-11-executor-mcp-gateway-design.md) (section 8 lists the servers) and
[`apps/executor/README.md`](../../../apps/executor/README.md), which records the live state.

## Intent

Claude Code and Codex on the Mac, and Percy in Slack, reach every remote MCP server through
Executor instead of connecting to each server directly. One place holds the sign-ins, and the
Mac and Percy see the same servers. The Exa plugin stays on the Mac as a second Exa route (D2).

The owner's words (2026-12-26): "the same MCPs and the same permissions, just using Executor
rather than connecting directly". The owner accepted these differences from today:

| Difference | Why |
| --- | --- |
| Percy gets five servers, with a limit per server (Decisions) | Percy has only Exa today |
| Codex also gets Voiceflow and Context7 | Claude Code and Codex share the `mac` connection |
| Context7 replaces docfork | on 2026-12-26 docfork's local server listed its tools, but a `search_docs` call returned "fetch failed". The server calls `api.docfork.com`, which returned NXDOMAIN at 1.1.1.1 and 8.8.8.8. The owner asked for Context7 or better, and created a Context7 API key (1Password, item `Context7_API`, field `credential`) |

## Decisions

| Decision | Who, when |
| --- | --- |
| Percy gets the five servers below. Percy keeps its own Executor account (`PercyBot`) and its own connection (`percy`). The apps sign in to each server once, as the owner, and Percy's calls use those sign-ins | owner, 2026-12-26. Percy answers everyone invited to its Slack workspace. The owner accepts that, because only the owner and trusted people are invited |
| Percy may change things on Voiceflow. On Exa it keeps its two tools. On Context7 it gets `resolve-library-id` and `query-docs`, which only read. The spikes found nine Context7 tools; the other seven stay off Percy. On agentic-coding-school and superlogical it gets every tool the app listed on 2026-12-27: 15 and 11. Five agentic-coding-school tools change the owner's account (messages to the course assistant, notes, watched lessons); all superlogical tools only read | owner, 2026-12-26 (agreed to the author's proposal); agentic-coding-school and superlogical changed from read tools only to all tools, owner 2026-12-27 ("agentic coding school - all permissions, superlogical - all"); Exa's two tools, owner 2026-12-12; Context7's count, spike S3 2026-12-27 |
| The Mac clients keep every tool of every server. Each Claude Code call gets the check it gets today (section "How calls are checked"). Codex gets one difference (section "How calls are checked"). If the owner declines it for agentic-coding-school or superlogical, Codex keeps its direct registration for that server (section "Order") | owner, 2026-12-26 |
| Percy's tool limit is a named list per server, not the servers' own read-only labels | author's call (section "Approaches") |
| The owner accepts the risk in the README's 1 MiB rule for Voiceflow, agentic-coding-school, superlogical and Context7, as for Exa. Each app still joins `bots` only after the owner approves Percy's tool list for it (section "Servers") | owner, 2026-12-26 |
| The owner accepts that a read-only tool on Percy's list can gain a field that writes between two quarterly re-reads | owner, 2026-12-26 |
| Home Assistant stays out of phase 2: the owner does not use an MCP server for it | owner, 2026-12-26 |
| The author leaves DeepWiki out of phase 2. Exa already searches and fetches GitHub pages, and agents read repos with `gh` | owner left it to the author, 2026-12-26 |
| D1: Claude Code picks the tool mode "All tools" on Executor's sign-in screen, if the throwaway shows that mode keeps today's checks. Spike S2 passed it on 2026-12-27 | owner, 2026-12-26: "1. ok" |
| D1 was meant to keep Optivide's unchecked rule `mcp__voiceflow__voiceflow_playbook`. That rule names a tool Voiceflow no longer has (spike S3), so it allows nothing today. Claude Code checks every Voiceflow call | spike S3, 2026-12-27 |
| D2: the Exa plugin stays on the Mac as a second Exa route; only `exa-key` goes | owner, 2026-12-26: "2. ok" |
| D3c: add alerts for a broken upstream sign-in or key. The owner accepts that every server reached through Executor stops while Executor is down, and that the Mac loses those servers off the home network. The Exa plugin, a separate route (D2), is not affected | owner, 2026-12-26: "3. add alerts" |
| The alerts run hourly | owner, 2026-12-27: "let's do hourly check I'm not sure if we'll be rate limited" |
| A probe call through a dedicated bot connection checks Exa and Context7. The probe reads the upstream `isError`. Executor's account health call cannot serve them: it answers `check_failed` whether the key works or not (spike S7) | spike S7, 2026-12-27 |
| For Voiceflow, agentic-coding-school and superlogical, the owner picks the route when approving the alert design: the same probe call (the author's recommendation), or Executor's account health call with the owner's own token | pending, owner |
| Voiceflow's app has used a key since 2026-12-27 (section "Servers"), so its alert gets a failure test like Exa's and Context7's: a wrong key on a throwaway copy of the app. That test is still to run | author, 2026-12-27 |
| No failure test for the agentic-coding-school and superlogical alerts. Neither service offers a page to revoke one client's grant, and the author found no other way to break a sign-in on purpose (spike S7). The owner accepted this gap for Voiceflow too, but Voiceflow now uses a key and gets the test | owner, 2026-12-27: "accept the gap" |

## Goals, non-goals, anti-goals

| Kind | Item |
| --- | --- |
| Goal | Each server in the table "Servers" runs as an Executor app, and the Mac and Percy reach it through Executor (the Exa plugin is the one exception, D2) |
| Goal | On the Mac, the old direct registrations are gone: `exa-key`, `voiceflow`, `docfork` (replaced by Context7), `agentic-coding-school` and `superlogical` in Claude Code, and the last two in Codex. The Exa plugin stays as a second Exa route (D2), so the Mac reaches Exa through Executor first and the plugin second |
| Goal | An hourly check raises an alert when an app's upstream key or sign-in breaks (D3c). Exa and Context7 use probe calls; the owner picks the route for Voiceflow and the two OAuth servers. For the two OAuth servers nobody has seen the check fail (accepted gap, Decisions) |
| Goal | Percy's connection lists exactly the tools the owner approved |
| Non-goal | New limits on the Mac clients. The apps set no Executor approval rule (`always()`): with the Mac's `browser` mode, each would add a browser prompt that the owner does not have today |
| Non-goal | mirroir, Codex `node_repl` and the claude.ai connectors (phase 1 design, section 8) |
| Non-goal | Home Assistant (Decisions). The Mac keeps its local `homeassistant` registration in the homelab project |
| Non-goal | A nightly backup of Executor's volume (the phase 1 decision stands) |
| Anti-goal | A server's sign-in or API key reaching Percy's users in a tool reply |
| Anti-goal | A tool that changes something reaching Percy on a server the owner kept read-only |
| Anti-goal | A Claude Code call to Voiceflow, agentic-coding-school or superlogical skipping the auto-mode check it gets today |

## Servers

Read on 2026-12-26 from `~/.claude.json`, `~/.codex/config.toml` and the endpoints themselves.

| Server | Today | How it signs in | Executor app | Percy |
| --- | --- | --- | --- | --- |
| Exa | Claude Code: `exa-key` (local `npx`) and the Exa plugin. Codex and Percy: Executor already | API key | exists (`executor-apps/exa`) | `web_search_exa` and `web_fetch_exa`, as today |
| Context7 (replaces docfork) | docfork in Claude Code, local `npx -y docfork@latest`, broken (Intent). Context7's hosted server is `https://mcp.context7.com/mcp` | API key, header `CONTEXT7_API_KEY`. On 2026-12-26 a call with the key returned results, and a call with a wrong key returned "Invalid API key" | new, the same pattern as Exa | `resolve-library-id` and `query-docs` (both marked read-only by the server). The server has nine tools; one, `submit_docs_feedback`, writes |
| Voiceflow | Claude Code, `https://mcp.voiceflow.com/mcp` | OAuth or a Voiceflow personal or service key. Voiceflow refuses Executor's OAuth callback URL (`invalid_redirect_uri`, 2026-12-27), so the app uses the owner's personal key | new, a key account like Exa's | the 294 tools in `apps/executor/executor-apps/voiceflow/percy-tools.txt`: every tool listed at the move except three billing writes and the project and workspace deletes (owner, 2026-12-27) |
| agentic-coding-school | Claude Code and Codex, `https://www.agenticcoding.school/api/mcp` | OAuth (HTTP 401 with `resource_metadata`) | new, `oauth2({ discover })` | all 15 tools, listed in `percy-tools.txt` (owner, 2026-12-27) |
| superlogical | Claude Code and Codex, `https://www.superlogical.com/rex/community-mcp` | OAuth (HTTP 401 with `resource_metadata`) | new, `oauth2({ discover })` | all 11 tools, listed in `percy-tools.txt` (owner, 2026-12-27) |

Each new app uses an app-level account, so one sign-in serves the owner and Percy.

**Each new app starts with an empty audience.** If the app passes the gate in "Order" (before an app joins the `mac` connection), add `owners`. `bots` joins an app's audience only after both of these:

1. The owner approves Percy's tool list for that app.
2. The owner accepts, for that app, the risk in the README's 1 MiB rule (accepted for every app in this design, Decisions). Executor masks a
   sign-in in replies up to 1 MiB only (phase 1, evidence row 14). A third-party server cannot
   be made to send a large reply on purpose, so no test can show an app is safe. The owner
   accepted this risk for Exa on 2026-12-11. If the owner declines for an app, that app stays
   off Percy.

## Approaches

How the author limits Percy to the tools the owner approves on each server: a named list per server. On Context7 the owner approved only read tools. On agentic-coding-school and superlogical the owner first approved read tools only; on 2026-12-27 the owner gave Percy every tool of both.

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
for agentic-coding-school, superlogical and Context7 at each quarterly rebuild drill. The owner accepts the risk between quarterly re-reads (Decisions).

On Voiceflow, Percy's connection also uses a named list, kept in Git as `apps/executor/executor-apps/voiceflow/percy-tools.txt`. On Context7 it names `resolve-library-id` and `query-docs`. The reason is the same: a new tool reaches Percy only through a PR.

## How calls are checked

Read on 2026-12-26.

| Client | Today | Through Executor |
| --- | --- | --- |
| Claude Code | `~/.claude/settings.json` allows `mcp__docfork__*`, `mcp__homeassistant__*` and `mcp__executor__*` with no check. Auto mode's checker (`defaultMode: auto`) checks calls to Voiceflow, agentic-coding-school, superlogical, `exa-key` and the Exa plugin | the rules in the next table |
| Codex | no per-server rule. Its auto-reviewer (`approvals_reviewer = "auto_review"`) decides each approval Codex asks for. Which MCP calls ask is Codex's own choice | unchanged. Spike S6 records which Executor calls ask, so the owner can compare them with today |
| Percy | `--dangerously-skip-permissions`, grant mode `automatic`: no check | unchanged. The tool list is the only limit |

**Claude Code needs per-tool names to keep its checks.** With today's sign-in, every call
goes through the generic `call` and `execute` tools. A rule cannot tell an Exa call from a
Voiceflow call, and `mcp__executor__*` lets both through unchecked. An OAuth client picks its
tool mode on Executor's sign-in screen, and a grant that picked none stays on the generic tools
(spike S2). Executor's source reads the URL's `tool_mode` only for personal access tokens
(`bearer-access.ts`, beta.114); no spike compared the two. Claude Code picks "All tools" (D1),
which lists one tool per upstream tool, named `<app>_<tool>`. A tool name with a character
outside letters, digits and `_` gets a stable 8-character hash suffix. Codex picks no mode and
keeps the generic tools. The rules become:

| Rule in `~/.claude/settings.json` | Tools |
| --- | --- |
| allow | Context7's two unchecked tools, `mcp__executor__context7_resolve_library_id_04eb522f` and `mcp__executor__context7_query_docs_9fb3c07b` (in place of docfork, allowed today), and the helpers `mcp__executor__search`, `mcp__executor__describe` and `mcp__executor__skills`, which spike S2 showed cannot run a tool |
| no rule, so auto mode checks | `call`, `execute`, `resume`, Context7's other seven tools, and every tool of the other apps, Exa and Voiceflow included |

`mcp__executor__*` leaves the allow list. Exa stays checked, as `exa-key` and the plugin are today: the `mac` connection has every Exa tool, including `agent_run`, which is billed per run.

Optivide's local rule `mcp__voiceflow__voiceflow_playbook` names a Voiceflow tool that no longer exists, so it matches nothing before or after the move; the owner may delete it. Every Voiceflow call goes to the checker.

Spike S2 passed these rules in "All tools" on 2026-12-27, so the fallback (no allow rule for any Executor tool) is not needed. If a later rerun of S2 fails, the fallback applies; if neither passes, the Mac keeps its direct registrations.

In spike S6, under the Mac's Codex settings, Codex's auto-reviewer reviewed every Executor `call` and `execute` that was tried, on all four new servers, while Codex's direct reads of agentic-coding-school and superlogical got no review. S6 did not try the other generic tools. The owner accepts that difference per server before the move. If the owner declines it for agentic-coding-school or superlogical, Codex keeps its direct registration for that server (section "Order").

## Order

Each step is one PR plus the dashboard changes it needs.

1. Spikes S1–S7 on a throwaway Executor at the live version (beta.114 on 2026-12-26). Done 2026-12-27.
2. Claude Code's per-tool rules (spike S2). Then remove `exa-key`; the Exa plugin stays (D2).
3. Voiceflow.
4. agentic-coding-school and superlogical, the same pattern for both.
5. Context7, in place of docfork. Then remove the Mac's docfork registration.

**Before an app joins the `mac` connection**, spike S2 (the rules or the fallback) must pass. For agentic-coding-school and superlogical, which Codex uses directly today, the S6 comparison on both routes must match, or the owner must accept the difference. For Voiceflow and Context7, which are new to Codex, S6 records whether Codex asks for approval through Executor, and the owner accepts that before the app joins. Until the gate passes, the app's audience stays empty, so no connection can reach it. If a check fails after the app has joined, remove it from `mac` and keep the direct registration.

**Before a step removes a registration**, compare the tool list the old registration shows with the list the Executor app shows. For Codex's registrations, also make the same harmless call through both routes and compare whether Codex asks for approval. If a tool is missing or differs, or Codex asks on one route and not the other, keep the old registration until the owner accepts the difference. Skip the tool comparison for docfork, because Context7 replaces it.

**If the Executor image or the pinned `apps` package changes**, run spikes S1, S2, S3 and S5 again before the next step. The owner merges Executor upgrades as they come.

## Spikes

Each spike runs on a throwaway Executor, never the live one. A spike that fails for an
unrelated reason, such as an upstream sign-in error or a wrong input, proves nothing: fix the
cause and run it again.

| # | Question | Passes only if |
| --- | --- | --- |
| S1 | Do the `apps` package and the Exa app (pinned `0.0.1-beta.151`) still deploy and run on the live version? | the deploy works and an Exa search returns a result. If not, pin the `apps` version that the live image ships, then run S1 again |
| S2 | With "All tools" picked at sign-in, which tools does Claude Code list, and which calls skip auto mode's checker under the rules in "How calls are checked"? Use three harmless test apps: A (with `ping` and `other`), B (`ping`), and C (`wait`, which pauses for approval) | with the allow rule on A's `ping` only: A's `ping` runs unchecked; A's `other` and B's `ping` each reach the checker; `call` with A's `ping`, `call` with A's `other` and `execute` with A's `other` each reach the checker; C's `wait` returns a pending approval, and after the owner approves it, `resume` reaches the checker. Each helper on the allow list, given a request that names B's `ping`, runs and B records nothing. Then the final run loads the allow table above instead of A's `ping` rule: the three helpers and Context7's `resolve-library-id` and `query-docs` skip the checker, and B's `ping`, a Voiceflow tool, another Context7 tool, `call`, `execute` and `resume` after C's `wait` each reach it. Passed 2026-12-27 |
| S3 | Does `oauth2({ discover })` with an app-level account sign in to Voiceflow, agentic-coding-school and superlogical? | for each server, the owner and a `bots` member each make one read call that succeeds. The throwaway used a `localhost` callback URL, so a pass does not show that the live instance's callback is accepted: Voiceflow accepts `localhost` and refuses `executor.h0melab.work`. agentic-coding-school and superlogical accepted the live callback at client registration (2026-12-27) |
| S4 | Does the Context7 app, with the key in an app-level account, return results through Executor? | a `query-docs` call through the `mac` connection and through a `bots` member returns documentation |
| S5 | Does a connection with **Specific tools** hold on an OAuth app? | a known tool with a valid input succeeds on a connection that allows it. The same call, on a connection that leaves it out, returns `GrantForbidden` (phase 1, evidence rows 1 and 13), and the app records no upstream call. `search` on the limited connection lists exactly the selected tools, on every page |
| S6 | Which Executor calls make Codex ask for approval, compared with the direct route? | recorded for a per-app tool, `call` and `execute`, next to the same call on the direct registration where Codex has one (agentic-coding-school, superlogical). For apps new to Codex, record whether each Executor call prompts for approval. Any difference goes to the owner (section "Order") |
| S7 | Can an alert tell a working app account from a broken one, and with which credential? | for each app, a check that reads healthy while it works and broken after its key or sign-in breaks. Result 2026-12-27: a probe call through a bot connection shows a wrong Exa or Context7 key as an upstream `isError`; Executor's account health call accepts only the owner's token and reads `check_failed` for Exa and Context7 in every state. The author skipped the OAuth failure tests: no service offers a page to revoke the test grant (owner accepted the gap). Voiceflow moved to a key afterwards, so its wrong-key test is pending |

## Readers whose meaning changes

| Reader | Today | After |
| --- | --- | --- |
| `~/.claude/CLAUDE.md`, "Web search and tools": use `mcp__exa-key__*`, then `mcp__plugin_exa_exa__*` | names `exa-key`, which this design removes from the Mac, and the Exa plugin, which stays (D2) | names Executor's Exa tool first, then the Exa plugin, the second route on the Mac and the only one in the claude-telegram pod |
| `~/.claude/CLAUDE.md`, "Personal": the 1Password items in use | lists `playwright-mcp` and `Exa API` | also lists `Context7_API` (field `credential`). The owner renamed it on 2026-12-26 so that it no longer shares a name with the Login item `Context7` |
| `~/.claude/reference/tools.md`, the Exa server rows | lists `exa-key`, the plugin, and the key in `~/.claude.json` | lists Executor's Exa. The key note goes once `exa-key` is gone |
| The claude-telegram pod, which applies the same dotfiles and cannot reach Executor | gets the Exa plugin from `private_settings.json.tmpl`, and agentic-coding-school and superlogical from the Codex config, outside its `darwin` block | keeps all three: each removal sits inside a `{{ if eq .chezmoi.os "darwin" }}` block (author's call) |
| `apps/executor/README.md`, "Apps and audiences" and "Connections" | Exa only | every new app, its audience and Percy's tool list |
| `apps/executor/README.md`, "Approval modes": "A bot's connection lists only tools with no approval rule, and nothing destructive" | Percy changes nothing | Percy may change things on Voiceflow (owner, 2026-12-26). The rule's text changes to match |
| `apps/executor/README.md`, the 1 MiB rule | checked for Exa | the owner's per-app decision (section "Servers") |
| `apps/executor/README.md`, "Add a Mac client" | the URL has no `tool_mode` | the URL stays as it is: Claude Code picks "All tools" on the sign-in screen, and Codex picks no mode. The README corrects its tool-mode table: the URL's `tool_mode` reaches only personal access tokens |
| `apps/executor/README.md`, "Rebuild" | recreates Exa and Percy's two Exa tools | recreates every app, each upstream sign-in, the tool list of `percy`, the alert's bot connection and credential as the approved alert design names them, and the tool mode Claude Code picks at sign-in |
| `apps/executor/README.md`, "Grant a bot", step 3, and `apps/executor/scripts/check-connection.mjs` | the script calls every allowed tool, then checks that one denied tool fails | the script checks Percy's whole tool list against the approved list without calling it, calls only tools the author names as safe to run, and checks denied tools. It must never call a tool that changes something |
| `apps/executor/scripts/lib.mjs`, the `search` parser | reads one page | reads every page, or fails if a reply has more |

## Left to the builder

- The tool lists per server, for the owner's approval before each Percy change.
- The names of the new apps.
- The plan's task split and checks.
