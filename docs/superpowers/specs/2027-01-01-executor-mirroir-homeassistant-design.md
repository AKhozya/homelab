# Executor phase 3 addendum: mirroir and Home Assistant behind Executor

Date: 2027-01-01. Status: draft, for the owner's approval. Extends
[the phase 3 design](2026-12-31-executor-phase3-design.md), whose rules apply here unless this file says otherwise. The gates G1–G9, N5, N6 and the removal gate
are defined in the phase 3 plan, `~/.claude/project-plans/homelab/2026-12-31-executor-phase3.md`
(dotfiles), section "Gate procedures"; that copy is authoritative.
[`apps/executor/README.md`](../../../apps/executor/README.md) records the live state.

## Intent

The owner wants Executor to be the hub for every MCP server ("ideally executor is hub for all
MCPs", 2027-01-01). The phase 3 design kept two servers out: mirroir, because Executor apps cannot
start local processes, and Home Assistant, by the phase 2 decision. Both now move. The reason is
the planned worker hosts: an agent on a node should drive the iPhone and the house through the
same Executor URL the Mac uses.

## Decisions

| Decision | Who, when |
| --- | --- |
| mirroir and Home Assistant move into Executor | owner, 2027-01-01: "ideally executor is hub for all MCPs"; Home Assistant "3. yes" |
| mirroir is reached through the cluster's Traefik (option A): Traefik serves `iphone.h0melab.work` on the LAN with a Let's Encrypt certificate and forwards to mirroir's public mode on the Mac, which uses a self-made certificate; the Mac's firewall lets in only the cluster nodes | owner, 2027-01-01: "1. A" |
| Executor gets all of mirroir's tools, not a safe subset, and the Mac's `permissions.json` allows every tool | owner, 2027-01-01: "2. no" (to leaving the riskier tools out); "no I want that" (to: the file blocks typing) |
| Percy gets neither app | author's proposal, stated to the owner 2027-01-01 without objection |
| Home Assistant uses its built-in MCP Server integration (`/api/mcp`), not `ha-mcp` | author's call: `ha-mcp@0.1.6` ships a stdio build only, so Executor cannot reach it without building and hosting it |
| On the Mac, Claude Code and Codex talk to mirroir's LaunchAgent directly on loopback (`http://127.0.0.1:8765/mcp`, serve token), not through Executor, so the phone keeps working on the Mac while Executor is down. Other machines reach mirroir through Executor. `mac` does not get mirroir | owner, 2027-01-01: "Q1: yes" |
| Home Assistant: after its gates, the Mac drops its direct `homeassistant` registration and uses Executor | author's reading of "hub for all MCPs" and of the phase 3 removal gate |
| Every project on the Mac, in Claude Code and Codex, gets Home Assistant through `mac`, and the Mac's projects that switch mirroir off today (career-ops, religious_youtube, the home folder) get the loopback mirroir unless their switch is kept | owner, 2027-01-01: "Q2: yes" |
| mirroir gets no account-health probe; Home Assistant gets one | author's call: mirroir fails whenever the Mac sleeps, locks or closes iPhone Mirroring, so an hourly probe would alert on normal use. The owner sees a mirroir failure at the moment an agent needs the phone |

## Goals, non-goals, anti-goals

| Kind | Item |
| --- | --- |
| Goal | Claude Code and Codex on the Mac reach Home Assistant through Executor and mirroir through its LaunchAgent; later each worker host reaches both through its Executor connection |
| Goal | The phone is controlled by one process on the Mac (mirroir's LaunchAgent), not by one per agent session |
| Non-goal | Reaching the phone or the house from outside the LAN. Nothing new goes into the Cloudflare Tunnel |
| Non-goal | mirroir's viewer (`--viewer`) and its relay |
| Anti-goal | A LAN device other than the cluster reaching mirroir's port |
| Anti-goal | Losing a Home Assistant capability the Mac has today without the owner knowing (removal gate) |
| Anti-goal | A mirroir or Home Assistant grant that the owner did not approve |

## Approaches

mirroir (owner picked A on 2027-01-01):

| Option | How | Trade-off |
| --- | --- | --- |
| A, picked | Traefik in the cluster terminates TLS for `iphone.h0melab.work` with cert-manager's certificate and forwards over HTTPS to mirroir's public listener on the Mac, which serves a self-made certificate that Traefik pins | nothing to renew on the Mac; the Mac port is reachable only from the four nodes, which means from Traefik and from any pod whose policy allows LAN egress (Home Assistant's does); mirroir's sign-in still guards it. One extra hop, and mirroir sees every client as Traefik |
| B | mirroir serves a Let's Encrypt certificate itself; a job copies the renewed certificate to the Mac | a copy job that can fail silently; port open to the whole LAN |
| C | mirroir's relay | phone traffic passes a new third-party service |

Home Assistant:

| Option | How | Trade-off |
| --- | --- | --- |
| Built-in `/api/mcp`, picked | an `oauth2({ discover })` app against `https://ha.h0melab.work/api/mcp`, signed in as the owner's Home Assistant admin account | nothing to host; Home Assistant's own scoping (admin-only, read-only switch). Its tools differ from `ha-mcp`'s, so the owner accepts the difference at the removal gate |
| Host `ha-mcp` in the cluster | build `ha-mcp` from source with its HTTP entry, run it as a Deployment with a long-lived token, put an Executor key app in front | same single tool as today, but an unmaintained package (last release 2025-08-22) to build, pin and patch, and a second auth layer to add |

## mirroir

**On the Mac (owner runs each step):**

1. Reserve the Mac's wired address (`192.168.1.39` on 2027-01-01) in the eero app, so the cluster's Endpoint never goes stale.
2. Create an EC P-256 key and a self-signed certificate for `iphone.h0melab.work`, valid 10 years, in `~/.mirroir-mcp/tls/` (key mode 0600). The builder writes the script; the owner runs it.
3. `mirroir-mcp install-agent --public-url https://iphone.h0melab.work --public-port 8443`, then the `launchctl bootstrap` command it prints, and the Screen Recording and Accessibility grants for "mirroir serve". Port 8443 keeps 443 free and needs no root.
4. A pf anchor, loaded by a LaunchDaemon, that lets TCP 8443 in only from `192.168.1.127`, `.129`, `.126` and `.231` (the four nodes; Traefik's traffic leaves the node with the node's address). The builder writes it; the owner installs it with sudo.
5. `~/.mirroir-mcp/permissions.json` decides which tools the server exposes, locally and to Executor alike. On 2027-01-01 the owner asked for every tool ("no I want that", to: the file blocks typing), so it now reads `allow ["*"]`, `deny []`. Its `blockedApps` list still stops mirroir opening Wallet, Banking, Messages, Mail, Photos, Settings, Passwords, Health, Contacts, Notes, Phone and 1Password. `allow` and `deny` are read when the server starts.

**In the cluster (GitOps, one PR):**

| Object | Where | What |
| --- | --- | --- |
| Namespace `mirroir-proxy` | `apps/mirroir-proxy/` | holds only routing objects, no pods |
| Service (no selector) + EndpointSlice | same | `192.168.1.39:8443` |
| ServersTransport | same | `serverName: iphone.h0melab.work`, `rootCAs` from a ConfigMap holding the Mac's self-signed certificate (public material, not a Secret). No `insecureSkipVerify` |
| Certificate + Ingress | same | `iphone.h0melab.work`, `letsencrypt-prod`, the usual middlewares except the CSP and rate limit that would break MCP; `passHostHeader` stays on (mirroir answers 421 to any other Host) |
| Traefik NetworkPolicy | `infrastructure/controllers/traefik/networkpolicy.yaml` | egress to `192.168.1.39/32` TCP 8443 |
| Executor NetworkPolicy | `apps/executor/networkpolicy.yaml` | egress to the Traefik pods (namespace `traefik`, `app.kubernetes.io/name: traefik`) on their container port 8443. Blocky's wildcard sends `*.h0melab.work` to the Traefik nodes' LAN addresses, and the node rewrites that traffic to a Traefik pod before the policy is checked, so a rule naming the node addresses would not match. Today's rule excludes all private ranges |

No Blocky change: the wildcard `h0melab.work` entry already resolves `iphone.h0melab.work` to the Traefik nodes. Nothing goes into `cloudflared-config-secret.yaml`.

**Executor app `mirroir`:** `oauth2({ discover: "https://iphone.h0melab.work/mcp", tokenEndpointAuthMethod: "client_secret_basic" })`, hosts `["iphone.h0melab.work"]`, app account `service`. The secret client forces dynamic registration: mirroir fetches a client metadata document only from public addresses, and Executor is LAN-only (the same reason as Expo). Sign-in (G4a): the owner starts the connect in the dashboard and, at the same time, runs `mirroir-mcp auth approve` on the Mac and types its code into mirroir's page within 5 minutes. Then `mirroir-mcp auth access <grant-id> everything`, because a new grant may only look.

## Home Assistant

- **Owner, once:** add the "Model Context Protocol Server" integration in Home Assistant's UI, with "Expose all AI tools" on, "Require an administrator account" on, and read-only off (the Mac's `ha-mcp` token can call any service today).
- **Executor app `homeassistant`:** a key app (`secrets({...})`, the RevenueCat shape) that sends a long-lived access token of the owner's admin account as `Authorization: Bearer`, hosts `["ha.h0melab.work"]`, URL `https://ha.h0melab.work/api/mcp`. The Mac's `ha-mcp` uses the same kind of token today, so the power is unchanged. Spike H1 checks that `/api/mcp` accepts it. OAuth is the fallback, and it needs a risky change: Home Assistant would have to fetch Executor's client metadata document, but its policy blocks pod addresses (10/8) and says "Do not widen this". If H1 fails, the builder stops and the owner decides between widening Home Assistant's policy to the Traefik pods and dropping the move.
- **Network:** the Executor egress rule above covers it (through Traefik, which Home Assistant's NetworkPolicy already admits).
- **Probe:** the smallest read tool H1 finds, approved by the owner as in phase 3 ("Probe scope").

## Connections

| Connection | mirroir | Home Assistant |
| --- | --- | --- |
| `mac` | no (the Mac uses the LaunchAgent directly) | all tools, at G8 |
| `percy` | no | no |
| `monitor` | no | the probe tool only |
| worker hosts (later design) | decided then | decided then |

## Readers whose meaning changes

| Reader | Today | After |
| --- | --- | --- |
| Executor egress rule | public 443 only, 192.168/16 excluded | also the two Traefik LAN addresses on 443: every Executor app can now reach any `*.h0melab.work` service that Traefik serves on the LAN, not only these two |
| Traefik egress rule | in-cluster backends and the CP API | also the Mac on 8443 |
| `mirroir` in `~/.claude.json` (user scope) and Codex's config | every Claude Code session starts its own `npx mirroir-mcp`; Codex has none | replaced by an HTTP entry to the LaunchAgent on loopback with the serve token, in Claude Code and Codex; the serve token is a standing credential with no expiry, stored where each client reads it |
| `homeassistant` reach | homelab project only | every project, Claude Code and Codex (owner's "Q2: yes") |
| `homeassistant` in `~/.claude.json` (homelab project) | `npx ha-mcp` with a long-lived token | removed after the gate; the owner may revoke that token in Home Assistant |
| The Mac's power and lock state | matters only to the session driving the phone | decides whether any agent anywhere can drive the phone |
| `permissions.json` on the Mac | limits the local server | also limits every Executor caller |
| mirroir's server instructions (the "mirroir" block each session reads) | loaded by each session | Executor does not pass them on; agents read them through `get_skill` or the README. Spike M4 checks what agents see |
| The Optivide session, which drives the phone | starts its own mirroir | must not run while the builder cuts over; the builder messages it before and after |

## Order and gates

Home Assistant takes G1–G9 from the phase 3 plan. It goes first, since it needs no Mac setup. mirroir follows. First the Mac steps, the loopback switch for the Mac's clients (M3) and the cluster PR. Then G1–G5 on the check connection. G6–G9 wait for the worker-host design, because no connection gets mirroir until a worker host exists. G9's removal gate compares tool names, descriptions and schemas. For Home Assistant the lists differ by design, so the owner accepts each difference by name.

## Spikes

| Spike | Question | Passes if |
| --- | --- | --- |
| M1 | Does `serve` start with a self-signed EC certificate, and does Traefik reach it with the pinned root? | `curl` through `iphone.h0melab.work/mcp` gets mirroir's 401 with its `WWW-Authenticate` |
| M2 | Does mirroir accept Executor's dynamic registration with `client_secret_basic` and its callback, and does `auth approve` work in the owner's browser? Do screenshots come through Executor as images? | the Executor account shows connected; `describe_screen` returns the screen text; `screenshot` returns an image content block of the expected size. If the image is lost or cut, the builder stops and the owner decides |
| M3 | Do Claude Code and Codex on the Mac work against the LaunchAgent on loopback with the serve token, and does the old stdio server clash with it while both run? | a `describe_screen` from each client through loopback; the old registration goes before the LaunchAgent serves if they clash |
| M4 | What do agents see of mirroir's instructions through Executor? | recorded, and the README carries what is missing |
| H1 | Does Home Assistant's `/api/mcp` take a long-lived token as a Bearer, through Executor, and which tools does it list? | the account check passes, a read call returns states, the tool list is recorded |
| N7 | Does the new Executor egress rule let Executor reach `https://ha.h0melab.work` and `https://iphone.h0melab.work`, and nothing else new? | both answer from a throwaway pod with Executor's labels; a call to another `*.h0melab.work` host also answers (expected: the rule is per Traefik, not per host) and is recorded |

## Risks

| Risk | Consequence | Handling |
| --- | --- | --- |
| Any agent with `mac` (or a future worker connection) can drive the phone with every tool, typing included (only `blockedApps` limits which apps open), and neither Executor nor mirroir asks before an action | a message sent or a purchase made by an agent | the owner's choice ("2. no"); the calling agent's own permission checks remain (Claude Code auto mode, Codex's auto-reviewer on `call`/`execute`) |
| The Mac's address changes | mirroir down until the EndpointSlice is updated | DHCP reservation (Mac step 1) |
| mirroir's author has not tested `auth approve` with a real browser or the LaunchAgent on a public port | the sign-in may fail | spike M2 before any cluster change is kept |
| The new Executor egress reaches every LAN Traefik host | a compromised Executor app could call internal services | acceptable: those services keep their own auth; the rule names only the two Traefik addresses on 443 |

## Left to the builder

The middlewares on the new Ingress; the exact pf anchor and LaunchDaemon; the README sections
(Mac setup, the approve step, the probe); where the self-signed certificate's public half lives
in Git; the Home Assistant probe tool.
