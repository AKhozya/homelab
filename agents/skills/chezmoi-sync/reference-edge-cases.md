# Chezmoi Sync — edge cases and history

Read this file in any of these cases:

- `chezmoi source-path` reports a skill file as not managed;
- you need the incident behind the pre-commit gate;
- SKILL.md § "Skill-removal hint" points here.

## `source-path` reports a symlinked skill as not managed

- **`source-path` says "not managed" for a SYMLINK — that does not mean untracked.** Most of `~/.claude/skills/*` are symlinks into `~/.agents/skills/*`; the real file is tracked at the target. `chezmoi source-path ~/.claude/skills/<name>/SKILL.md` reports `not managed` and reads as "this skill isn't in dotfiles", which is wrong and was reported to the user as fact on 2026-08-07. Resolve the link first (`ls -ld`, or compare inodes with `stat -f %i`) and run `chezmoi status | grep <name>` — an `MM` under `.agents/skills/` is the truth. Add via the `~/.agents` path.

## Why the pre-commit gate exists

Origin 2026-07-04: worktree-cleanup.sh shipped unreviewed; post-hoc Codex found a HIGH (detached-HEAD worktree falsely MERGED-CLEAN → removable with unique commits). Gate exists so that never repeats.

## When the signing failure was seen

Seen 2026-07-16.

## Two sessions editing one skill file

**A skill file can be under edit by another session right now.** Two sessions extended `comment-sweep/SKILL.md` on 2026-08-07 within the same hour.

## Live-ahead-of-template drift incident

Seen 2026-07-07: live `opus[1m]`+skillopt-enabled vs template stale `fable-5`+skillopt-absent; apply would've disabled skillopt-sleep.

## After dotfile sync to nodes

The nodes `gmk-k3s-control-plane`, `worker-node` and `worker-node-2` keep their own chezmoi source, which can be months behind `master`. `~/.ssh/config` gives each host its user and port. Update one host at a time, to the reviewed merge commit `<SHA>`:

1. Check that the node holds no local edits. If this prints anything, stop and ask the operator:

   ```bash
   ssh worker-node 'git -C ~/.local/share/chezmoi status --porcelain --untracked-files=all'
   ```

2. Move the source to `<SHA>`. If the last line does not print `<SHA>`, stop:

   ```bash
   ssh worker-node 'git -C ~/.local/share/chezmoi fetch && git -C ~/.local/share/chezmoi merge --ff-only <SHA> && git -C ~/.local/share/chezmoi rev-parse HEAD'
   ```

3. Run `chezmoi diff`, then `chezmoi apply`, each naming every file the PR changes. If the diff shows a change the PR does not make, stop:

   ```bash
   ssh worker-node 'chezmoi diff ~/.bashrc ~/.inputrc'
   ssh worker-node 'chezmoi apply ~/.bashrc ~/.inputrc'
   ```

Do not run `chezmoi update` or a plain `chezmoi apply` there: either applies every change since the node's last update.

## Skill-removal hint: the report

| Part | Rule |
| --- | --- |
| the report | the hint writes nothing to stderr. If the hint made a temp folder, it tries to remove the folder when it exits. Then it prints one report on stdout: `skill-removal hint report begins`, every line it collected, then `skill-removal hint report ends; exit status <n>`, where `<n>` is its exit status. Every line ends with a line break |
| the collected lines | the note, suggestions, `reuse:` warnings, the hint's own failure lines, which start with `skill-removal hint failed`, and the stderr lines it keeps, each with the prefix `skill-removal hint stderr: `. A kept stderr line from a command that succeeds leaves the status as the rest of the run gives it. § "Skill-removal hint: stderr" says which stderr the hint keeps |
| a complete report | find the last `skill-removal hint report begins` line in the output. The report is complete only if a `skill-removal hint report ends; exit status <n>` line with its final line break follows it. Read the status from the last such end line after the last begin line. An earlier report before a later begin line never counts |
| an incomplete last line | if the output ends with a line that has no final line break, the report is incomplete, whatever complete end line comes before it, even if that last line looks like an end line. No line counts as a suggestion |
| no complete report | if the script committed but its output holds no complete report, show the operator the whole output, and wait. No line counts as a suggestion. Causes: the hint is not installed, a signal stopped it, or the output stops before the end line's final line break |
| a failure line | `skill-removal hint failed …` names the commit ID if the hint resolved it, and the reason. If chezmoi cannot map a path, the reason names that path and the commit whose tree holds it |

## Skill-removal hint: what the report asks

| If | Then |
| --- | --- |
| no command failed, and the report's status is 0 with no line in it | the hint found nothing; go on |
| the report's status is 0 but it holds a line | show the operator the whole report and wait before any edit. No line counts as a suggestion |
| the report's status is other than 0 and 1 | the check stopped early. Show the operator the whole output, report included, and the status, and wait. Do not rerun the hint on your own: the operator decides whether and how to check again (the range call in § "Skill-removal hint: limits"). No other row of this table applies. This holds whatever the report holds, also a line that looks like a valid suggestion or warning |
| the report's status is 1 | show the operator the whole report and the status, and wait once for the operator's decisions before any block edit. For what each kind of line asks, read § "Skill-removal hint: report lines" |

## Skill-removal hint: report lines

If the hint's report has status 1, read each of its lines with this table. § "Skill-removal hint: the report" says when a report is complete, and § "Skill-removal hint: what the report asks" says what each status asks.

| Line | Kind | Then |
| --- | --- | --- |
| a plain path | a suggestion | the operator may select it. Add each selected line inside the Linux block, in a follow-up commit (§ "Skill-removal hint: follow-up commit") |
| starts with `check by hand: ` | a suggestion | ask the operator for the exact pattern. The hint quotes that text for display, so never copy it into `.chezmoiremove`. Add only the pattern the operator gives, in a follow-up commit |
| starts with `reuse:` | a warning | follow § "Skill-removal hint: reuse warnings" |
| starts with `skill-removal hint stderr: ` or `skill-removal hint failed` | a diagnostic | show it in full. Never treat it as a suggestion or a warning |
| a line of the note | not a suggestion, even the line that names `check by hand:` | follow the note when the operator selects lines. Never copy a note line into `.chezmoiremove` |

If no line is a suggestion or a warning, the operator decides what to do; edit nothing.

## Skill-removal hint: stderr

Take the first row that fits:

| Command the hint runs | What the report holds |
| --- | --- |
| the hint would keep a command's stderr, and that stderr holds a NUL byte | a failure line, `the stderr of <command> holds a NUL`, in place of the tagged stderr lines, and status 2. A failed one-path `target-path` call still adds its `cannot map` line, and the hint still tries the other paths of its group |
| a command that succeeds but writes to stderr | each stderr line, with the prefix `skill-removal hint stderr: `. A `git diff --quiet` that exits 1 has succeeded: 1 reports a difference |
| a failed `chezmoi target-path` call that maps one path on its own, after a failed batch or for a name with a line break | each stderr line, with the same prefix, and a `cannot map` failure line |
| a failed batched `target-path` call, also a batch of one path | none of its stderr. The hint retries each path on its own. For each retry, take the first row of this table that fits |
| a failed `git`, `mktemp` or `rm` call | none of its stderr. The hint adds its own failure line |

## Skill-removal hint: follow-up commit

Before any `git add`, run these three commands. `--untracked-files=all` shows a new file even if `status.showUntrackedFiles` is `no`:

```bash
git -C ~/.local/share/chezmoi status --short --untracked-files=all
git -C ~/.local/share/chezmoi diff -- .chezmoiremove
git -C ~/.local/share/chezmoi diff --cached -- .chezmoiremove
```

Take the first row that fits:

| If | Then |
| --- | --- |
| any of the three commands fails | stop, report the failure, and stage nothing: show the operator each command's output and exit status, and wait |
| they show any change other than the operator's edit, or a staged `.chezmoiremove` that differs from the working copy | stop and ask the operator. Show the three outputs, and wait |
| they show only the operator's edit | commit only `.chezmoiremove` with the next line, so a file that appears after the check stays out |

```bash
~/.agents/skills/chezmoi-sync/scripts/commit-push.sh -m "<msg>" -- .chezmoiremove
```

Another session that edits the checkout between the check and the commit is out of scope.

## Skill-removal hint: reuse warnings

| Part | Rule |
| --- | --- |
| a `reuse:` line | the operator decides about the line and the path it names. Edit the block only after the operator decides |
| if the operator decides to drop the line | drop it in a follow-up commit |
| what the drop changes | tell the operator that the line is gone, and that you do not know whether the path comes back on the next Linux apply. Another line, a pattern, a link or `.chezmoiignore` can still reach or exclude the path |
| what settles it | a check of that path on the pod after the follow-up commit applies there. The monthly report can leave the question open: a managed file and a missing file both stay off its lists |
| before the drop | a Linux apply can delete the path |

## Skill-removal hint: limits

| Limit | Detail |
| --- | --- |
| a push with several commits | `commit-push.sh` runs the hint on its own commit only. Commits from other sessions that the same push sends are not checked |
| the hint over a range | the operator runs `base='<earlier commit>'; commit='<later commit>'; ~/.agents/skills/chezmoi-sync/scripts/skill-removal-hint.sh --base "$base" "$commit"`, with the two IDs in place of the placeholders, in one command. It compares the two endpoint trees, which is what a Linux apply at the later commit sees. A path that the range adds and then deletes does not appear |
| the monthly leftover check | `homelab-monthly-review` runs `~/.agents/skills/chezmoi-sync/scripts/pod-skill-leftovers.sh --wait`, which reports the leftovers it can see on the pod. `--wait` polls until the pod's checkout reaches `origin/master`, because the pod's sync sidecar pulls about every 30 minutes. It starts no poll after 40 minutes, and then runs the audit anyway. It misses an ignored file inside a managed skill |
