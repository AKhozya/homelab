# CLAUDE.md

Claude Code imports the agent context that every AI tool shares from
**[AGENTS.md](AGENTS.md)** below. The cluster, hard invariants, worktree model,
pre-commit review loop and docs map live there; read it first.

@AGENTS.md

## How much to check

"Checks and scope" in `~/.claude/CLAUDE.md` sets the default: run each check once. If a change is risky, it lets you check as much as you need to. A merge to `main` deploys to production, so in this repo a change is risky if it touches any of these:

- a database, a backup or a restore job
- a NetworkPolicy, an ingress, the Cloudflare Tunnel or CoreDNS
- a SOPS secret or a Kyverno policy
- a Flux Kustomization or a controller
- `node-maintenance/`, which configures the nodes

If any other change edits a manifest, run the checks in `/gitops-workflow` step 2 once before the commit. Run those in step 5 once after Flux reconciles.

---

## Claude Code harness (this section is Claude-specific)

The rest of this file covers only the in-repo `.claude/` harness, which Codex
does not use. Do **not** duplicate cluster facts here; add them to `AGENTS.md`.

### Tracked `.claude/` assets

`.gitignore` ignores `.claude/*` except the three things below (worktrees, the
`.allow-main-edits` sentinel, and other local state stay untracked):

| Path | Purpose |
|---|---|
| `.claude/settings.json` | Permission allowlist + the three hooks (below). |
| `.claude/hooks/` | The worktree-guard / session-start / analysis-reminder scripts. |
| `.claude/review-invariants.md` | Reviewer rubric — semantic bug-classes CI can't catch. |

### Hooks (`.claude/settings.json`)

- **PreToolUse `worktree-guard.sh`** — BLOCKS `Edit`/`Write`/`MultiEdit` on the
  pristine main tree (the first entry of `git worktree list`, so any clone path
  works) so concurrent sessions can't overwrite each other's uncommitted files. Fail-open. Escape: `touch
  .claude/.allow-main-edits` (solo session) or `WORKTREE_GUARD_SKIP=1` (one-off).
- **SessionStart `worktree-session-start.sh`** — nudges sessions that start in
  the main tree toward a worktree (it can't move cwd; the PreToolUse guard is
  what enforces).
- **PostToolUse `homelab-analysis-reminder.sh`** — after an edit under
  `apps/`, `infrastructure/`, `monitoring/`, or `clusters/`, reminds you to
  update `docs/HOMELAB_ANALYSIS.md`. Works in the main tree and in worktrees.

### Permissions posture

- The allow list permits `flux reconcile`, `resume` and `suspend`, but they change live Flux resources. A forgotten `suspend` silently stops reconciliation, so treat them as write verbs.
- On the operator's Mac, `ask` rules in the untracked `.claude/settings.local.json` make Claude Code ask before `kubectl exec`, `kubectl port-forward`, `kubectl create job` and `rotate-db-user.sh`, on purpose. The rules match the usual spellings, not every possible one, so do not look for a spelling that passes. If a deny rule matches, Claude Code refuses the command without prompting. Do not propose removing the `ask` rules, or moving them to the tracked `.claude/settings.json`.
- kubectl honours the last `--dry-run` flag. Never add a second `--dry-run` flag to an allowed `apply --dry-run=server` command.
- The `deny` rules on Secret reads, force deletes and re-runs of the backup CronJobs are on purpose. If one refuses a command, do not try another spelling.
- Before you change `.claude/settings.json`, read the comment below with the Read tool. It gives the reason for each allow and deny rule. Claude Code removes the comment before the model sees this file, to save context.

<!--
`settings.json` pre-allows read-mostly `kubectl`/`flux`/`helm`/`chezmoi` verbs
plus the local validation tools (`kubeconform`, `kustomize build`, `yamllint`,
`shellcheck`, `dyff`, `stern`). The write-ish verbs it allows are
`kubectl rollout restart`, `delete pod`, `apply --dry-run=server`, and
`flux reconcile` / `resume` / `suspend` — the last three do mutate live Flux
resources, and a forgotten `suspend` silently stops reconciliation, so treat
them as write verbs even though they change no manifest.

This allow list leaves out the commands below. That alone does not make them ask:
the operator's `~/.claude/settings.json` allows `Bash(*kubectl*)` and
`Bash(bash *)`, and Claude Code merges the lists of every settings file. An `ask`
rule wins over any `allow` rule, so `.claude/settings.local.json` on the Mac holds
`ask` rules for them:

| Asks first | Why |
|---|---|
| `kubectl exec`, `kubectl create job` | they run code in the cluster with the operator's cluster-admin kubeconfig. The bot's own account may do each only in the namespaces that `infrastructure/configs/claude-telegram-rbac/rolebindings.yaml` binds for it |
| `kubectl port-forward` | it gives direct access to a pod, past any ingress or login in front of it |
| `rotate-db-user.sh` | it rewrites live database passwords |

| Limit of these `ask` rules | Reason |
|---|---|
| they stay out of this tracked file | the claude-telegram bot loads it. `ask` rules apply even in the bot's `bypassPermissions` mode, and the bot has no code that answers a prompt |
| worktrees get them too | Claude Code reads the local file from the main checkout |
| they do not see a `kubectl exec` inside a script | they match only the command that Claude writes |
| they cover no other skill script | operator decision, 2026-12-27: most of those calls are review and merge helpers, so a prompt for each would stall the work |

The `deny` entries block these commands:

| Denied | Why |
|---|---|
| `create job --from` the `backup-replication` or `immich-backup` CronJob | a re-run of either is destructive |
| `delete` with `--force` or `--grace-period=0` anywhere in it | a force delete skips graceful shutdown; AGENTS.md forbids it on DB pods |
| `get` with `secret` or `Secret` anywhere after it | the `get *` allow would otherwise print Secret values |
| `get` with `-f`, `--filename`, `-k` or `--kustomize`, alone or after one of `-A`, `-R`, `-w` (`-Af`, `-Rk`) | a file or Kustomization can name a Secret without the word appearing in the command |

The rules match command text, so they block only the spellings they list:

| Limit | Reason |
|---|---|
| a cluster of two or more boolean flags before `-f` or `-k` (`-ARf`) passes | a glob wide enough to catch it also blocks routine reads such as `-n stirling-pdf -o wide` |
| a harmless `get` that mentions "secret" is refused | each `get` rule is a substring match; the cluster has no other resource type or namespace with that word in its name |
| no pattern list blocks every spelling | only a kubeconfig without Secret read access would, and the operator's kubeconfig is cluster-admin |

`kubectl apply --dry-run=server *` stays allowed by operator decision
(2026-09-28). kubectl honours the last `--dry-run` flag, so a later
`--dry-run=none` on the same line turns the allowed command into a real apply.

This allowlist is a permission-prompt convenience — it does **not** relax the
**GitOps-only** invariant in `AGENTS.md` (live mutation still goes through
Git → Flux, never `kubectl edit/patch/replace`).
-->
