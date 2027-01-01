# Executor phase 3 addendum: mirroir and Home Assistant behind Executor

Date: 2027-01-01. Status: the owner approved it on 2027-01-01 ("approve"). The same day the owner amended MR3, MR5 and the Percy path ("agree with all 3"), then MR3 again (the firewall reload). Extends
[the phase 3 design](2026-12-31-executor-phase3-design.md), whose rules apply here. If this addendum changes a rule, follow the addendum. The phase 3 plan defines the gates G1–G9, N5, N6 and the removal gate,
in `~/.claude/project-plans/homelab/2026-12-31-executor-phase3.md`
(dotfiles), section "Gate procedures"; that copy is authoritative.
[`apps/executor/README.md`](../../../apps/executor/README.md) records the live state.

## Intent

The owner wants every MCP server reachable through Executor ("ideally executor is hub for all
MCPs", 2027-01-01). The phase 3 design kept two servers out:

- mirroir, because Executor apps cannot start local processes;
- Home Assistant, by the phase 2 decision.

This addendum moves both behind Executor. The reason is the planned worker hosts: an agent on a node should drive the iPhone
and the house through the same Executor URL the Mac uses.

## Decisions

| Decision | Who, when |
| --- | --- |
| mirroir and Home Assistant move into Executor | owner, 2027-01-01: "ideally executor is hub for all MCPs"; Home Assistant "3. yes" |
| Executor reaches mirroir through the cluster's Traefik (option A below) | owner, 2027-01-01: "1. A" |
| Executor gets all of mirroir's tools, not a safe subset | owner, 2027-01-01: "2. no" (to leaving the riskier tools out) |
| The Mac's `permissions.json` allows every mirroir tool | owner, 2027-01-01: "no I want that" (to: the file blocks typing) |
| Percy gets neither app | author's proposal, stated to the owner 2027-01-01 without objection |
| Home Assistant uses its built-in MCP Server integration (`/api/mcp`), not `ha-mcp` | author's call: `ha-mcp@0.1.6` ships a stdio build only, so Executor cannot reach it without building and hosting it |
| On the Mac, Claude Code and Codex talk to mirroir's LaunchAgent directly on loopback (`http://127.0.0.1:8765/mcp`, serve token), so the phone keeps working on the Mac while Executor is down. Other machines reach mirroir through Executor. `mac` does not get mirroir | owner, 2027-01-01: "Q1: yes" |
| After its gates, the Mac drops its direct `homeassistant` registration and uses Executor | author's reading of "hub for all MCPs" and of the phase 3 removal gate |
| Every project on the Mac, in Claude Code and Codex, gets Home Assistant through `mac`. The projects that switch mirroir off today (career-ops, religious_youtube, the home folder) get the loopback mirroir. If the owner wants a project's switch kept, the builder keeps it | owner, 2027-01-01: "Q2: yes" |
| mirroir's live viewer is on; browsers reach it through the same Traefik route | owner, 2027-01-01: "yes" (to: include the live viewer) |
| The Mac's firewall loads at every boot, and no process stops mirroir if the firewall rules are missing. mirroir's own sign-in then guards the port from the LAN (MR3) | owner, 2027-01-01: "agree with all 3" (to: drop the start/stop guard, which two plan reviews in a row found serious gaps in) |
| The firewall's files live in the owner's private dotfiles. A root job reloads the rules every 5 minutes. It reports each result to an Uptime Kuma push monitor. If the rules are missing, the next successful reload restores them. If reloads keep failing, the existing alert fires. The eero cannot do this: traffic between two LAN devices does not pass through its firewall | owner, 2027-01-01: "if firewall rules can be in dotfiles and can be ran on cron - that's fine" |
| The mirroir app's own updates are off from the start; the owner updates by hand from the README (MR5) | owner, 2027-01-01: "agree with all 3" |
| Percy's Workers VPC path into Executor, which skips Cloudflare Access, may reach both apps through any connection that holds them. `percy` holds neither | owner, 2027-01-01: "agree with all 3" (to: accept the path rather than make Executor LAN-only) |
| mirroir gets no account-health probe; Home Assistant gets one | author's call: mirroir fails whenever the Mac sleeps, locks or closes iPhone Mirroring, so an hourly probe would alert on normal use |

## Goals, non-goals, anti-goals

| Kind | Item |
| --- | --- |
| Goal | On the Mac, Claude Code and Codex reach Home Assistant through Executor and mirroir through its LaunchAgent |
| Goal | Later, each worker host reaches both through its Executor connection |
| Goal | One process on the Mac, mirroir's LaunchAgent, controls the phone, not one process per agent session |
| Non-goal | Reaching the phone or the house from outside the LAN. Nothing new goes into the Cloudflare Tunnel. The one exception is Percy's existing Workers VPC path into Executor, which the owner accepted: a connection that holds either app can use it over that path, and `percy` holds neither |
| Goal | The owner watches and drives the phone from any LAN machine's browser at `https://iphone.h0melab.work/viewer/` (mirroir's live viewer) |
| Non-goal | mirroir's relay, and its VNC port from other machines (it stays on the Mac's loopback) |
| Anti-goal | A LAN device other than the four cluster nodes reaching mirroir's port while the firewall rules are loaded, or using mirroir without an approved grant if the firewall rules are missing |
| Anti-goal | Losing a Home Assistant capability the Mac has today without the owner knowing (removal gate) |
| Anti-goal | A mirroir or Home Assistant grant that the owner did not approve |

## Approaches

mirroir (owner picked A on 2027-01-01):

| Option | How | Trade-off |
| --- | --- | --- |
| A, picked | Traefik terminates TLS for `iphone.h0melab.work` with cert-manager's certificate. It forwards over HTTPS to mirroir's public listener on the Mac, whose self-made certificate Traefik pins | see the list below |
| B | mirroir serves a Let's Encrypt certificate itself; a job copies the renewed certificate to the Mac | a copy job that can fail silently; port open to the whole LAN |
| C | mirroir's relay | phone traffic passes a new third-party service |

Option A's trade-offs:

- The Mac's certificate lasts 10 years; renewal is below.
- The Mac's firewall admits only the four node addresses. Traefik's traffic leaves with a node address, and so does the traffic of any pod whose policy allows LAN egress (Home Assistant's does). mirroir's sign-in still guards the port, and is the only guard if the firewall rules are ever missing (MR3).
- mirroir sees every client as Traefik.

Home Assistant:

| Option | How | Trade-off |
| --- | --- | --- |
| Built-in `/api/mcp` with a long-lived token, picked | an Executor key app sends a long-lived token of the owner's admin account to `https://ha.h0melab.work/api/mcp` | nothing to host; Home Assistant's own scoping (admin-only, read-only switch). Its tools differ from `ha-mcp`'s, so the owner accepts the difference at the removal gate |
| Built-in `/api/mcp` with OAuth | `oauth2({ discover })` | Home Assistant would fetch Executor's client metadata document from a pod address. Its egress policy blocks 10/8 and says not to restore it, so this needs a policy change |
| Host `ha-mcp` in the cluster | build `ha-mcp` from source with its HTTP entry and run it as a Deployment | an unmaintained package (last release 2025-08-22) to build, pin and patch |

## Cluster network (one PR, before either app)

Both apps need Executor to reach Traefik. Today Executor cannot:

- Cluster pods resolve external names through the nodes' resolvers, which are `1.1.1.1` and `9.9.9.9`
  (checked on worker-node 2027-01-01). Neither LAN-only name resolves there. Blocky's wildcard answers
  only LAN clients that ask Blocky.
- Executor's egress allows only public addresses on 443.

This PR, **PR 1**, changes:

| Object | File | Change |
| --- | --- | --- |
| CoreDNS | `infrastructure/coredns/configmap.yaml` | two exact-name `rewrite` rules: `ha.h0melab.work` and `iphone.h0melab.work` answer as `traefik.traefik.svc.cluster.local` (Traefik's ClusterIP). No other name changes. TLS and the HTTP Host still carry the original name |
| Executor NetworkPolicy | `apps/executor/networkpolicy.yaml` | one egress peer: namespace `traefik` AND pod label `app.kubernetes.io/name: traefik` in the same entry, TCP **443** (Traefik's `websecure` container port, `release.yaml`) |

CoreDNS and NetworkPolicy changes are risky in this repo, so the builder runs spike N7 before and
after the merge. If PR 1 breaks anything, revert it; neither app depends on it yet.

## mirroir

**On the Mac.** The design fixes what the Mac setup must achieve; the build plan holds the steps,
commands and checks (owner's choice, 2027-01-01: "1", to move the procedures into the plan). The
builder starts the plan from the earlier, fully worded draft at
`~/.claude/project-plans/homelab/2027-01-01-mirroir-mac-procedures-draft.md` (dotfiles), whose
eight review rounds the results file records. Today the owner runs mirroir's menu bar app
(`/Applications/mirroir.app`, 0.58.1) and the loopback-only LaunchAgent it installed on 2027-01-01
(`serve --port 8765 --viewer`, listening on 127.0.0.1:8765, 8766 and 5901). Older Claude Code
sessions still run their own stdio copies.

| Req | The Mac setup must | Checked by |
| --- | --- | --- |
| MR1 | keep the Mac's wired address fixed (`192.168.1.39`, a DHCP reservation in the eero app) | the reservation exists |
| MR2 | admit TCP 8443 only from the four node addresses (`192.168.1.127`, `.129`, `.126`, `.231`), over IPv4 and IPv6, with a pf anchor that survives reboots and macOS updates without editing `/etc/pf.conf` | M0: a node connects; the NAS does not |
| MR3 | load MR2's rules at every boot, before anyone logs in, and before the public listener first starts. Reload them every 5 minutes, and check after each reload that the loaded ruleset still references the anchor and holds its rules. Report each result to an Uptime Kuma push monitor. If Uptime Kuma reports the monitor down continuously for 5 minutes, `UptimeKumaMonitorDown` fires. A single failed reload may recover before the alert fires. Nothing stops the listener while the rules are missing. The owner accepts that mirroir's sign-in (a code generated on the Mac and entered on mirroir's sign-in page, then a grant) then guards the port from any LAN device, until the next successful reload or until the owner fixes a failing one | M0 |
| MR4 | serve an EC P-256 certificate with the DNS SAN `iphone.h0melab.work`, valid 10 years, key mode 0600, that Traefik pins | M1 |
| MR5 | keep the menu bar app as the one install. The public configuration (`--public-url https://iphone.h0melab.work --public-port 8443 --viewer`) replaces the loopback agent, and the builder can restore the saved loopback configuration. The app's own updates are off from the start (`updateCheck: false`); the owner updates by hand with the README's steps, which keep the public configuration | M0 |
| MR6 | run one phone server at a time during the switch: the old stdio copies stop before the public configuration starts, and none runs beside the LaunchAgent until M3 shows that they can | M3 |
| MR7 | point Claude Code and Codex on the Mac at the LaunchAgent on loopback (the app's Connect, if its entry does that), and give the three projects that switch mirroir off today (career-ops, religious_youtube, the home folder) mirroir, except any the owner keeps off | M3, and a new session in each project |
| MR8 | give every step an undo that restores the previous working state, leaves no public listener without MR2 and no two competing servers, and is proven by a new session driving the phone | the plan's undo checks |
| MR9 | keep `permissions.json` at `allow ["*"]`, `deny []`, with the `blockedApps` and `askApps` lists as the owner sets them in the app (`allow` set 2027-01-01, owner's "no I want that") | already in place |
| MR10 | switch the viewer off before agent work goes on, if any of M6's limits fails | M6 |

The builder messages the Optivide session, which drives the phone, before and after the switch.

**In the cluster (PR 2, after PR 1):**

| Object | Where | What |
| --- | --- | --- |
| Namespace `mirroir-proxy` | `apps/mirroir-proxy/` | holds only routing objects, no pods |
| Service (no selector) + EndpointSlice | same | `192.168.1.39:8443`. The Service carries Traefik's annotations for `https` as the backend scheme and for the ServersTransport below |
| ServersTransport | same | `serverName: iphone.h0melab.work`, root CA from a ConfigMap. No `insecureSkipVerify`. The builder checks the installed CRD's field for a ConfigMap root and that Traefik may read ConfigMaps in this namespace. PR 2 first ships a test certificate that is not the Mac's, for M1; PR 2b replaces it with the Mac's certificate (public material) |
| Certificate + Ingress | same | `iphone.h0melab.work`, `letsencrypt-prod`, the usual middlewares except the CSP and rate limit, which break MCP; `passHostHeader` stays on, because mirroir answers 421 to any other Host. The one route covers `/mcp`, OAuth, `/viewer/` and the viewer's WebSocket `/rfb`. mirroir requires the WebSocket's `Origin` to equal `https://iphone.h0melab.work`, so no middleware may rewrite it |
| Traefik NetworkPolicy | `infrastructure/controllers/traefik/networkpolicy.yaml` | egress to `192.168.1.39/32` TCP 8443 |

Kyverno's NetworkPolicy rule matches pods and workload controllers, so a namespace without pods needs no
policy of its own. Nothing goes into `cloudflared-config-secret.yaml`.

**Executor app `mirroir`:** `oauth2({ discover: "https://iphone.h0melab.work/mcp", tokenEndpointAuthMethod: "client_secret_basic" })`,
hosts `["iphone.h0melab.work"]`, app account `service`. The secret client forces dynamic
registration. mirroir fetches a client metadata document only from public addresses, and Executor
has no public address (Percy reaches it through a private Workers VPC path), the same reason as Expo.

Sign-in (G4a):

1. The owner starts the connect in the dashboard.
2. At the same time, the owner runs `mirroir-mcp auth approve` on the Mac and types its code into
   mirroir's page within 5 minutes.
3. The owner runs `mirroir-mcp auth access <grant-id> everything`. A new grant can only read the
   screen until then.
4. The owner checks with `mirroir-mcp auth list` that the grant shows `everything`.

**Backend certificate renewal.** The certificate expires 10 years after it is made. The builder adds
the expiry to the deadlines table in `docs/HOMELAB_ANALYSIS.md`. To replace it, or if the Mac
loses its key:

1. Create the new key and certificate beside the old ones.
2. Add the new certificate to the ServersTransport's ConfigMap, next to the old one, and merge.
3. Point the LaunchAgent at the new files and restart it.
4. Remove the old certificate from the ConfigMap.

If the Mac loses the key, step 3 happens at once, so Executor cannot reach the phone until step 2
merges.

## Home Assistant

- **Owner, once:** add the "Model Context Protocol Server" integration in Home Assistant's UI:

  | Option | Setting |
  | --- | --- |
  | Expose all AI tools | on |
  | Require an administrator account | on |
  | Read-only | off (the Mac's `ha-mcp` token can call any service today) |

- **Owner, once:** create a long-lived access token named `executor` on the admin account. It must
  be a new token, not the one the Mac's `ha-mcp` uses, so that revoking the old one later leaves
  Executor working.
- **Executor app `homeassistant`:** a key app (`secrets({...})`, the RevenueCat shape) that sends
  the `executor` token as `Authorization: Bearer`. Hosts `["ha.h0melab.work"]`, URL
  `https://ha.h0melab.work/api/mcp`. The owner enters the token with an owner-run script that reads
  1Password, as for RevenueCat.
- **If H1 fails:** the builder stops. The owner decides between OAuth and dropping the move. OAuth needs
  Home Assistant to fetch from `executor.h0melab.work`: a third CoreDNS rewrite and a narrow change
  to Home Assistant's egress policy (a Traefik peer only). The builder first checks from the Home
  Assistant pod what that name resolves to.
- **Probe:** the smallest read tool H1 finds. The owner approves it, as in phase 3 ("Probe scope").
  The builder derives the account-health deadline from the deployed probe list at build time, with
  the Home Assistant probe added, and checks it against the heartbeat.
- **Retiring the old token:** after G9, the owner revokes the Mac's `ha-mcp` token. The builder then
  confirms that a Home Assistant call through Executor and the probe still succeed.

## Connections

| Connection | mirroir | Home Assistant |
| --- | --- | --- |
| `mac` | no (the Mac uses the LaunchAgent directly) | all tools, at G8 |
| `p3-check` (the owner's check connection) | from the start of M2 to the end of G5 | from the start of H1 to the end of G5 |
| `percy` | no | no |
| `monitor` | no | the probe tool only |
| worker hosts (later design) | decided then | decided then |

## Readers whose meaning changes

| Reader | Today | After |
| --- | --- | --- |
| CoreDNS | `ha.h0melab.work` and `iphone.h0melab.work` do not resolve in the cluster | PR 1 adds two exact rewrites: for every pod that uses the cluster's CoreDNS Service, both names resolve to Traefik's ClusterIP. Other names resolve as before |
| Executor egress rule | public 443 only | also Traefik's pods on 443. Every Executor app can call any host that Traefik serves |
| Traefik egress rule | in-cluster backends and the CP API | also the Mac on 8443 |
| `mirroir` in `~/.claude.json` (user scope) and Codex's config | each Claude Code session starts its own `npx mirroir-mcp`; Codex has none | an HTTP entry to the LaunchAgent on loopback with the serve token, in both clients. The serve token is a standing credential with no expiry |
| `homeassistant` reach | homelab project only | every project, in Claude Code and Codex (owner's "Q2: yes") |
| `homeassistant` in `~/.claude.json` (homelab project) | `npx ha-mcp` with a long-lived token | removed after the gate; the owner revokes that token |
| The Mac's power and lock state | matters only to the session driving the phone | decides whether any agent, on the Mac or a worker host, can drive the phone |
| `permissions.json` on the Mac | limits each local server | limits the LaunchAgent, and so every client, local or through Executor |
| mirroir's server instructions (the "mirroir" block each session reads) | each session loads them | Executor does not pass them on. Spike M4 checks what agents see |
| The Optivide session, which drives the phone | starts its own mirroir | must not run while the builder switches clients; the builder messages it before and after |

## Order and gates

1. PR 1 (cluster network), with N7 before and after.
2. Home Assistant: H1, then G1–G9 from the phase 3 plan. G9's removal gate compares tool names,
   descriptions and schemas. The lists differ by design, so the owner accepts each difference by name.
3. mirroir, the Mac setup (MR1–MR8) with M0 and M3, as the build plan orders it.
4. mirroir, PR 2 and PR 2b with M1, then M2 and M4 on `p3-check`, then M5 and M6 (the viewer).
5. mirroir, G1–G5 on `p3-check`. G6–G9 wait for the worker-host design, because no connection gets
   mirroir until a worker host exists.

The builder adds each app to `p3-check` when its first authenticated spike starts (H1, M2) and removes it at the end of G5, or at once if a spike or gate fails. M6 is the exception: if the viewer fails, agent steps may go on once no viewer can show the phone (MR10); the builder records the failure and the mirroir version.

If a step fails, the builder reverts only that step's change:

| Step | Revert |
| --- | --- |
| PR 1 | revert the PR |
| Home Assistant, before G9 (the Mac's `ha-mcp` still works) | remove the app from every connection; revert the probe, its push token and the monitor grant in one PR; delete the push monitor and the app; the owner deletes the `executor` token and, if no other client uses it, the integration |
| Home Assistant, after G9 | first the owner creates a new token for `ha-mcp`, the builder re-adds the direct `homeassistant` entry, and a new session proves it reads states. Only then the builder takes the steps of the row above |
| PR 2, PR 2b | revert the PRs. The LaunchAgent keeps serving the Mac's clients on loopback. If it must stop too, the Mac setup's undo runs first (MR8) |
| the Mac setup | its undo, per MR8 |

## Spikes

| Spike | Question | Passes if |
| --- | --- | --- |
| N7 | Does PR 1 let Executor reach the two names through Traefik, and still not reach three unrelated private destinations? | From the Executor pod (`kubectl exec`, which the owner approves): name lookups, one HTTPS fetch, and TCP connection attempts with a 5-second timeout. Before the merge: both names fail to resolve; the negative controls below fail. After it: both names resolve to Traefik's ClusterIP; `https://ha.h0melab.work` answers with a valid certificate; the negative controls still fail. Negative controls, each a TCP connection attempt: a node's SSH port (`192.168.1.129:65300`), the NAS (`192.168.1.136:443`), and vmsingle's ClusterIP on its service port. A control fails only if the connection times out or is refused; a completed TCP handshake counts as an answer, even if the application then rejects the request. If a control answers before the merge, the baseline is wrong and the builder stops to find why. If one answers only after, the builder reverts PR 1. N7 does not test isolation between Traefik hosts: any host Traefik serves is reachable, which the Risks table accepts |
| M1 | Does `serve` start with the self-signed EC certificate, and does Traefik verify it? | After PR 2, with the test certificate: `curl https://iphone.h0melab.work/mcp` from the LAN fails, and Traefik's log names a certificate verification error for this backend (not a refused or timed-out connection). After PR 2b: the same request gets mirroir's 401 with its `WWW-Authenticate` |
| M2 | Does mirroir accept Executor's dynamic registration with `client_secret_basic` and its callback, does `auth approve` work in the owner's browser, and do screenshots come through? | the Executor account shows connected; `auth list` shows the grant with `everything`; `describe_screen` returns the screen text; `screenshot` returns an image content block of the expected size; one input, `press_home` on the Home Screen, succeeds. If Executor omits or truncates the image, or mirroir refuses the input, the builder stops and the owner decides |
| M0 | Does the Mac setup meet MR2, MR3 and MR5? | every check the plan defines for them passes: (1) `updateCheck` is `false` before the first public start; (2) a node connects, and other LAN hosts do not, over IPv4 and IPv6; (3) after a reboot the boot service loads the rules before login. If the builder removes the rules, the next reload restores them, within 6 minutes in the test. If the builder makes every reload fail, the push monitor goes down and `UptimeKumaMonitorDown` fires. If reloads succeed again, the alert resolves; (4) the app keeps the public configuration across a quit and a login; (5) with the rules removed on purpose, another LAN host reaches only mirroir's sign-in, and then the builder restores the rules and repeats check 2. If any fails, the public listener stops, the saved loopback configuration returns (MR8), and the builder goes no further with mirroir |
| M3 | Do Claude Code and Codex on the Mac work against the LaunchAgent on loopback, and does the old stdio server clash with it? | each client runs `describe_screen` and `press_home` through loopback. Then the builder starts one old stdio server next to the LaunchAgent and runs one `describe_screen` through each. The builder records whether either fails. If they clash, the README says the old server must never run while the LaunchAgent does |
| M4 | What do agents see of mirroir's instructions through Executor? | the builder records it and adds the missing instructions to the README |
| M6 | Does the viewer work through Traefik, and do its limits hold? | From a LAN machine other than the Mac, the owner opens `https://iphone.h0melab.work/viewer/`, approves the sign-in on the Mac, and sees the live screen. Before `auth access`, a click has no effect and the page says why. After `auth access <id> everything`, one click on the Home Screen acts. While an agent's call runs, the page shows that an agent is driving, and mirroir drops a click. After `auth revoke <id>`, the stream stops within 5 seconds. The builder records each result |
| M5 | What happens if two clients drive the phone at once? | the builder records the behaviour. mirroir's docs say it runs one tool call at a time, not one whole task at a time. If nothing stops two tasks interleaving, the README rule in Risks stands |
| H1 | Does Home Assistant's `/api/mcp` take a long-lived token as a Bearer, through Executor, and which tools does it list? | the account check passes, a read call returns states, and the builder records the tool list |

## Risks

| Risk | Consequence | Handling |
| --- | --- | --- |
| Every holder of full phone access can use every tool, typing included (see the table after this one). Only `blockedApps` limits which apps open, and neither Executor nor mirroir asks before an action | a message sent or a purchase made by an agent | the owner's choice ("2. no"). The calling agent's own checks remain: Claude Code's auto mode, Codex's auto-reviewer on `call` and `execute`. Revoking `mac` does not remove local access; stopping the LaunchAgent or `mirroir pause` does |
| Two agents drive the phone at once | one agent types into a screen the other opened; some actions cannot be undone | the README says one phone-driving session at a time, an open viewer included; M5 records what mirroir itself does |
| The viewer streams the live screen, including messages and one-time codes, to each approved browser | a browser left signed in on a shared machine shows the phone | viewer grants start watch-only; the owner revokes a grant with `mirroir-mcp auth revoke <grant-id>`, which closes its viewer within 5 seconds (M6 checks this) |
| The Mac's address changes | Executor cannot reach mirroir until the builder updates the EndpointSlice | DHCP reservation (MR1) |
| A mirroir app update rewrites the LaunchAgent | the listener loses the public address | the app's updates are off (`updateCheck: false`); the README's manual update keeps the public configuration |
| The firewall rules are missing while the LaunchAgent listens, for example after a macOS update or `pfctl -d` | any LAN device reaches mirroir's sign-in page; nothing gets further without a code generated on the Mac and entered on mirroir's sign-in page, then a grant | the owner accepted this (MR3). The job reloads the rules at boot and every 5 minutes, and checks that the loaded ruleset still references the anchor. If reloads keep failing, for example after a macOS update removes the anchor line from `/etc/pf.conf`, `UptimeKumaMonitorDown` fires. M0 checks the reload, the alert and the fallback |
| mirroir's author has not tested `auth approve` with a real browser or the LaunchAgent on a public port | the sign-in may fail | spike M2 runs after PR 2 and PR 2b; if it fails, the builder reverts PR 2 and PR 2b (PR 1 stays, since Home Assistant uses it) |
| Executor's egress now reaches Traefik | the policy lets Executor reach every route Traefik serves; a compromised Executor app could call any of them | protection is route by route: some routes sign users in at Traefik (the Authentik middleware, for example `apps/homepage/ingress.yaml`), others rely on the application's own sign-in. The policy's selectors limit the new egress to Traefik's pods on 443; the two CoreDNS rewrites are name configuration, not a limit. N7 checks that three unrelated destinations stay unreachable. It does not check authentication on Traefik routes |

Who holds phone access:

| Holder | Access |
| --- | --- |
| a local client with the serve token (Claude Code, Codex) | full |
| `p3-check`, during its window | full, after `auth access … everything` |
| each worker connection (later design) | full, after `auth access … everything` |
| a browser approved for the viewer | watch only, until the owner runs `auth access … everything` for it |

## Left to the builder

| Item |
| --- |
| The middlewares on the new Ingress |
| The Mac setup's steps, commands, checks and undo, meeting MR1–MR10, starting from the draft procedures |
| Where the Mac certificate's public half lives in Git |
| The README sections: Mac setup, the approve step, the one-session rule, the probe |
| The Home Assistant probe tool, for the owner's approval |
