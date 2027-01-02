# Networking map

## Ingress
- **Traefik** (`traefik` ns, chart in `infrastructure/controllers/traefik/release.yaml`) handles all `*.h0melab.work` via K8s `Ingress` (class=traefik); no IngressRoute CRDs in use. Exception: Cloudflare serves `percy.h0melab.work` directly as a Worker custom domain
- **Cloudflare Tunnel** (`cloudflare-tunnel` ns) — outbound-only, zero inbound router ports; see topology below
- **Blocky DNS** (`blocky` ns, `apps/blocky/`) — 2 pods, one each on W1 and W2, answer LAN DNS on hostPort 53 at the node addresses (.129, .126). The `blocky-dns` Service is ClusterIP. Blocky serves **LAN clients only** — nodes + CoreDNS use public DNS (circular-dep break, see DNS chain)
- **RustDesk** (`rustdesk` ns, `apps/rustdesk/`) — self-hosted remote desktop (hbbs rendezvous + hbbr relay, 1 pod/2 containers). Single mixed-protocol LB Service `rustdesk` on 21115/TCP, 21116/TCP+UDP, 21117/TCP. The pod is pinned to **W1**, so under servicelb ETP=Local only **192.168.1.129** serves it, and clients use .129.
  - **LAN and WARP only**: 21116/UDP is mandatory, and a Cloudflare Tunnel public hostname cannot carry UDP. Remote clients come in over Cloudflare WARP through the cloudflared pod.
  - NP: ingress only from `192.168.1.0/24` (ETP=Local preserves the LAN source) or the `cloudflare-tunnel` ns; deny-all egress (nothing upstream is needed, and it limits CVE-2026-30784 UDP reflection).
  - **`-k _` is NOT full auth**: in the master source it checks the key only on the TCP `PunchHoleRequest` (connect-to-peer) path. Registration (`RegisterPk`) and the `PunchHoleSent`/`LocalAddr` reflection handlers take no key. Maintainer commit `80d3a505` only disabled UDP `PunchHoleRequest` and does NOT stop reflection, so building master is no fix. The reachability limits and deny-all egress above contain it.
  - Client key: the `Key:` line in `kubectl logs -n rustdesk deploy/rustdesk -c hbbs --tail=-1`
- **Executor** (`executor` ns, `apps/executor/`) — MCP gateway on port 4400. The Mac reaches `executor.h0melab.work` through the LAN Ingress. It has no Cloudflare Tunnel hostname: Percy's Worker reaches the Service through the Workers VPC Service `executor` on the homelab tunnel, and that traffic skips Cloudflare Access. NP ingress: the `traefik`, `cloudflare-tunnel` and `uptime-kuma` namespaces on TCP 4400. NP egress: TCP 443 to public addresses, and TCP 443 to Traefik's pods, which serve the two LAN-only names CoreDNS points at Traefik (step 4 of the DNS chain). The VPC Service lives in the Cloudflare account, not in Git; its name, host and port, and the monthly check, are in `apps/executor/README.md`
- **warp-beacon** (`rustdesk` ns, `apps/rustdesk/beacon-*.yaml`) — Cloudflare Zero Trust managed-network TLS beacon: `nginx-unprivileged` with a 10-yr self-signed cert on **192.168.1.129:18443** (same W1 ETP=Local pin). WARP clients probe it on network change, match the SHA-256 pinned in the ZT `home-lan` managed network → "Home LAN - direct" profile (tunnel nothing at home); unreachable away → Default profile (tunnel `.129/32`). NP: ingress 8443/TCP from LAN only, deny-all egress — **deliberately not tunnel-reachable** (off-LAN detection must fail). Cert rotation = coordinated event: subPath mounts don't hot-reload AND the dashboard fingerprint must change in the same window.
- **CoreDNS** `10.43.0.10` cluster-internal (`infrastructure/coredns/`, coredns-ha DaemonSet). K3s runs with its own CoreDNS disabled (`k3s_disable` in `node-maintenance/ansible/group_vars/control_plane.yml`), and Flux owns the objects. Keep that setting: without it K3s installs a second CoreDNS. If the cluster has no DNS, Flux cannot fetch the repo; break-glass: `kubectl apply -k infrastructure/coredns/`

## Service endpoints
| Service | Endpoint | Used by |
|---------|----------|---------|
| Postgres pooler (PgBouncer, transaction mode) | `main-postgres-rw-pooler.databases.svc:5432` | linkwarden, paperless-ngx, mealie (verified 2026-10-02 from live specs and pooler login logs). Each app's SOPS env Secret holds the host; check with `sops -d <app secret> \| grep -o 'main-postgres-rw[a-z-]*'` |
| Postgres direct | `main-postgres-rw.databases.svc:5432` | immich server (its startup advisory lock fails under transaction pooling), authentik (server and worker; the Secret names the pooler, but a Deployment `env` entry overrides it), blocky (query log), the wait-for-database init containers of mealie and immich, the backup and extension Jobs |
| MySQL HAProxy | `main-mysql-haproxy.databases.svc:3306` | uptime-kuma, home-assistant, pricebuddy |
| Redis HA master (static) | `redis-replication-master.databases.svc:6379` | paperless, blocky, immich |
| Redis HA Sentinel | `redis-sentinel-sentinel.databases.svc:26379` | operator-internal failover only; no direct app clients |
| CouchDB | `couchdb-couchdb.databases.svc:5984` | obsidian (LiveSync via Cloudflare Tunnel) |

## Traefik middlewares
Defined in `traefik` ns, in `infrastructure/configs/traefik-middlewares/` (applied by `infrastructure-configs`, after the Traefik chart installs the Middleware CRD); referenced as `traefik-<name>@kubernetescrd`:
`csp-strict-enforced`, `csp-inline-enforced`, `csp-permissive-enforced`, `rate-limit-standard`, `rate-limit-high-frequency`, `redirect-https`, `security-headers`, `authentik-forward-auth`

CSP tiers are **enforced-only**, with no `report-uri`. Tiers, membership and how to verify: [apps.md](apps.md).

The `monitoring` namespace has its own set (`csp`, `rate-limit-standard`, `redirect-https`, `security-headers`) for the kube-prometheus-stack ingresses, next to `alertmanager-basic-auth`. Three of them differ from the ones above:

| Middleware | Here | In `monitoring` |
|---|---|---|
| `rate-limit-standard` | 300 requests a minute | 100, on purpose |
| `csp` | see the tiers in [apps.md](apps.md) | allows `unsafe-eval` |
| `security-headers` | HSTS with `includeSubDomains` and `preload` | HSTS without them |

## NetworkPolicy invariants
- NP on every ingress + every cross-ns egress (live count: HOMELAB_ANALYSIS.md; gap-finder: [`k8s-diagnostics`](../../agents/skills/k8s-diagnostics/SKILL.md))
- Default-deny implicit per-ns where an NP exists with empty ingress
- **Container port (NOT service port)** in NP `ports:`
- Dual access (internal + Cloudflare Tunnel) = 1 Traefik Ingress + 1 hostname row in `cloudflared-config-secret.yaml`, and 2 `from` rules in the app's NP (`traefik` ns, `cloudflare-tunnel` ns)
- **allow-dns-egress** = Kustomize Component (`apps/components/allow-dns-egress/`); pod-selector excludes Jobs (`batch.kubernetes.io/job-name DoesNotExist`) so Jobs don't silently inherit DNS egress
- The mealie Job has no NP of its own, by design: its label (`app: mealie-user-provision`) matches no policy, so its egress is open
- These Jobs and CronJobs have an egress NP of their own:

  | NP | Pod selector |
  |---|---|
  | `audiobookshelf-init-egress` | `batch.kubernetes.io/job-name=<job>` |
  | `immich-vm-heal-egress` | `app.kubernetes.io/name: immich-vm-heal` |
  | `cloudflared-route-sync-egress` | `app.kubernetes.io/name: cloudflared-route-sync` |

## Cloudflare Tunnel
- Central config: `infrastructure/configs/cloudflare/cloudflared.yaml` + SOPS Secret `cloudflared-config-secret.yaml` (source of truth for external hostnames). **New external app = the hostname in both keys of that Secret, NOT a 2nd Ingress**: cloudflared sends `config.yaml` to Cloudflare, and the hourly route check compares `tunnel-config.json`. If the two lists differ, the pre-commit hook `tunnel-hosts` refuses the commit. It needs the SOPS key, so it checks nothing in CI or on a machine without the key.
- Externally exposed (verified 2026-12-24 from SOPS; re-derive: `sops -d infrastructure/configs/cloudflare/cloudflared-config-secret.yaml | grep hostname`): authentik, couchdb, audiobooks, linkwarden, stirling, mealie, paperless, immich
- Config sync via `PUT /accounts/{acct}/cfd_tunnel/{tunnel}/configurations` from the SOPS Secret. The account and tunnel IDs are in Secret `cloudflare-tunnel-mgmt-token`.

  | If | Then |
  |---|---|
  | a cloudflared pod starts | its init container sends the routes to Cloudflare |
  | that send fails after its retries | cloudflared starts with the routes stored at Cloudflare, and `CloudflareRoutesNotSent` warns. A removed hostname can still be public |
  | the hourly CronJob `cloudflared-route-sync` (`infrastructure/configs/cloudflare/route-sync/`) finds a difference between Cloudflare and Git | its run fails, and `JobFailed` warns every hour until they match. The job writes only if `SYNC_WRITE` is `"true"`, and the manifest does not set it |
  | a route change merges | wait until Flux applies the Secret, then delete one cloudflared pod. The next hourly run must log `in sync` |

- Mgmt token in `cloudflare-tunnel-mgmt-token` Secret: API token `homelab-tunnel-routes`, Cloudflare Tunnel Edit on one account only. Expiry tracked in [SECRETS_ROTATION.md](../SECRETS_ROTATION.md)
- Traffic path gotcha: tunnel hops `cloudflared → Service` directly — Traefik middlewares (CSP/headers/rate-limit) apply to the **internal path only**; external visitors get Cloudflare WAF + whatever the app itself sets (see ARCHITECTURE.md traffic flow)

## LAN

| Item | Value |
|---|---|
| Gateway | the eero at 192.168.1.1 ([runbook](../runbooks/lan-router-eero-migration.md)) |
| ISP router (ZTE) | off. The operator keeps it for rollback |
| DHCP pool | .20 to .99; the eero's leases last 4 hours |
| DNS the eero provides | .129 (cluster Blocky) and .127 (CP Blocky fallback), custom DNS in the eero app |
| Node addresses | static on each node: CP .127, worker-node .129, worker-node-2 .126, immich-vm .231. Ansible writes the file from `static_ipv4` in host_vars (hardening role, tag `networkd-static`). The eero also reserves each address by MAC |
| NAS address | .136 by DHCP, a 4-hour lease from the eero |
| NAS reservation | the eero reserves .136 for the NAS |
| eero network | one network, `z3us`: Cupboard is the gateway (ONT on port 2, the MS308 switch on port 1); Office and Living Room connect to the gateway by cable through the MS308 |

**eero settings** (read in the eero app 2026-11-15):

| Setting | Value | Why |
|---|---|---|
| DHCP & NAT | Manual IP, 192.168.1.0/24, pool .20 to .99 | 80 addresses cover about 40 devices. The fixed addresses are outside the pool |
| DNS | custom: IPv4 .129 and .127; IPv6 primary `<eero private range>::53`, the CP's address; IPv6 secondary empty | only the CP Blocky fallback answers over IPv6. A public server in either IPv6 field lets devices skip Blocky |
| Local DNS caching | off | if on, the eero answers DNS itself, and Blocky logs every query as the eero's |
| IPv6 | on since 2026-11-15 | the eero announces its private range (30-day lifetime), the ISP's /64 and the one IPv6 DNS server above. It blocks unsolicited inbound IPv6 by default. A change to IPv6 or DNS settings restarts the network for about 3 minutes. Controls and test results: [ipv6-enablement](../runbooks/ipv6-enablement.md) |
| IPv6 firewall rules | none | a rule opens one port to the internet on one IPv6 address of one device |
| UPnP | off | it lets any LAN device open an inbound port with no login. With it off, no device answers UPnP discovery, and PCP and NAT-PMP are refused (checked 2026-11-15), so no app can open an IPv6 port either. If a console reports a strict NAT type, weigh that before you turn it back on |
| SQM | on | the 500 Mbit line measures 487 Mbit/s from a wired node with SQM on. No test with SQM off has run |
| Encryption | 2.4 GHz WPA2; 5 GHz WPA2 + WPA3 (Hybrid); 6 GHz WPA3 | older smart-home devices use 2.4 GHz. If a device fails to join on 5 GHz, set 5 GHz back to WPA2 |
| Thread | on, with keychain syncing | the household's smart-home devices may use it |
| Client steering | on | — |
| eero Simple Setup, Dynamic DNS, Guest Wi-Fi | off | no current use |
| Amazon Connected Home | state not read | the operator does not use it |

## DNS chain
1. LAN client → port 53 on the DNS servers the eero hands out: the two IPv4 entries by DHCP, and the one IPv6 entry in its router adverts (table below). macOS asks the IPv4 servers first
2. Blocky checks ACL → cache → upstream (DoH: Cloudflare Security + Quad9)

| eero DNS entry | Address | Server |
|---|---|---|
| primary | 192.168.1.129 | cluster Blocky |
| secondary | 192.168.1.127 | **CP Blocky fallback** |
| IPv6 primary | `<eero private range>::53` | **CP Blocky fallback** |

**CP Blocky fallback** (role `blocky_fallback`): a systemd service on the CP, outside Kubernetes. LAN clients use the fallback if cluster Blocky on .129 fails (W1's Blocky pod or its hostPort rules).

| Fact | Value |
|---|---|
| Config | derived from `apps/blocky/config.yml` on every node-config run: same lists, allowlists, `customDNS`. Drops Redis, the Postgres query log, `clientLookup` and metrics |
| Query log | a daily csv file in `/var/log/private/blocky-fallback`, kept 7 days. Alloy ships it to Loki as `{job="blocky-fallback"}`, which Loki keeps 7 days |
| Guard | the run fails if `blocking.clientGroupsBlock` has a key other than `default`, because the fallback cannot match client names |
| Safety | `blocky validate` gates each new config; an invalid one leaves the old config running |
| Version | `blocky_fallback_version` in the role defaults; Renovate bumps it 7 days after release, separately from `spx01/blocky` |
| Alerts | `BlockyFallbackDown`, `BlockyFallbackNoUpstream`, `BlockyFallbackProbeMissing`, `BlockyFallbackV6Down`, from a 1-minute DNS probe (`blocky_fallback.prom`). The same probe reads the routers' adverts: `BlockyIPv6DNSBypass` fires if one announces another IPv6 DNS server, `BlockyFallbackRAProbeBlind` if it hears none for an hour |
| Not covered | a valid config change that resolves wrongly reaches both copies within one sync |
3. Nodes (containerd, system) → systemd-resolved → **public DNS 1.1.1.1 / 9.9.9.9** — **NOT blocky** (breaks the node→blocky→K3s pod networking circular dep at boot). resolved stays uplink-mode (real IPs, not 127.0.0.53); networkd `UseDNS=no` drops the DHCP/RA-supplied blocky DNS, a resolved global drop-in supplies public.
4. Cluster pods → CoreDNS (`10.43.0.10`). Two exact `rewrite` rules answer `ha.h0melab.work` and `iphone.h0melab.work` with Traefik's ClusterIP, for Executor (`apps/executor/README.md` "Network"). Other `*.h0melab.work` names resolve through public DNS as before. `forward . /etc/resolv.conf` → node resolv.conf (= public, per step 3). Pods snapshot resolv.conf at creation → `rollout restart ds/coredns-ha` after any node-DNS change. coredns-ha is a **DaemonSet** — a node-local replica on every node except immich-vm, whose taint it does not tolerate (a soft topologySpread kept skewing; a node with 0 local replicas + VXLAN issue = total pod-DNS loss there). PDB `minAvailable: 1` + updateStrategy `maxUnavailable: 1`.
5. Mac per-domain resolver `/etc/resolver/h0melab.work` sends `*.h0melab.work` lookups to Blocky (.129, .126), bypassing VPN-pushed public DNS. Blocky's A answers (`customDNS` in `apps/blocky/config.yml`):

   | Queried name | Blocky's A answer |
   | --- | --- |
   | `h0melab.work` and its subdomains | 192.168.1.129, 192.168.1.126 |
   | `percy.h0melab.work` and its subdomains | Cloudflare's IPs: Percy is a Cloudflare Worker custom domain |

**Blocky `connectIPVersion: v4` stays while the pod network is IPv4-only.** The dual-stack rebuild is deferred ([HOMELAB_ANALYSIS.md](../HOMELAB_ANALYSIS.md)); look at this setting again then. Blocky pods can't initiate v6; v4-only DoH upstreams cover all needs.

**Blocky config** is plain text in `apps/blocky/config.yml`; its comments give the reason where a setting needs one. The SOPS Secret `apps/blocky/credentials-secret.yaml` holds only the Redis password and the query-log DSN, which the config reads with `file:` (Blocky v0.31+).

## UFW firewall (post-reboot drift gotcha)
At boot, kube-proxy, flannel and fail2ban write netfilter rules while UFW's `iptables-restore` runs, which can leave UFW chains (typically `ufw6-*`) missing. Every node runs `ufw-heal-post-k3s.service` (oneshot, after `k3s-wait-ready.service`): it creates each missing chain, then reloads UFW (`node-maintenance/ansible/roles/firewall/files/ufw-heal-post-k3s.sh`). If the heal's recovery runs `ufw-init flush-all`, the flush removes kube-proxy's jumps from built-in chains. Phase H then polls kube-proxy's jumps for up to 75 s. If a read confirms a missing jump and more than 10 s remain both in the 75 s and before the script deadline, phase H can delete that family's mangle canary to request a kube-proxy full sync (phases in `node-maintenance/README.md`). At each delete, phase H tries to write `/run/ufw-heal-kube-proxy-resync` under a lock. If the lock stays busy for 2 s, it logs the failure, keeps the previous stamp and continues. The CP's ClusterIP heal reads that stamp after it confirms a wedge, if the cap and the cooldown permit a restart:

| If | The heal |
|---|---|
| `ip` lists no IPv4 default route on `LAN_IFACE`, or fails, right after the wedge or again before the state write | ends the run without a restart, and writes no state or metric. If `LAN_IFACE` is set, the watchdog requires `ip` to list an IPv4 default route on that interface. If `LAN_IFACE` is unset (no `/etc/default/clusterip-heal-cp`), a route on any interface counts |
| the stamp is missing, invalid, from the future or older than 90 s | skips the second probe and goes to the second route check |
| the stamp is under 40 s old | waits for it to reach 40 s, reads it again after each wait, and stops waiting after 75 s in total |
| a wait fails | skips the second probe and goes to its usual restart checks |
| otherwise, after the wait or at once for a stamp 40-90 s old | probes once more |
| that probe is healthy | ends the run without a restart |
| that probe fails | goes to the second route check |
| the second route check passes | saves the restart count, saves evidence, and restarts K3s. If the count save fails, it skips the restart. If an evidence save fails, it still restarts |

| Evidence item | Value |
|---|---|
| path | `/var/log/node-maintenance/clusterip-heal-cp/<UTC yyyymmddTHHMMSSZ>[-1 to -9]/`, group `adm` (directories 2750, files 0640). The suffix appears only if the name exists |
| contents | up to 5000 lines of the K3s journal of the boot, and the output of `iptables-nft-save`, `ip6tables-nft-save`, `iptables-legacy-save` and `ip6tables-legacy-save` |
| retention | the heal keeps the new set and the 4 newest other sets. If pruning reaches its 5 s budget, a later run retries the remaining removals |

| Item | Value |
|---|---|
| metric | `ufw_chains_healthy` (textfile collector) |
| if `UfwChainsUnhealthy` fires | `sudo systemctl start ufw-heal-post-k3s.service`, then `sudo systemctl start ufw-state-metric.service` |

## TLS / certs
- **cert-manager** with Cloudflare DNS-01 challenge
- One Certificate per ingress hostname, in the namespace that serves it (for example `authentik/authentik-tls`, `databases/couchdb-tls-cert`, `monitoring/grafana-tls`); no wildcard certificate. Two more (`main-mysql-ca-cert`, `main-mysql-ssl`) are MySQL's internal TLS.
- HSTS via `traefik-security-headers@kubernetescrd` — `max-age=31536000; includeSubDomains; preload` (customResponseHeaders, not Traefik sts* fields)
- `minTlsServeVersion: 1.3` on Blocky is inert — no DoT/DoH server configured; don't "fix" it

## Host firewall (UFW via ansible)
- The ansible role `firewall` applies the UFW rules on every node (`node-maintenance/ansible/`); the rules, the defaults and the IPv6 behaviour are in [SECURITY.md](../SECURITY.md#node-firewall)

| Port | Source | Nodes |
|---|---|---|
| 6443 | LAN | control plane |
| every port | node IPs, pod and service networks | all |
| 65300 (SSH) | LAN | all |
| 8472/UDP (flannel) | LAN | worker-node-2 |
| 65322 (SSH into the [T3 worker VM](../runbooks/t3-worker-vm.md); no VM yet) | LAN | worker-node |
| 53, UDP and TCP | LAN, `fc00::/7` (private IPv6) | control plane |

No node holds a public IPv6 address. Every incoming rule names an IPv4 source, except the CP's DNS rule from `fc00::/7`. The firewall role refuses a rule with no source, because it would open its port over IPv6. `ufw_rules_absent` in `group_vars/all.yml` deletes the old no-source rules.
