---
name: worktree-cleanup
description: Use after a PR merges (including squash merges) or when asked to clean up stale git worktrees or local branches. Removes merged or squash-merged clean worktrees and their branches, plus orphan branches whose upstream is gone. Merged means the tip is on origin/HEAD; a squash-merged branch is deleted only if origin/HEAD holds its exact change. Every branch delete goes through branch-drop.sh. With --gh it also lists kept branches whose merged GitHub PR head is their tip, and deletes none of them. Dry-run by default.
---

# Worktree cleanup

One script: `~/.agents/skills/_shared/worktree-cleanup.sh` (run `--help` for usage).

To push or delete a throwaway branch, such as a probe, read [reference-throwaway-branches.md](reference-throwaway-branches.md).

```bash
# post-task: remove the worktree you just merged
~/.agents/skills/_shared/worktree-cleanup.sh --repo <repo> --apply <worktree-path>

# periodic: scan everything (dry-run), then apply
~/.agents/skills/_shared/worktree-cleanup.sh --repo <repo>
~/.agents/skills/_shared/worktree-cleanup.sh --repo <repo> --apply

# also ask GitHub which kept branches have a merged PR at their tip (needs gh and jq)
~/.agents/skills/_shared/worktree-cleanup.sh --repo <repo> --gh
```

Approval each call needs:

| Call | Approval needed |
| --- | --- |
| `--repo <repo> --apply <worktree-path>`, if you created that worktree, and its current branch is one you created and opened a PR from, and that PR merged | none |
| `--repo <repo> --apply <worktree-path>` on any other worktree | the user's explicit approval |
| `--apply` with no path | the user's explicit approval: it removes every merged worktree and orphan branch the scan lists, including other sessions' |
| a scan without `--apply` | none; it changes nothing |
| `--gh` added to any call above | the approval that call needs, and also the user's request for a GitHub lookup or a standing permission that covers one. `--gh` sends the name of each kept `UNMERGED` branch to GitHub in a read query, unpushed branches included. `--apply --gh` removes exactly what `--apply` removes; `--gh` only adds the PR notes |

If your merged branch has no worktree, first run `git -C <repo> worktree list`. If it shows the branch checked out anywhere, keep it. Otherwise run the scan without `--apply`, and delete only your branch, with the command from this table:

| If the scan lists your branch as | Run |
| --- | --- |
| `would remove  orphan merged branch <name> (restore: …)` or `would remove  squash-merged branch <name> (restore: …)` | `~/.agents/skills/_shared/branch-drop.sh drop --drop-config --repo <repo> --branch <name> --expect <oid>`, with the oid from that restore command. If the branch moved or a worktree uses it, the script keeps the branch and exits 3; report the reason it prints |
| anything else, a `KEPT` line on stderr included | keep the branch. A `--gh` note for it does not change this: ask the operator |

| Verdict | What `--apply` does |
|---|---|
| `MERGED-CLEAN` (the tip is an ancestor of `origin/HEAD`) | removes the worktree, then its branch |
| `SQUASH-MERGED` | removes the worktree, then its branch |
| `FRESH` (branch never moved since creation) | a scan keeps it. If you name its path, the script removes it |
| `BUSY` (a rebase, bisect, merge, cherry-pick or revert is stopped there, or its git dir cannot be read) | nothing |
| `MAIN` (the primary worktree, or a linked worktree on the branch the primary has checked out, `main` if the primary is detached, or on `origin/HEAD`'s branch) | nothing |
| `DIRTY`, `UNMERGED`, `LOCKED`, `PRUNABLE` | nothing |

Each branch delete runs `branch-drop.sh drop --drop-config` at the oid the script checked, and prints `restore: git -C <repo> branch <name> <oid>`. The restore command brings back the commit, not the branch's config (its upstream or description). The script keeps the branch in these cases, with a line on stderr that says why (`KEPT`, unless the row says otherwise):

| If | Why |
| --- | --- |
| the branch moved after the check, a worktree has it checked out, rebasing or bisecting, a stopped `rebase --update-refs` will move it, or a rebase state file there cannot be read | `branch-drop.sh` deletes only at the checked oid, and only an unused branch |
| a merged branch has a live upstream that lacks its tip | `git branch -d` refuses the same branch. A squash-merged branch skips this check: the squash check already proved that `origin/HEAD` holds its change |
| `git worktree remove` failed | the script could not confirm that the worktree is gone |
| any non-prunable worktree is unreadable (its `.git` file points at a missing dir), or the script's own `git worktree list` fails | nothing shows whether a rebase there uses the branch. One `NOTE` names the cause, and no branch is deleted in that run |
| a worktree becomes unreadable, or `branch-drop.sh`'s own listing fails, after that check | `branch-drop.sh` checks again before each delete. It keeps that branch with a `KEPT` or `FAILED` line; the run goes on to the next branch |
| `branch-drop.sh` is not next to the script | the script has no other way to delete |

`--gh` asks GitHub about each named `UNMERGED` branch, worktree or orphan, with one `gh pr list` per branch. The lookups run once, after all local actions have finished, the removals and the prune included. The first match starts this section at the end of stdout, and each later match adds one line:

```
PR notes (--gh): each branch below is kept
  <branch>  PR #<n> merged <oid>, the branch tip at scan time
```

A note says only that a PR whose head was exactly that commit merged into `origin/HEAD`'s branch. It does not prove that `origin/HEAD` still holds the change: a later revert, or a conflict fix that dropped it, leaves the same note. So the script deletes nothing on a note, and the agent asks the operator before deleting such a branch.

| If | `--gh` does |
| --- | --- |
| `origin/HEAD` is unset or points at a missing ref, `gh` or `jq` is missing, or `remote.origin.url` is not `git@github.com:`, `https://github.com/` or `ssh://git@github.com/` | prints one `NOTE --gh:` line on stderr and looks nothing up |
| a lookup fails, times out or finds no match | prints no note for that branch; the run and its exit status do not change |
| `timeout` is installed | runs each lookup under `timeout -k 5 30` |
| `timeout` is missing | runs each lookup with no time limit, after all local actions |
| the local branch name differs from the PR's branch, or the name has more than 200 merged PRs | may print no note; the branch stays, as without `--gh` |

A scan also checks orphan branches, those with no worktree: every `wt-*` branch, and every branch whose upstream is gone. It deletes them under the same merged and squash-merged rules, keeps the rest as `UNMERGED`, then runs `git worktree prune`. It skips the default branch and any branch the worktree pass already decided. The scan never touches a branch outside `wt-*` that has no upstream.

**Squash-merged** means: the branch changed at least one path since its merge base with `origin/HEAD`, and every such path holds the same mode and blob on `origin/HEAD` as on the branch tip. The script compares them with the plumbing command `diff-tree --no-renames`, which reads no diff config, attributes or merge drivers. A rebase-merged branch gets the same verdict.

| The script keeps the branch if | Because |
|---|---|
| main edits one of those paths after the merge, even in an unrelated line | the rule is strict on purpose. In one app repo, most old branches touched `NEXT.md` |
| GitHub resolved a conflict in a path the branch changed, and the result differs from the branch tip | the merged blob differs from the branch tip |
| the branch has no net change | nothing proves it merged |
| `origin/HEAD` is unset or points at a missing ref | there is no remote default branch to compare against. The script then deletes no branch, merged or squash-merged, and prints one `NOTE` on stderr. `git remote set-head origin -a` sets it; on git 2.48 or later a plain `git fetch` also recreates it |

Both checks compare against `origin/HEAD`, not the branch the primary worktree has checked out, because the merge happens on the remote. A branch merged only into an unpushed local `main` is kept.

| Rejected check | Why |
|---|---|
| `git cherry` | its patch ids ignore whitespace and line position, so a different change can match |
| `git merge-tree` tree equality | a merge driver (`merge=ours`, `merge.default`) or `merge.renormalize` can drop the branch's side and still return main's tree |

Self-check: run `~/.agents/skills/_shared/worktree-cleanup-selfcheck.sh` after any edit to the script. It runs both suites:

| Script | Fixture | Covers |
| --- | --- | --- |
| `worktree-cleanup-selfcheck.sh` (101 cases) | a scratch repo with a bare remote, plus one small repo per later case | a dry run that changes nothing, kept branches still at their original tips, a mode-only change, a branch with no net change, unmerged and dirty worktrees that survive, a repo path with a space and an apostrophe, hostile merge and diff config, the primary worktree on another branch, an unset or dangling `origin/HEAD`, a restore command that brings back the same commit from another directory, merged-ness against `origin/HEAD` with a stale or unpushed local `main`, one `BUSY` case per stopped operation, a branch a stopped `rebase --update-refs` will move, an unreadable worktree, a failed worktree listing, a live upstream that lacks the tip, a branch that moves during the run, a failed worktree removal, config removal and a held config lock, and a missing `branch-drop.sh` |
| `worktree-cleanup-gh-selfcheck.sh` (68 cases) | a second scratch repo with a `trunk` default branch, a `github.com` origin URL and a stubbed `gh` | `--gh` runs, most compared with the same run without `--gh`, the rest with the expected `gh` calls; the table below lists the cases that check more. Topics: origin URL forms, two origin URLs, missing tools, failed, malformed or slow lookups, fork and incomplete PR records, the caller's stdin and `GH_REPO`, a `git config` that prints a URL and then fails, a branch in two worktrees, and a branch that moves before the lookup |

| Case | Also checks |
| --- | --- |
| S4 | the `GH_REPO` value `gh` gets |
| S6 | the time limit, and that the first lookup starts after the prune |
| S12 | what `gh` reads from stdin |
| S15 | the final ref of a branch that moves during the prune |
| S17 | that a run without `--gh` leaves the caller's `PR_PROJECT` and `_wtc_*` variables, apart from the flag `_wtc_gh`, unchanged for `git` |

Before removing a `MERGED-CLEAN` worktree the script evicts any Codex broker whose cwd sits
inside it (`EVICTED` / `would evict` line). A broker and its `codex app-server` child pin cwd at
spawn; delete the directory under them and both survive on an unnamed inode — nothing crashes,
nothing logs, and every later Codex turn dies `turn_aborted`/`interrupted`. Four reviews were
lost to this on 2026-07-29 before the cause was found. Only broker processes are matched: a
shell parked in the worktree is harmless and killing it would not be.

When a broker **cannot** be proven gone — it survives SIGTERM, cannot be signalled, is this
process's own ancestor, or the path will not resolve — the worktree is left alone with a
`BLOCKED` line and `SKIPPED  <path>`. Removing it anyway is exactly what strands the broker,
so the failure mode is a worktree that outlives its task, never a silently wedged Codex.

Gotchas:
- "Upstream gone" comes from the last `git fetch --prune`. The script does not fetch, so run that first.
- `validate-safe-bash.sh` blocks the common spellings of a force delete (`-D`, `-df`, `-d -f`, `--delete --force`, quoted or escaped flags and paths, `git -C <dir> branch -D`, `bash -c "..."`). It splits the command with Python's `shlex`, so a `grep` or an `echo` that holds such a command is blocked too. If you test that rule, put the cases in a file. Known gaps, accepted on 2026-11-07 after seven review rounds: a force spelling other than plain `-D` inside backticks or before a `#` comment, a quoted subcommand (`git 'branch' -D`), `git update-ref -d`, and, if python3 is missing, a flag with quotes inside it. The settings deny rule `Bash(*git branch -D*)` was removed on 2026-11-05, because its glob ignores case and so also blocked the safe `-d`.
- If `shlex` cannot read a command, `validate-safe-bash.sh` blocks it, with one exception: a single `cat > file <<'EOF'` heredoc, with plain commands before it and no `branch` outside the heredoc. The hook still blocks that command if the heredoc holds a force-delete flag, or if the heredoc and the rest of the command hold the delete and force flags between them. Known gaps, accepted on 2026-12-07: a force delete passes if the shell builds it in one of these ways. A file written with the Write tool has the same gaps.
  - from a variable (`x=-; git branch ${x}D`)
  - from the file's text (`awk`, `cut`, `sed`, `tr`)
  - by joining the heredoc's file with a file from an earlier call
- In Claude Code shells, the git wrapper (`~/.claude/bin/git`) checks each `git` call that PATH finds, after the shell has built its words. So in those shells it refuses the force deletes in the list above. It does not check these calls:

  | Call | Why the wrapper misses it |
  | --- | --- |
  | a call that names the real binary (`/opt/homebrew/bin/git`, `/usr/bin/git`) | PATH does not lead to the wrapper |
  | git's own sub-calls (shell aliases, hooks), if the wrapper cannot build its mirror or `/opt/homebrew/bin/git` is missing | git starts them from its real exec folder |
- If git is older than 2.43 (no `show-ref --exists`), these calls cannot confirm that a deleted branch is gone:

  | Call | Result |
  | --- | --- |
  | `branch-drop.sh drop --drop-config` | deletes the branch, leaves its config, and prints a `NOTE` |
  | `merge-worktree.sh --teardown` | removes the branch, then exits 3, with or without a worktree |
- `--repo` takes a PATH, not a repo name — `--repo homelab` exits 3 `not a git repo`.
- Eviction only covers brokers this script is about to strand. A broker whose worktree was
  already deleted, or one simply left over from an old session, is invisible here — the broker
  has no idle timeout and never reaps itself. Those are `_shared/codex-hygiene.sh`, run before
  every Codex dispatch.
- `UNMERGED` orphan branches accumulate (abandoned experiments). Script surfaces them but never deletes; review manually and force-delete yourself if truly dead.
- Merged-ness = worktree **HEAD oid** is an ancestor of `origin/HEAD` (full ref — tag-shadow-safe; correct for detached HEADs). Rebase-then-merge histories still pass.
- **Gitignored files don't count as dirty** — a worktree holding only ignored artifacts (build output, node_modules) is removable. Ignored ≠ work.
