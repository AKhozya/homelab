# Executor phase 3 addendum: mirroir and Home Assistant behind Executor

Date: 2027-01-01. Status: draft, for the owner's approval. Extends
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
| mirroir gets no account-health probe; Home Assistant gets one | author's call: mirroir fails whenever the Mac sleeps, locks or closes iPhone Mirroring, so an hourly probe would alert on normal use |

## Goals, non-goals, anti-goals

| Kind | Item |
| --- | --- |
| Goal | On the Mac, Claude Code and Codex reach Home Assistant through Executor and mirroir through its LaunchAgent |
| Goal | Later, each worker host reaches both through its Executor connection |
| Goal | One process on the Mac, mirroir's LaunchAgent, controls the phone, not one process per agent session |
| Non-goal | Reaching the phone or the house from outside the LAN. Nothing new goes into the Cloudflare Tunnel |
| Goal | The owner watches and drives the phone from any LAN machine's browser at `https://iphone.h0melab.work/viewer/` (mirroir's live viewer) |
| Non-goal | mirroir's relay, and its VNC port from other machines (it stays on the Mac's loopback) |
| Anti-goal | A LAN device other than the four cluster nodes reaching mirroir's port |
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
- The Mac's firewall admits only the four node addresses. Traefik's traffic leaves with a node address, and so does the traffic of any pod whose policy allows LAN egress (Home Assistant's does). mirroir's sign-in still guards the port.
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

**On the Mac.** "Order and gates" below sets the order in which these steps run. Each step names who does it.

1. The owner reserves the Mac's wired address (`192.168.1.39` on 2027-01-01) in the eero app, so the cluster's
   Endpoint never goes stale.
2. The builder writes and the owner installs the firewall, before anything listens. A LaunchDaemon loads a pf anchor at boot that:
   - admits TCP 8443 only from `192.168.1.127`, `.129`, `.126` and `.231`, the four node addresses;
   - blocks TCP 8443 from every other IPv4 and IPv6 source.

   The builder writes the anchor and the LaunchDaemon, and picks how they load without editing
   `/etc/pf.conf`, which macOS updates can replace. The owner installs them with sudo. The check,
   with a test listener on 8443, must show:
   - a node connects;
   - the NAS (`192.168.1.136`) and another LAN device cannot, over IPv4 or IPv6;
   - the rule is still active after a reboot.
3. The owner creates an EC P-256 key and a self-signed certificate with the DNS SAN `iphone.h0melab.work`, valid
   10 years, in `~/.mirroir-mcp/tls/` (key mode 0600). The builder writes the script; the owner runs it.
4. The owner already runs mirroir's menu bar app (`/Applications/mirroir.app`, 0.58.1) and the
   loopback-only LaunchAgent it installed (2027-01-01 01:23: `serve --port 8765 --viewer`,
   `RunAtLoad` true, `KeepAlive` on failure; it listens on 127.0.0.1:8765, 8766 and 5901). The app
   is the one install to keep: it updates itself and its agent ("Update to" in its menu), and its
   Permissions window edits `permissions.json`. The `npx` copies serve only the command line
   (`auth approve`, `auth access`).
   Before replacing it:
   - the builder saves a copy of `~/Library/LaunchAgents/dev.mirroir.serve.plist`;
   - the builder records that the job is loaded and running;
   - the owner unloads it (`launchctl bootout gui/$(id -u)/dev.mirroir.serve`);
   - the owner checks that nothing listens on those ports, so the new configuration cannot start
     before the firewall check.
   The owner runs `mirroir-mcp install-agent --public-url https://iphone.h0melab.work --public-port 8443 --viewer`. Instead of the
   `launchctl bootstrap` command it prints, the owner installs the builder's start mechanism (M0). Grant Screen Recording and Accessibility to "mirroir serve".
   Port 8443 keeps 443 free and needs no root.

   The LaunchAgent must never serve without the firewall. The builder designs the mechanism (spike M0);
   the design fixes only what it must do:
   - No login, at any time, starts the listener on its own. This includes a login after an earlier
     boot in which the firewall loaded and the listener ran.
   - A root process starts the listener only after it has loaded the anchor and checked that its rules
     are active. It also covers a login that comes after boot, and a listener it stopped earlier.
   - If the rules go away while the listener runs, the root process stops the listener within 60 seconds:
     at most 30 seconds until its next check, plus the time to stop.

   Only a root process can remove pf rules, so the listener can be open without them for at most
   60 seconds after such a change. The owner accepts that window by approving this design.

   M0's acceptance checks. "From a node" means a TCP connection to `192.168.1.39:8443` from
   worker-node; "from outside" means the same from the NAS (`192.168.1.136`), which the firewall
   does not admit:
   - after a boot with the anchor in place and a login: from a node, mirroir answers the TLS
     handshake; from outside, the connection times out or is refused;
   - after that, a reboot with the anchor broken on purpose, and a login: nothing answers, from a
     node or from outside;
   - with the listener serving, the owner flushes the anchor with sudo: within 60 seconds nothing
     answers, from a node or from outside;
   - after the owner restores the anchor: from a node, mirroir answers again; from outside, the
     connection still fails;
   - the replaced loopback job does not come back on its own after a reboot and login (its old plist
     with `RunAtLoad` is gone or disabled);
   - the app's own start at login, and its "Update to", which replaces the app and its background
     agent, do not start a listener around the mechanism or drop `--public-url`. The builder reads
     what an update writes before trusting it. If an update bypasses the mechanism or drops `--public-url`, the builder sets
     `updateCheck` to `false` in mirroir's configuration, and the README gives the update steps by
     hand through the mechanism.

   If M0 fails, the owner removes the new mechanism, restores the saved plist, loads it, and checks
   that 127.0.0.1:8765 and the viewer on 127.0.0.1:8766 answer again, so the Mac keeps its working
   loopback setup.
5. `~/.mirroir-mcp/permissions.json` decides which tools the server offers, to local clients and to
   Executor alike. On 2027-01-01 the author set it, at the owner's request, to `allow ["*"]`, `deny []`. Its `blockedApps` list still
   keeps mirroir from opening these apps:

   | Blocked apps |
   | --- |
   | Wallet, Banking, Messages, Mail, Photos, Settings |
   | Passwords, Health, Contacts, Notes, Phone, 1Password |

   mirroir reads `allow` and `deny` when it starts, and `blockedApps` and `askApps` on every call.
6. The builder switches the Mac's clients to the LaunchAgent (spike M3). The app's **Connect**
   adds a `mirroir` entry to a client that has none, so the builder removes the old entry first. If
   M3 shows that Connect's entry reaches the LaunchAgent on loopback, the builder uses Connect.
   Otherwise the builder writes the entries by hand:
   - Claude Code: the user-scope `mirroir` entry becomes an HTTP server at `http://127.0.0.1:8765/mcp`
     with the serve token;
   - Codex: the same entry in its config.

   The builder also removes `mirroir` from the `disabledMcpServers` of the three projects that
   switch it off today (career-ops, religious_youtube, the home folder). If the owner asks to keep
   one switched off, the builder leaves that project as it is. Before the switch, the builder records both clients' entries (Claude Code's `mirroir`
   entry, and the fact that Codex has none) and each project's `disabledMcpServers`. After it, the
   builder checks each of the three projects against its approved setting: a new session lists
   mirroir where it is on, and does not list it where the owner kept it off. If either client fails its M3 check, or
   mirroir must go back to the old path for another reason:
   1. the builder restores both clients to the recorded state (Claude Code's entry back, Codex's
      entry removed) and each project's recorded `disabledMcpServers`;
   2. the owner removes or disables the public start mechanism, so nothing restarts the public
      listener after a reboot or a firewall recovery;
   3. if M3 has not shown that the two servers run together safely, the owner stops the LaunchAgent
      before any session starts the old server, and keeps the saved loopback job unloaded. The viewer
      then stays off until the owner chooses which server to keep;
   4. the builder confirms that a new Claude Code session drives the phone through the old entry;
   5. if the public configuration replaced the owner's loopback job, and M3 showed that it runs
      safely beside the old server, the owner restores the saved loopback plist and checks its
      listeners and viewer, as in M0's failure path.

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
is LAN-only, the same reason as Expo.

Sign-in (G4a):

1. The owner starts the connect in the dashboard.
2. At the same time, the owner runs `mirroir-mcp auth approve` on the Mac and types its code into
   mirroir's page within 5 minutes.
3. The owner runs `mirroir-mcp auth access <grant-id> everything`. A new grant can only read the
   screen until then.
4. The owner checks with `mirroir-mcp auth list` that the grant shows `everything`.

**Backend certificate renewal.** The certificate expires 10 years after step 3. The builder adds
the expiry to the deadlines table in `docs/HOMELAB_ANALYSIS.md`. To replace it, or if the Mac
loses its key:

1. Create the new key and certificate beside the old ones.
2. Add the new certificate to the ServersTransport's ConfigMap, next to the old one, and merge.
3. Point the LaunchAgent at the new files and restart it.
4. Remove the old certificate from the ConfigMap.

If the Mac loses the key, the owner does step 3 at once, so Executor cannot reach the phone until
step 2 merges.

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
3. mirroir, Mac steps 1–3. Before step 4, the builder messages the Optivide session and the
   owner closes every session that runs the old stdio mirroir. The owner then confirms that no
   stdio server is left: every remaining mirroir process must be the LaunchAgent's
   (`mirroir serve.app`), which step 4 unloads. No session starts until step 6 has changed the
   registrations, so only one server exists during the switch. M3 alone starts an old server next
   to the LaunchAgent, on purpose.
4. mirroir, Mac step 4 with M0, then at once step 6 with M3, then step 5. M3 decides whether the old stdio
   server and the LaunchAgent can run together; until it passes, no session may start the old server.
5. mirroir, PR 2 and PR 2b with M1, then M2 and M4 on `p3-check`, then M5 and M6 (the viewer).
6. mirroir, G1–G5 on `p3-check`. G6–G9 wait for the worker-host design, because no connection gets
   mirroir until a worker host exists.

The builder adds each app to `p3-check` when its first authenticated spike starts (H1, M2) and removes it at the end of G5, or at once if a spike or gate fails. M6 is the exception: if the viewer fails, agent steps may go on once no viewer can show the phone:
1. the owner revokes every viewer grant (`mirroir-mcp auth revoke`);
2. the owner checks that each open viewer page stopped within 5 seconds;
3. if a page still streams, or any of M6's limits failed (a watch-only click acted, or a click acted
   during an agent's call), the owner stops the LaunchAgent, reinstalls it without `--viewer`, and
   checks that the old page stays dead and a new viewer sign-in fails;
4. the builder records the failure and the mirroir version.

If a step fails, the builder reverts only that step's change:

| Step | Revert |
| --- | --- |
| PR 1 | revert the PR |
| Home Assistant, before G9 (the Mac's `ha-mcp` still works) | remove the app from every connection; revert the probe, its push token and the monitor grant in one PR; delete the push monitor and the app; the owner deletes the `executor` token and, if no other client uses it, the integration |
| Home Assistant, after G9 | first the owner creates a new token for `ha-mcp`, the builder re-adds the direct `homeassistant` entry, and a new session proves it reads states. Only then the builder takes the steps of the row above |
| PR 2, PR 2b | revert the PRs. The LaunchAgent keeps serving the Mac's clients on loopback. If it must stop too, follow the recovery in Mac step 6 first |
| Mac step 6 | the full recovery procedure in Mac step 6 |

## Spikes

| Spike | Question | Passes if |
| --- | --- | --- |
| N7 | Does PR 1 let Executor reach the two names through Traefik, and still not reach three unrelated private destinations? | From the Executor pod (`kubectl exec`, which the owner approves): name lookups, one HTTPS fetch, and TCP connection attempts with a 5-second timeout. Before the merge: both names fail to resolve; the negative controls below fail. After it: both names resolve to Traefik's ClusterIP; `https://ha.h0melab.work` answers with a valid certificate; the negative controls still fail. Negative controls, each a TCP connection attempt: a node's SSH port (`192.168.1.129:65300`), the NAS (`192.168.1.136:443`), and vmsingle's ClusterIP on its service port. A control fails only if the connection times out or is refused; a completed TCP handshake counts as an answer, even if the application then rejects the request. If a control answers before the merge, the baseline is wrong and the builder stops to find why. If one answers only after, the builder reverts PR 1. N7 does not test isolation between Traefik hosts: any host Traefik serves is reachable, which the Risks table accepts |
| M1 | Does `serve` start with the self-signed EC certificate, and does Traefik verify it? | After PR 2, with the test certificate: `curl https://iphone.h0melab.work/mcp` from the LAN fails, and Traefik's log names a certificate verification error for this backend (not a refused or timed-out connection). After PR 2b: the same request gets mirroir's 401 with its `WWW-Authenticate` |
| M2 | Does mirroir accept Executor's dynamic registration with `client_secret_basic` and its callback, does `auth approve` work in the owner's browser, and do screenshots come through? | the Executor account shows connected; `auth list` shows the grant with `everything`; `describe_screen` returns the screen text; `screenshot` returns an image content block of the expected size; one input, `press_home` on the Home Screen, succeeds. If Executor omits or truncates the image, or mirroir refuses the input, the builder stops and the owner decides |
| M0 | Does the firewall mechanism meet Mac step 4's rules? | every acceptance check in Mac step 4 passes. If any fails, the owner stops the public listener, removes the start mechanism, and restores the saved loopback configuration (M0's failure path); the builder goes no further with mirroir |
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
| The Mac's address changes | Executor cannot reach mirroir until the builder updates the EndpointSlice | DHCP reservation (Mac step 1) |
| A mirroir app update rewrites the LaunchAgent | the listener starts without the firewall check, or loses the public address | M0 checks the update path; if it bypasses the mechanism, updates stay manual (`updateCheck: false`) |
| The firewall is off while the LaunchAgent listens | any LAN device reaches the sign-in page | a root process starts the listener only after the firewall loads, and stops it within 60 seconds if the rules go (Mac step 4, M0) |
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
| The pf anchor, the LaunchDaemon and how they load |
| Where the Mac certificate's public half lives in Git |
| The README sections: Mac setup, the approve step, the one-session rule, the probe |
| The Home Assistant probe tool, for the owner's approval |
