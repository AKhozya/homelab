# Worktree cleanup: the script's checks and the force-delete guards

Read this before you edit `~/.agents/skills/_shared/worktree-cleanup.sh`, or if the safety hook or the git wrapper refuses a branch delete.

## Self-check

Run `~/.agents/skills/_shared/worktree-cleanup-selfcheck.sh` after any edit to the script. It runs both suites:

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

## Rejected merge checks

The script does not use these checks to decide that a branch is merged:

| Rejected check | Why |
|---|---|
| `git cherry` | its patch ids ignore whitespace and line position, so a different change can match |
| `git merge-tree` tree equality | a merge driver (`merge=ours`, `merge.default`) or `merge.renormalize` can drop the branch's side and still return main's tree |

## What stops a force delete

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
