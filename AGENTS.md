# Homelab — Agent Instructions

K3s **production** (single env — no staging; merge to `main` deploys straight to prod), 4 nodes, Flux GitOps, 18 apps. Claude reads this through `CLAUDE.md`; Codex reads this file directly.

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
Agents do not have sudo. Node-side debug + fix workflow: `homelab-node-fix` skill (SSH+TTY pattern). Persistent fixes via ansible roles at `node-maintenance/`. Only the CP runs the node-maintenance timers. Its playbook configures the CP locally and the other three nodes over SSH. To apply a fix now, run on the CP: `sudo systemctl start node-maintenance-sync.service`. It pulls main. If HEAD differs from the recorded applied SHA, it starts `node-maintenance-config.service` to apply the configuration. If the SHAs match, start `node-maintenance-config.service` on the CP instead.

Read cluster state with `kubectl` (+ `jq`); the API is reachable directly from anywhere an agent runs. Never run a `kubectl proxy` on a node: it serves the API with the rights of the kubeconfig behind it to any local process, without a login. No playbook needs one. The claude-telegram pod has no `python3` — `jq`, `node` and `bun` are its JSON tools. The bot has no `pods/exec` in `monitoring`: exec into node-exporter, which runs in each node's host network, would reach the whole LAN. It reads vmsingle, vmalert and Alertmanager through the API server's service proxy (`kubectl get --raw /api/v1/namespaces/monitoring/services/<name>:<port>/proxy/<path>`). The proxy dials pods from the CP's flannel address, 10.42.0.0, so a target's NetworkPolicy must admit that address.

**From the claude-telegram pod**, node SSH runs under a forced command (`/usr/local/bin/agent-diag`, source `node-maintenance/ansible/roles/base_config/files/agent-diag`) and serves read-only diagnostics only: `journalctl`, `systemctl` (`status`/`show`/`cat`/`is-*`/`list-*`), `uptime`, `vmstat`, `ps`, `ls`, `cat`. One command per call — no pipes, redirects, quotes, `&&`, no pty, no interactive shell, so `homelab-node-fix` does not apply there. Filter locally (`ssh worker-node journalctl -u k3s-agent --since=-10min | grep sandbox`) and write `--since=…`, not `--since '…'`: an argument cannot contain a space. **Options are an allowlist and must be spelled in full** — among them `--no-pager`, `-u`/`--unit=`, `-n`/`--lines=`, `--since=`, `--until=`, `-p`/`--priority=`, `-o`/`--output=`, `-k`, `-r`, `-x`, and for `systemctl` `--property=`, `--type=`, `--state=`, `--value`, `--all`. An abbreviation (`--sinc=`) or a cluster (`-qn`) is refused even when the underlying tool would accept it, because that is how `-H` (remote ssh) and `--vacuum-size` (deletes journals) sneak past a pattern. `sar` and `dmesg` are not available. **`cat` and `ls` accept a path only under `/etc`, `/sys`, `/var/log`, `/usr/local/bin` or `/usr/local/sbin`** (a bare `ls` with no path still lists the login home), and any path containing `..` is refused before the prefix is tested — the login account is the operator's own, so an unrestricted `cat` would read any file. `/proc` is listed file by file rather than as a prefix, because `/proc/self/root` is a symlink to `/`: the system-wide one-component files (`/proc/meminfo`, `/proc/loadavg`, …), `/proc/pressure/{cpu,io,memory}`, and per-PID `status`/`stat`/`cmdline`/`io`/`limits` — anything deeper is refused. A previous-boot journal needs the offset attached (`journalctl -b-1`, `--boot=-1`, or `--list-boots`); `-b -1` is refused because a lone `-1` is matched as an option. `ps` still takes `-e`/`-f`/`-ef`/`--sort=`, but its only permitted bare-word operand is `aux` or `auxww`; `-o`/`-eo` are gone, because their format list is a bare word too and `ps aux` already carries RSS. Operator sessions from the Mac use a different key and are unrestricted.

## Hard Invariants (blast radius = cluster)
- **GitOps only.** `kubectl apply -f` no `--dry-run=server` = violation. Flux fetches `main` every 5 min; the six Kustomizations below `flux-system` reconcile every 1 min. Never `kubectl edit/patch/replace`. Two carve-outs, both in `docs/disaster-recovery/README.md`:

  | Carve-out | When | Why |
  |---|---|---|
  | the one-shot DR restore Jobs | during a restore; never committed, deleted after use | if committed, Flux would re-run a destructive restore every reconcile |
  | `kubectl apply -k infrastructure/coredns/` | if the cluster is fresh, before `flux bootstrap` | Flux's controllers need that DNS to fetch the repo; Flux adopts the objects on its first reconcile |

- **Pin all images** `major.minor.patch-variant`. Floating tags drift silently. Kyverno catches only `:latest`/no-tag. Helm chart-default images (no tag in values) count as pinned via the pinned chart version — don't mirror them into values (renovate-blind bare tags skew on chart bumps). Exception: the VictoriaMetrics CRs `vmsingle`, `vmalert` and `vmagent` pin `spec.image.tag`, and each tag must equal `VMUTILS_VERSION` in `validate.yaml` (CI checks it). An operator chart bump does not move these images.
- **DB username = app name.** No direct SQL drops, no force-delete DB pods. Use CRDs (CNPG/Percona) + `kubectl rollout restart`, with two exceptions:

  | Workload | Restart by | Why not `rollout restart` |
  |---|---|---|
  | opstree Redis pods | deleting one pod at a time, replicas before the master | it re-arms the operator's annotation loop (`bf7bf65d`) |
  | a Flux-managed Deployment | `~/.agents/skills/_shared/restart-workload.sh` | Flux strips the `restartedAt` annotation, so it silently does nothing (`d6d67c20`) |

- **Every ingress = NetworkPolicy.** Dual access (internal + Cloudflare Tunnel) = 2 ingress rules.
- **NetworkPolicy ports**: container port, not service port.
- **SOPS = truth** for secrets + Cloudflare tunnel config.
- **Kyverno enforce resource limits** all containers (init included), PSS, NetworkPolicy, image-pin.
- **`readOnlyRootFilesystem`** needs `/tmp` emptyDir volume.
- **CI validation — two required checks: `gitleaks secret scan` and `ci-ok`.** The checks are listed in `.github/workflows/README.md`:

  | Workflow | Runs on | Note |
  |---|---|---|
  | `validate.yaml` | push to `main`, PR to `main`; no path filter, because a required check must always report | `ci-ok` succeeds only if every job but the warn-only drift check succeeds. p50 28s, max 69s across the 35 successful runs measured 2026-10-02. kubeconform validates the HelmRelease CR. helm-render checks the chart's own templates |
  | `gitleaks.yaml` | push to `main`, PR to `main`; no path filter | the ruleset requires its job name |

  The `main` ruleset:

  | Rule | Effect |
  |---|---|
  | a PR to `main` needs a successful `gitleaks secret scan` and a successful `ci-ok`, and no approval | an agent merges its own PR once both checks succeed |
  | no bypass actor | nobody, the owner included, can push to `main` directly or merge a PR before its checks succeed |
  | merge commits only; force pushes and deletion of `main` are blocked | the rules bind everyone, including Renovate |
  | a branch need not be up to date with `main` | the checks run on GitHub's test merge with `main` as it was then. If `main` moves after that, only the merge commit's own run on `main` checks the combined result (`/gitops-workflow` step 3c) |

  | Case | Then |
  |---|---|
  | any change | merge it with `~/.agents/skills/_shared/merge-worktree.sh` (`/gitops-workflow` step 3) |
  | the main tree's `main` is behind `origin/main` | only that script fast-forwards it; never `git pull` or `git merge` there by hand |
  | the in-cluster bot, which has no GitHub login, runs the script | the script pushes the branch, prints a compare URL for the owner and exits 4 |
  | the checks cannot succeed (an Actions outage or billing block) | nothing merges: stop and ask the owner. If there is an emergency, only the owner may edit the ruleset, under the repo's Settings → Rules → Rulesets, and must restore it afterwards |
- **Pre-commit review loop.** If a diff is non-trivial, a docs-only one included, take these steps before you commit it:
  1. Get a static review from the opposite-family peer with the form that [`reference-review-dispatch.md`](agents/skills/peer-reviewed-implementation/reference-review-dispatch.md) gives for your family, plus `--reads repo --cd <worktree>`. The table below gives each form for this repo. In the prompt, tell the reviewer to check the diff against `.claude/review-invariants.md`. `--reads repo --cd <worktree>` lets the reviewer read that file. Pass no `--effort`: the wrapper uses the effort that `reviewer-peer --format json` prints. The wrapper exits 0 only if the reply opens with a well-formed `VERDICT:` line. The reference file gives the other exit codes and how to build the review file.
  2. Process the findings.
  3. Follow the [**round table**](agents/rules/AGENTS.global.md#round-table) to decide whether another review is due. The linked file is this repo's copy of `~/.codex/AGENTS.md`. The table decides when you may commit and when to hand open findings to the user. The rules under it cover a dispatch that returns no verdict.

  | Where you run | Author | Command | What limits the reviewer |
  |---|---|---|---|
  | the Mac | Claude | `/Users/akhozya/.agents/skills/peer-reviewed-implementation/scripts/reviewer-peer review --current claude --diff <file> --prompt <file> --out <file> --log <file> --reads repo --cd <worktree>` | by default, Codex runs in its read-only sandbox. The reference's override table gives the exception |
  | the Mac | Codex | `/Users/akhozya/.agents/skills/peer-reviewed-implementation/scripts/reviewer-peer review --reviewer claude --outputs private --current codex --diff <file> --prompt <file> --reads repo --cd <worktree>`. Keep the prefix up to `--outputs private` exactly: the Codex rule that lets Claude log in outside the Codex sandbox matches only that prefix | Claude gets the `Read`, `Grep` and `Glob` tools only |
  | the claude-telegram pod | Claude | `/home/akhozya/.agents/skills/peer-reviewed-implementation/scripts/reviewer-peer review --current claude --diff <file> --prompt <file> --out <file> --log <file> --reads repo --cd <worktree>` | the Codex sandbox cannot start under the pod's seccomp profile, so `apps/claude-telegram/deployment.yaml` sets `REVIEWER_PEER_CODEX_SANDBOX=danger-full-access`. Only the prompt's read contract and the pod's own limits bound Codex, and it can write to the pod's checkout |

A round count alone is the wrong gate. A 3-round cap would have permitted a commit with two real defects on 2026-08-08:

| Defect | Why it mattered |
|---|---|
| a helper documented as comparing bytes used `$(cat f)` | command substitution strips trailing newlines, so it never compared bytes |
| a rule named `bash -e {0}` as GitHub's shell command | an explicit `shell: bash` resolves to `bash --noprofile --norc -eo pipefail {0}`. The added `-o pipefail` changes a piped command's exit code |

Rounds 4 and 5 found them. The severity rule requires both rounds. If a 3-round cap applies, it permits an earlier commit:

| Round | CRITICAL | HIGH | MEDIUM | LOW/NIT | Rule says |
|---|---|---|---|---|---|
| 1 | 0 | 3 | 5 | 2 | continue |
| 2 | 0 | 2 | 3 | 3 | continue |
| 3 | 0 | 0 | 2 | 5 | continue |
| 4 | 0 | 0 | 1 | 3 | continue |
| 5 | 0 | 0 | 1 | 3 | continue |
| 6 | 0 | 0 | 0 | 0 | commit |

**No Gemini, no PR-babysitting.**
- **Review rubric.** Any reviewer (Codex or another agent) MUST check the diff against `.claude/review-invariants.md` — semantic bug-classes CI misses (Flux healthCheck GVK, Kyverno `=()` soft-anchor, NetworkPolicy AND/OR, PSS Baseline hostPath, external-access = central `cloudflared.yaml` not a 2nd Ingress, etc.). Grep the target file to confirm name/GVK claims before flagging.

## Sessions & Worktrees (blast radius = uncommitted files)
Concurrent agent sessions that share one checkout silently overwrite each other's files. So:
- **Main tree = pristine.** `/Users/akhozya/source-code/homelab` is the checkout Flux reconciles. NEVER edit files there directly — `worktree-guard` PreToolUse hook BLOCKS Edit/Write/MultiEdit on it.
- **Edit in a worktree.** Per task: `git worktree add .claude/worktrees/<task> -b wt-<task> && cd .claude/worktrees/<task>`. Commit there → `~/.agents/skills/_shared/merge-worktree.sh wt-<task>` (a PR). If `fr` is available where you run, run it after the PR merges. It refreshes every HelmRepository, then reconciles the `flux-system` GitRepository, then the seven Kustomizations in a fixed order. Flux source = `branch: main`, so worktree branches are invisible to the cluster until merged.

  | Where | `fr` |
  |---|---|
  | the Mac | `~/.local/bin/fr` |
  | cp, w1, w2 | If the node has moved to bash, `~/.local/bin/fr`. Over SSH, call it by that full path: a remote command's `PATH` lacks `~/.local/bin` |
  | immich-vm, the bot pod | absent |
- **Solo escape.** No other agent session running? `touch .claude/.allow-main-edits` (gitignored, local) to edit main directly. One-off: `WORKTREE_GUARD_SKIP=1`. Commit the changes in a worktree. If the main tree's `main` holds a local commit, `merge-worktree.sh` still merges your PR, but it cannot fast-forward the main tree and exits 3.
- **Scope = this repo only.** Worktree isolates the homelab tree, NOT `~/.claude/**` (skills/hooks/dotfiles = separate chezmoi repo) — two sessions editing those still race.
- **Worktree ≠ cluster mutex.** Isolates FILES, not the live cluster. Concurrent `fr`/rollout/SSH still collide (cause of 2026-05-24 wedge). Serialize cluster ops via `cluster-reboot`/`cluster-roll`.

## Docs (read before acting)
- `docs/ARCHITECTURE.md` — how it's organized + why (design principles, mermaid diagrams, cut corners). Read first for orientation. Changes only when *design* changes, not counts.
- `docs/HOMELAB_ANALYSIS.md` — state tracker. Update after meaningful change (a Claude PostToolUse hook reminds; nothing blocks).
- `docs/HOMELAB_HISTORY.md` — changelog of the last 3 months. A new entry goes at the top; the monthly review deletes entries older than 3 months, and git keeps them. To point another doc at a change, cite its commit, not a HISTORY date.
- `docs/subsystems/` — structural maps ([index + content rules](docs/subsystems/README.md)): [apps](docs/subsystems/apps.md), [networking](docs/subsystems/networking.md), [databases](docs/subsystems/databases.md), [monitoring](docs/subsystems/monitoring.md), [backup-restore](docs/subsystems/backup-restore.md).
- `docs/disaster-recovery/README.md` — DR runbook.
- `docs/SECRETS_ROTATION.md` — rotation schedule.

## Skills + shared scripts
The skills and their helpers live in dotfiles, in `~/.agents/skills/`; `~/.claude/skills/` and `~/.codex/skills/` link into it. [`agents/`](agents/README.md) in this repo is a read-only copy for readers. No tool loads it, and `scripts/sync-agents.sh --update` refreshes it from dotfiles, so edit the dotfiles copy. Each `SKILL.md` frontmatter advertises when it fires. Shared kubectl/flux/jq helpers live in `_shared/`; reference these from new skills instead of inlining pipelines.
