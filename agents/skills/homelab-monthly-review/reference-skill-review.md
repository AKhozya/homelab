# Homelab monthly review — skill review detail

Read this during Phase 2 step 1: before you run the pod leftover check, when you edit a skill body, and when `scripts/sync-agents.sh` exits.

## Changelog narration and codification

- **Changelog narration**: cut skill-self-history ("built/added X after Y"); KEEP incident dates/SHAs/repro that change operator behavior.
- **Codification**: inline pipelines that are deterministic AND (repeated across skills OR quoting-fragile) → `scripts/` or `_shared/` (reuse before new); invoke by absolute `~/.agents/skills/...` path; remove the inline copy. Check for drifted script COPIES across skills — consolidate to `_shared/`.

## Skill leftovers on the pod

These tables cover `~/.agents/skills/chezmoi-sync/scripts/pod-skill-leftovers.sh --wait`.

| Step | What you do |
| --- | --- |
| when to start | after the last dotfiles push of item 1. Each push moves `origin`, and the wait's deadline does not move, so a push during the wait can end it with exit 2 |
| how to start or rerun | with `--wait`, in the background, because the wait can last more than 40 minutes and a foreground tool call ends after 10 minutes |
| during the wait | push nothing to dotfiles |
| when it ends | wait for the run to finish before you close item 1. Then take the first row of the Exit table that fits its exit status and output |
| if it still runs after 45 minutes | stop it, and record a failed check: the check did not finish within 45 minutes |

| Exit | What you do |
| --- | --- |
| if a rerun exits 0 or 1 | follow the row "if it exits 0 or 1" with the rerun's output |
| if a rerun exits 2 | its lists stay diagnostic too |
| if it exits 0 or 1 | if it exits 0, record a clean check. Present each list the check prints to the operator. Act on every row whose condition holds, not only the first. For example, a report with a conflict and an unmanaged folder needs both actions: present the conflict, and look for the dotfiles commit that deleted the unmanaged path |
| if it exits 2 and stderr holds `the pod's source is at <X>, not at <Y>` | record a failed check. Its lists stay diagnostic: make no edit from them. The pod's commit differed from the commit the Mac fetched. For example, the wait ended with the pod still behind, or the pod's sync sidecar pulled after the wait found a match. Run `kubectl logs -n claude-telegram -l app=claude-telegram -c sync --timestamps --since=35m --tail=-1`, and find the last `--- Sync <time> ---` line. If the next sync has finished, rerun |
| if it exits 2 otherwise | record a failed check. Its lists stay diagnostic: make no edit from them. Fix the cause and rerun |

| Result in a run that exits 0 or 1 | What you do |
| --- | --- |
| a conflict | present the line, the tracked target and what the home holds there. `.chezmoiignore` can keep the tracked target off a machine |
| an obstructed line | present the line, the tracked file and the home entry. If the home holds that file, the line does nothing; the operator decides whether to drop it |
| an unmanaged path | look for the dotfiles commit that deleted it, and present the path with that commit as history, or with no history. The present copy's origin stays unverified: a pod session can have installed it after the deletion. The operator decides: add a block line, declare it in `.chezmoiignore`, keep it, or remove it by hand |
| the ignored list | check that each entry is a current install that `.chezmoiignore` declares |
| the drop list | present each line. If the operator drops a line, that line no longer deletes its path. Another line, a global one included, can still delete it. A pattern, a link or `.chezmoiignore` can still stop chezmoi from restoring the path. After the next apply, check the path on the pod |
| the inspect list | check each line by hand |

The operator decides each block edit; `chezmoi-sync` makes it.

## `sync-agents.sh` exit 1

If `--check` or `--update` exits 1, resolve every finding:

| Finding | Action |
|---|---|
| a list finding | update the allowlist in the repo, or the denylist in dotfiles and run `chezmoi-sync` |
| an allowlisted skill or helper mentions a denylisted helper | edit the mention in dotfiles, or move the skill to the denylist. Run `chezmoi-sync` after either. Never allowlist the helper: the denylist holds it back from publication |
| drift in `agents/` | run `--update` |
| `agents/rules` exists | delete the folder. The global rules files are private |
| the pod Codex model differs from the Mac's | `--update` cannot fix it. Make the `model` line in the Codex `config.toml` heredoc of `apps/claude-telegram/deployment.yaml` match the Mac's `~/.codex/config.toml` |
| a model finding that names one file: not valid TOML, no top-level model, or a heredoc count or terminator | repair the file the finding names |

Repeat until `--check` exits 0. If `agents/` changed, do these steps before the commit:

1. Write today's date in the "Last changed" line of `agents/README.md`.
2. Run `git add -A agents`, so that the next step also shows new files.
3. Start one fresh read-only agent on the lines that `git diff --cached origin/main -- agents` adds. Ask it one question: "Should each of these lines be public?" The scans find only secrets and listed names.
4. If a line should stay private, follow the row for exit codes 3 and 4 in the next section. Then repeat from step 2.

If you edited the deployment, also stage `apps/claude-telegram/deployment.yaml`. Then commit through `/gitops-workflow`, with the Codex loop on `git diff --cached`.

## `sync-agents.sh` exit codes other than 1

| Exit of `--check` or `--update` | Action |
|---|---|
| 0 from `--check` | If an earlier row changed a file in this worktree, continue with the commit step of the exit-1 section above. Otherwise nothing to do |
| 0 from `--update` | continue as in the exit-1 section above. Run `--check` until it exits 0, then review and commit |
| 2 | read each path the report names. If a skill was renamed or deleted, update the allowlist in the repo or the denylist in dotfiles, then run `chezmoi-sync` for the denylist |
| 3, 4 | For a copied skill or helper, fix the source in dotfiles, run `chezmoi-sync`, then run `--update`. For `README.md` or `sync/`, fix the file in the repo. If a forbidden entry exists only in the target, delete it in the worktree. If git tracks it, remove it with `git rm --cached`. If `origin/main` contains the file or term, decide on a history rewrite before the next push. If the repo is public, GitHub already shows that history. Then run `--check` again |
| 5 | fix the flagged helper's or skill's source in dotfiles, run `chezmoi-sync`, then run `--update` again |
| 70 | read the error, fix its cause, run the mode again |
