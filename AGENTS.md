# Homelab — Agent Instructions

K3s **production** (single env — no staging; merge to `main` deploys straight to prod), 4 nodes, Flux GitOps, 17 apps. Claude reads this through `CLAUDE.md`; Codex reads this file directly.

## Cluster
`~/.ssh/config` gives each node its user and port 65300. Agent shells have no `ssh_*` alias.

| Node | IP | Role | SSH |
|---|---|---|---|
| `gmk-k3s-control-plane` | 192.168.1.127 | CP | `ssh gmk-k3s-control-plane` (user `akhozya`; operator tab alias `ssh_master_node`) |
| `worker-node` | 192.168.1.129 | W1 | `ssh worker-node` (user `akhozya`; operator tab alias `ssh_worker_node`) |
| `worker-node-2` | 192.168.1.126 | W2 | `ssh worker-node-2` (user `z3us`; operator tab alias `ssh_worker_node2` — no dash before 2) |
| `immich-vm` | 192.168.1.231 | GPU worker (Arch VM on the NAS, Intel QSV passthrough; joined 2026-07-10) | `ssh immich-vm` (user `akhozya`) — NEVER in-guest reboot / `virsh destroy` (GPU reset-bug; phase2 carve-out handles reboots) |

Kustomization deps (branching, not a chain): `flux-system` → { `coredns` | `infrastructure-controllers` → { `infrastructure-configs` → `apps` | `monitoring-controllers` → `monitoring-configs` } }. `coredns` has no `dependsOn`, so DNS never waits on cert-manager or Kyverno health.

## SSH / sudo
Agents do not have sudo. Node-side debug + fix workflow: `homelab-node-fix` skill (SSH+TTY pattern). Persistent fixes via ansible roles at `node-maintenance/`. The playbook (`node-maintenance/ansible/node-config.yml`) configures the CP locally and the other three nodes over SSH. [`node-maintenance/README.md`](node-maintenance/README.md#which-timers-run-where) lists the timers and the nodes they run on.

To apply a fix now, run on the CP: `sudo systemctl start node-maintenance-sync.service`. It pulls main. If HEAD differs from the recorded applied SHA, it starts `node-maintenance-config.service` to apply the configuration. If the SHAs match, start `node-maintenance-config.service` on the CP instead.

Read cluster state with `kubectl` (+ `jq`); the API is reachable directly from anywhere an agent runs. Never run a `kubectl proxy` on a node: it serves the API with the rights of the kubeconfig behind it to any local process, without a login. No playbook needs one.

**From the claude-telegram pod**, node SSH runs under the read-only `agent-diag` forced command, so `homelab-node-fix` does not apply there. Send one command per call: no pipes, redirects, quotes or `&&`, and no space inside an argument. The pod has no `python3`: use `jq`, `node` or `bun` for JSON.

| If you are about to | First read |
|---|---|
| run a command over node SSH from the pod, or write a prompt, skill or script that the bot runs over node SSH | [`docs/AGENT_DIAG.md`](docs/AGENT_DIAG.md) |
| read vmsingle, vmalert or Alertmanager from the pod, which has no `pods/exec` in `monitoring`; write a prompt, skill or script that the bot uses to read them; or change a NetworkPolicy on one of them | [`docs/subsystems/monitoring.md`](docs/subsystems/monitoring.md#reads-from-the-claude-telegram-pod) |

Operator sessions from the Mac use a different key and are unrestricted.

## Hard Invariants (blast radius = cluster)
- **GitOps only.** `kubectl apply -f` no `--dry-run=server` = violation. Flux fetches `main` every 5 min; the six Kustomizations below `flux-system` reconcile every 1 min. Never `kubectl edit/patch/replace`. Two carve-outs, both in `docs/disaster-recovery/README.md`:

  | Carve-out | When | Why |
  |---|---|---|
  | the one-shot DR restore Jobs | during a restore; never committed, deleted after use | if committed, Flux would re-run a destructive restore every reconcile |
  | `kubectl apply -k infrastructure/coredns/` | if the cluster is fresh, before `flux bootstrap` | Flux's controllers need that DNS to fetch the repo; Flux adopts the objects on its first reconcile |

- **Pin all images** `major.minor.patch-variant`. Floating tags drift silently. Kyverno catches only `:latest`/no-tag. Helm chart-default images (no tag in values) count as pinned via the pinned chart version — don't mirror them into values (renovate-blind bare tags skew on chart bumps). Exception: the VictoriaMetrics CRs `vmsingle`, `vmalert` and `vmagent` pin `spec.image.tag`, and each tag must equal `VMUTILS_VERSION` in `validate.yaml` (CI checks it). An operator chart bump does not move these images.
- **DB username = app name**, except these apps:

  | App | DB username |
  |---|---|
  | `paperless-ngx` | Postgres role `paperless` |
  | `uptime-kuma` | MySQL user `uptimekuma` |
  | `home-assistant` | MySQL user `homeassistant` |

  No direct SQL drops, no force-delete DB pods. Use CRDs (CNPG/Percona) + `kubectl rollout restart`, with two exceptions:

  | Workload | Restart by | Why not `rollout restart` |
  |---|---|---|
  | opstree Redis pods | deleting one pod at a time: the replica, then the master once the replica is in sync, then the sentinels. If the sentinels do not restart, automatic failover may not work. Steps: `~/.agents/skills/db-operations/reference-ops.md` § Redis restart | it re-arms the operator's annotation loop (`bf7bf65d`) |
  | a Flux-managed Deployment | `~/.agents/skills/_shared/restart-workload.sh` | Flux strips the `restartedAt` annotation, so it silently does nothing (`d6d67c20`) |

- **Every ingress = NetworkPolicy.** Dual access (internal + Cloudflare Tunnel) = 2 ingress rules.
- **NetworkPolicy ports**: container port, not service port.
- **SOPS = truth** for secrets + Cloudflare tunnel config.
- **Kyverno enforces resource limits** all containers (init included), PSS, at least one NetworkPolicy in the namespace of a matched workload (not that it admits the Ingress), image-pin.
- **`readOnlyRootFilesystem`** needs `/tmp` emptyDir volume.
- **CI validation — two required checks: `gitleaks secret scan` and `ci-ok`.** [`.github/workflows/README.md`](.github/workflows/README.md) lists the workflows, the jobs that `ci-ok` covers and the `main` ruleset. Nobody, the owner included, can push to `main` directly. A PR needs no approval, so an agent merges its own PR once both checks succeed. `validate.yaml` has no path filter, because a required check must always report. `/gitops-workflow` step 3c says when to watch the merge commit's own run on `main`.

  | Case | Then |
  |---|---|
  | any change | merge it with `~/.agents/skills/_shared/merge-worktree.sh` (`/gitops-workflow` step 3) |
  | the main tree's `main` is behind `origin/main` | only that script fast-forwards it; never `git pull` or `git merge` there by hand |
  | the in-cluster bot, which has no GitHub login, runs the script | the script pushes the branch, prints a compare URL for the owner and exits 4 |
  | the checks cannot succeed (an Actions outage or billing block) | nothing merges: stop and ask the owner. If there is an emergency, only the owner may edit the ruleset, under the repo's Settings → Rules → Rulesets, and must restore it afterwards |
- **Pre-commit review loop.** If a diff is non-trivial, a docs-only one included, take these steps before you commit it:
  1. Get a static review from the opposite-family peer with the form that `~/.agents/skills/peer-reviewed-implementation/reference-review-dispatch.md` gives for your family, plus `--reads repo --cd <worktree>`. In the prompt, tell the reviewer to check the diff against `.claude/review-invariants.md`. `--reads repo --cd <worktree>` lets the reviewer read that file. Pass no `--effort`: the wrapper uses the effort that `reviewer-peer --format json` prints. The wrapper exits 0 only if the reply opens with a well-formed `VERDICT:` line. The reference file gives the other exit codes and how to build the review file.
  2. Process the findings.
  3. Follow the **round table** in `~/.codex/AGENTS.md` to decide whether another review is due. (That file is private, so this repo holds no copy.) The table decides when you may commit and when to hand open findings to the user. The rules under it cover a dispatch that returns no verdict.

  In the claude-telegram pod, the Codex sandbox cannot start under the pod's seccomp profile, so `apps/claude-telegram/deployment.yaml` sets `REVIEWER_PEER_CODEX_SANDBOX=danger-full-access`. There, only the prompt's read contract and the pod's own limits bound Codex. It can write to the pod's checkout.

**No Gemini, no PR-babysitting.**
- **Review rubric.** Any reviewer (Codex or another agent) MUST check the diff against `.claude/review-invariants.md` — semantic bug-classes CI misses (Flux healthCheck GVK, Kyverno CEL autogen and `orValue` defaults, NetworkPolicy AND/OR, PSS Baseline hostPath, external access = the hostname in both keys of `cloudflared-config-secret.yaml`, not a 2nd Ingress, except a Workers VPC Service origin such as `executor`, etc.). Grep the target file to confirm name/GVK claims before flagging.

## Sessions & Worktrees (blast radius = uncommitted files)
Concurrent agent sessions that share one checkout silently overwrite each other's files. So:
- **Main tree = pristine.** `/Users/akhozya/source-code/homelab` is the shared main checkout. Flux reconciles GitHub `main`, not this checkout. NEVER edit files there directly — `worktree-guard` PreToolUse hook BLOCKS Edit/Write/MultiEdit on it.
- **Edit in a worktree.** Per task: `git worktree add .claude/worktrees/<task> -b wt-<task> && cd .claude/worktrees/<task>`. Commit there → `~/.agents/skills/_shared/merge-worktree.sh wt-<task>` (a PR). If `fr` is available where you run, run it after the PR merges. It refreshes every HelmRepository, then reconciles the `flux-system` GitRepository, then the seven Kustomizations in a fixed order. Flux source = `branch: main`, so worktree branches are invisible to the cluster until merged.

  | Where | `fr` |
  |---|---|
  | the Mac | `~/.local/bin/fr` |
  | cp, w1, w2 | `~/.local/bin/fr`. Over SSH, call it by that full path: a remote command's `PATH` lacks `~/.local/bin` |
  | immich-vm, the bot pod | absent |
- **Solo escape.** No other agent session running? `touch .claude/.allow-main-edits` (gitignored, local) to edit main directly. One-off: `WORKTREE_GUARD_SKIP=1`. Commit the changes in a worktree. If the main tree's `main` holds a local commit, `merge-worktree.sh` still merges your PR, but it cannot fast-forward the main tree and exits 3.
- **Scope = this repo only.** Worktree isolates the homelab tree, NOT `~/.claude/**` (skills/hooks/dotfiles = separate chezmoi repo) — two sessions editing those still race.
- **Worktree ≠ cluster mutex.** Isolates FILES, not the live cluster. Concurrent `fr`/rollout/SSH still collide (cause of 2026-05-24 wedge). Serialize cluster ops via `cluster-reboot`/`cluster-roll`.

## Docs (read before acting)
- `docs/ARCHITECTURE.md` — how it's organized + why (design principles, mermaid diagrams, deliberate simplifications). Read first for orientation. Changes only when *design* changes, not counts.
- `docs/HOMELAB_ANALYSIS.md` — state tracker. Update after meaningful change (a Claude PostToolUse hook reminds; nothing blocks).
- `docs/HOMELAB_HISTORY.md` — changelog, newest first. A new entry goes at the top; the monthly review deletes entries older than 3 months, and git keeps them. To point another doc at a change, cite its commit, not a HISTORY date.
- `docs/subsystems/` — structural maps ([index + content rules](docs/subsystems/README.md)): [apps](docs/subsystems/apps.md), [networking](docs/subsystems/networking.md), [databases](docs/subsystems/databases.md), [monitoring](docs/subsystems/monitoring.md), [backup-restore](docs/subsystems/backup-restore.md).
- `docs/disaster-recovery/README.md` — DR runbook.
- `docs/SECRETS_ROTATION.md` — rotation schedule.

## Skills + shared scripts
The skills and their helpers live in dotfiles, in `~/.agents/skills/`; `~/.claude/skills/` and `~/.codex/skills/` link into it. [`agents/`](agents/README.md) in this repo is a read-only copy of the ones that run this cluster, for readers and for the runbooks in `docs/` that call its helpers. No agent loads it. Edit the dotfiles copy. The monthly review refreshes `agents/` with `scripts/sync-agents.sh --update`. Refresh it earlier only if you change a helper that a runbook in this repo calls. Each `SKILL.md` frontmatter advertises when it fires. Shared kubectl/flux/jq helpers live in `_shared/`; reference these from new skills instead of inlining pipelines.
