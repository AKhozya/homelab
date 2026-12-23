---
name: chezmoi-sync
description: "AUTO-FIRE, WITHOUT asking, if you have developed and tested an edit under a chezmoi-managed path (~/.claude, ~/.agents incl. skills, ~/.bashrc, ~/.bash_profile, ~/.inputrc, ~/.local/bin, ~/.gitconfig, ~/.ssh/config, ~/.config, ~/.Brewfile): sync it to the chezmoi source, commit and push to dotfiles. If a test needs the user, ask once, then sync on yes. Covers re-add vs forget, templates and the secret scan."
user-invocable: false
---

# Chezmoi Sync Skill (agent internal)

Sync dotfile edits to chezmoi source + push to dotfiles repo. **This skill is for the agent (Claude or Codex). User does not type `/chezmoi-sync`.**

## Auto-fire trigger (mandatory)

Fire this skill automatically when BOTH conditions hold:
1. **Edit touched a chezmoi-tracked path** (see paths list below).
2. **The change is verified done** — either:
   - The agent tested itself (lint passed, smoke ran, behavior confirmed), OR
   - The agent cannot test (needs cluster, GUI, manual interaction) AND user has confirmed it works.

### Decision rules

| Situation | Action |
|---|---|
| Agent tested + green | Sync + push immediately. NO confirmation prompt. |
| Agent can't test (cluster smoke, manual UI verify needed) | Prompt user once: "Confirm working before I sync to dotfiles?" — on yes, sync + push immediately. |
| Mid-development (still iterating) | Do NOT sync. Wait for "done" signal. |
| Pure docs/comments edit | Sync without test confirmation. |

**Never** ask "should I push to chezmoi?" after a green test (memory: feedback.md `Chezmoi push — no ask`).

## Tracked paths

- `~/.claude/**` (settings, hooks, agents, projects/memory; `skills/` entries are symlinks)
- `~/.agents/**` (canonical skill sources — `~/.claude/skills/` and `~/.codex/skills/` symlink here; skill edits land in this tree and MUST fire this sync)
- `~/.bashrc`, `~/.bash_profile`, `~/.inputrc`, `~/.gitconfig`, `~/.ssh/config`, `~/.hushlogin`
- `~/.config/**` (nvim, gh, git, starship, ghostty)
- `~/.Brewfile`, and the scripts in `~/.local/bin` that `dot_local/bin/` holds (`fr`, `sw_update`, `brewfile-sync` and others)
- macOS-only: `~/Library/Application Support/k9s/**`, ghostty config

## Decision Tree

1. **`chezmoi status`** — see drift first.
2. Status flags (col1 = source vs last-apply, col2 = actual vs target):
   - `MM` = dest modified locally + target differs. Likely re-add.
   - `DA` = source has, dest missing. `chezmoi forget` if obsolete.
   - `AA` = new file, not yet tracked. `chezmoi add`.
3. **`chezmoi diff`** — see exact lines. `+` = source-side, `-` = dest-side.
4. Decide per file:
   - Already tracked + want local edits in source → `chezmoi re-add <path>`
   - New file → `chezmoi add <path>`
   - Source has stale entry not in dest → `chezmoi forget --force <path>`
   - Timestamp-only diff (e.g., `known_marketplaces.json` `lastUpdated`) → **skip**

## Commands

```bash
chezmoi status
chezmoi diff
chezmoi re-add <path>            # tracked file, push dest→source
chezmoi add <path>               # new file
chezmoi forget --force <path>    # untrack (--force skips TTY prompt)
chezmoi managed | grep <name>    # check tracked
chezmoi source-path <dest-path>  # find source location
```

## Commit + push (after sync)

```bash
git -C ~/.local/share/chezmoi status --short
~/.agents/skills/chezmoi-sync/scripts/commit-push.sh -m "<single line, no AI-agent mention>" -- <source paths>
```

Run each line as its own command and read its exit status. Then follow § "Skill-removal hint".

**`<source paths>`** are the files this sync changed, one argument per file: the path from the top of the source, or the absolute path that `chezmoi source-path <dest-path>` prints. Never name a folder.

| Case | Arguments |
| --- | --- |
| a changed or new file | its path |
| a file that `chezmoi forget` deleted | its path |
| a rename | both paths |
| a new folder | each file this sync created in it, and no other. `status --short` shows the folder as one line; `git -C ~/.local/share/chezmoi status --short --untracked-files=all` lists its files, another session's included |

**Other sessions share the source repo**, and they leave files in it, staged or not. The script builds its commit from a private index, so only the named files go in, and the shared index keeps what other sessions staged. It runs `.githooks/pre-commit` (gitleaks included) on that commit, runs the hint on it, and pushes the branch up to that commit, not past it.

| Exit | Means | Then |
| --- | --- | --- |
| 0 | committed and pushed | follow § "Skill-removal hint" |
| 1 | committed; the push failed or its result is unknown | do not run the script again. Show the operator the whole output and wait |
| 2 | usage error, or `HEAD` is not on a branch | fix the call |
| 3 | a file is refused or matches nothing, or the change reaches a path you did not name (a file that became a folder) | fix the list of files |
| 4 | nothing to commit in the named files | check the list of files |
| 5 | a git step failed, or the pre-commit hook failed or is missing, or the commit failed | if the last line says `the unsigned retry failed too`, show the operator the whole output and wait. Otherwise read the last line and fix the cause |
| 6 | another session moved or switched the branch, or has a merge, cherry-pick, revert or rebase in progress; or HEAD does not name the `--expect-branch` branch; or the branch is not at the `--expect-tip` commit | wait until that session is done. If you passed `--expect-branch`, read the branch again, and run the script again only if HEAD names the branch you mean to commit to. If you passed `--expect-tip`, fetch again, and run the script again only if the local and upstream tips match, passing that tip. Otherwise run it again after the wait |
| 8 | committed and pushed, but the shared index entry of a named file was left as it was | show the operator the lines that name each file, and wait before you stage anything |

After exits 2 to 6, this run has not moved the branch or written the shared index. A pre-commit hook that fails can still have changed files in the working tree, so check `status --short` after exit 5.

**A push can send other sessions' commits**, because they commit to the same source repo. That is fine: those commits are the user's own dotfiles work. The script marks each commit it did not make with `[not this run]`. Name each marked commit in your report.

| If the script prints | Then |
| --- | --- |
| `pushed <old>..<new>` and a list | the list is what the push sent |
| `created <branch>` and a list | the push created the branch. The list is an estimate from the local remote-tracking refs |
| `the push sent no commits` | the remote already had the commit |

| Case | Observed |
| --- | --- |
| 2026-12-07 push, range `7fe940d..6a3ebd4` | `6a3ebd4` was this session's; `c790df0` was another session's memory commit |

**If the push must carry only your commit**, pass `--expect-tip <commit>`, where `<commit>` is the upstream tip you fetched and found equal to the local tip:

| If | Then |
| --- | --- |
| the local branch is not at `<commit>` | exit 6; this run commits nothing |
| the remote branch is not at `<commit>` when the script pushes | git refuses the push (a lease on `<commit>`): exit 1, and the new commit stays on the local branch |

**If you checked the branch before the run**, also pass `--expect-branch <name>`. Read `<name>` before the tips you check. If HEAD names another branch when the script starts, it exits 6 and commits nothing. Without it, the script cannot see a switch made before it starts. If the other branch and its remote branch are at `<commit>`, the commit and the lease both pass, and the commit lands on the other branch.

Read the name with `git symbolic-ref -q HEAD` and remove `refs/heads/`. `git symbolic-ref --short HEAD` prints `heads/<name>` if a tag has the same name.

`brewfile-sync from-brew` uses both options.

**Always use `git -C ~/.local/share/chezmoi`** — `cd && git` breaks safe-bash allow pattern.

**If 1Password cannot sign the commit**, the script retries it once unsigned and says so. Its output then holds an `error: 1Password:` line. If 1Password is locked, for example by a locked screen, an unsigned commit is fine (the user's rule). Do not stop to ask for an unlock first.

## Gotchas

- **The safety hook refuses a whole-tree stage or commit in the source** (`git add -A`, `add .`, `add -u`, `commit -a`) and names `commit-push.sh` instead. Only the agent CLI's Bash tool runs that hook, so the hook never refuses Codex.
- **A plain `git commit` with no paths records everything already staged**, other sessions' files included. The hook does not refuse it.
- **Source path uses `private_` / `dot_` prefixes (and sometimes `.tmpl`)**: `~/.claude/settings.json` → `dot_claude/settings.json.tmpl`. Use `chezmoi source-path` to find.
- **If `source-path` says "not managed" for a skill file**, read reference-edge-cases.md before you conclude the file is untracked.
- **A skill file can be under edit by another session right now.** If you need the incident, read reference-edge-cases.md § "Two sessions editing one skill file". Check `ls -l` mtime before editing, prefer small exact-match edits over a rewrite, and after editing grep for the other session's sections to prove you did not clobber them.
- **`chezmoi apply <file>` does not create a missing parent folder**: it fails with `stat …: no such file or directory`. If the target's folder is new, apply the folder.
- **Quote a path in a template with `shellQuote`, not `squote`**: `squote` wraps the text in `'…'` without escaping a `'` inside it. For a JSON value that holds a shell command, use `{{ … | shellQuote | toJson }}`.
- **Templates**: `.bashrc`/`.bash_profile`/`.inputrc`/`.ssh/config`/`.claude/settings.json` are `.tmpl` files (OS-gated `{{ .chezmoi.os }}` etc.). Edit the `.tmpl` directly in source — `re-add` writes raw and breaks templating.
- **Live-ahead-of-template drift → NEVER `chezmoi apply`**: if an earlier session edited LIVE `settings.json` (model, enabled plugins) but never synced to the `.tmpl`, `chezmoi diff` shows the stale template as the "target" — `chezmoi apply`/`update` would REVERT live (disable a plugin, flip model). CHECK `chezmoi diff <file>` first; if live is truth, sync live→template by editing the `.tmpl` DIRECTLY (not `re-add` — breaks `{{ }}`; not `apply` — reverts live), then `chezmoi diff` empty = reconciled. If you need the incident, read reference-edge-cases.md § "Live-ahead-of-template drift incident".
- **Plugin marketplace timestamps**: `.claude/plugins/known_marketplaces.json` `lastUpdated` drifts every session. Skip unless plugins changed.
- **`.chezmoiignore` linux-side**: excludes mac-only files (Library, Brewfile, ghostty, starship.toml, .ssh, source-code, macos-defaults.sh) — don't track those for linux nodes.
- **Secret leak**: pre-commit chezmoi hook may scan with `--secrets`. For known-safe files (plugin caches), pass `--secrets ignore` if blocked.
- **A new skill needs a homelab publish decision.** homelab's `scripts/sync-agents.sh` stops on a skill folder that neither homelab's `agents/sync/allowlist.txt` nor `~/.config/sync-agents/denylist.txt` names. If you add a skill folder under `~/.agents/skills`, ask the user which list it goes in. homelab is public, so read the skill before you add it to the allow list.
- **A deleted skill file stays on Linux machines** unless a line of `.chezmoiremove` covers it. `commit-push.sh` runs `skill-removal-hint.sh`, which suggests Linux block lines for the operator. It never edits the block and never stops the push. Follow § "Skill-removal hint".
- **A deleted memory file stays on Linux machines too**, the Telegram bot included. Follow § "Deleted memory files".
- **A block line also deletes a later skill that reuses its path.** If the hint's report has status 1 and holds a `reuse:` line, the operator decides about it. Follow reference-edge-cases.md § "Skill-removal hint: reuse warnings".

If the change must reach the K3s nodes, read reference-edge-cases.md § "After dotfile sync to nodes".

If you want the whole sync as one block, read reference-edge-cases.md § "End-to-end fast path (after verified done)".

## Deleted memory files

The skill-removal hint does not cover files under `~/.claude/projects/*/memory/`, so edit the Linux block of `.chezmoiremove` yourself. Write each path relative to the home folder, for example `.claude/projects/-Users-akhozya/memory/ecc_tooling.md`.

| If you | Then |
| --- | --- |
| delete, merge or rename a memory and run `chezmoi forget` on its old path | add the old path to the block. Commit the `.chezmoiremove` change and the file deletion together |
| create a memory at a path that the block lists | delete that line in the same commit. If the line stays, the first `chezmoi apply` on Linux installs the file. Every later one stops with `inconsistent state`, so the bot gets no more dotfiles updates |
| want a memory folder to match dotfiles exactly | do not mark it `exact_`: `chezmoi apply` would delete each memory that is not in dotfiles yet |

## Skill-removal hint

`commit-push.sh` runs the hint on the commit it made, against that commit's first parent, after the commit and before the push. No hint result stops the push, and the script's exit status never carries the hint's: read the report from the output.

**Each command's status.** Run each command of the sync as its own command and read its exit status, the inspection commands included. A command that fails without printing anything still counts as failed.

**A commit outside the script.** If you make a dotfiles commit some other way, run the hint on that commit, then push. Push even if the report asks you to wait; then follow the report rules below. Put the commit's ID in place of `<commit ID>`, and keep the assignment in the same command as the call:

```bash
commit='<commit ID>'; ~/.agents/skills/chezmoi-sync/scripts/skill-removal-hint.sh "$commit" || true
```

This applies if the commit does any of these:

- it adds or deletes a path under `dot_agents/skills`, `dot_claude/skills` or `dot_codex/skills`;
- it changes a `symlink_` marker under those folders (a retargeted marker counts);
- it changes `.chezmoiremove` at the repository root (an added line counts).

### The report

| Part | Rule |
| --- | --- |
| the report | the hint writes nothing to stderr. If the hint made a temp folder, it tries to remove the folder when it exits. Then it prints one report on stdout: `skill-removal hint report begins`, every line it collected, then `skill-removal hint report ends; exit status <n>`, where `<n>` is its exit status. Every line ends with a line break |
| the collected lines | the note, suggestions, `reuse:` warnings, the hint's own failure lines, which start with `skill-removal hint failed`, and the stderr lines it keeps, each with the prefix `skill-removal hint stderr: `. A kept stderr line from a command that succeeds leaves the status as the rest of the run gives it. reference-edge-cases.md § "Skill-removal hint: stderr" says which stderr the hint keeps |
| a complete report | find the last `skill-removal hint report begins` line in the output. The report is complete only if a `skill-removal hint report ends; exit status <n>` line with its final line break follows it. Read the status from the last such end line after the last begin line. An earlier report before a later begin line never counts |
| an incomplete last line | if the output ends with a line that has no final line break, the report is incomplete, whatever complete end line comes before it, even if that last line looks like an end line. No line counts as a suggestion |
| no complete report | if the script committed but its output holds no complete report, show the operator the whole output, and wait. No line counts as a suggestion. Causes: the hint is not installed, a signal stopped it, or the output stops before the end line's final line break |
| a failure line | `skill-removal hint failed …` names the commit ID if the hint resolved it, and the reason. If chezmoi cannot map a path, the reason names that path and the commit whose tree holds it |

### If a command fails

| Part | Rule |
| --- | --- |
| the failure rule | if an inspection command (`chezmoi status`, `chezmoi diff`, `git status --short`) or a source update (`chezmoi re-add`, `add` or `forget`) fails, or the script exits 1 or 8, in either workflow (the one above or the fast path), show the operator every command's output and exit status, the hint's report included. Wait for the operator before any follow-up commit |
| exit 1 | make no claim about what `origin` received: a failed push can still have updated it. The operator reads `origin` |
| exits 2 to 6 | the script stopped before it moved the branch, so the hint did not run. The exit table in § "Commit + push (after sync)" says what to do |
| the failure rule and the report | the failure rule applies whatever the report says. The next table still says what each report status asks of the operator |

### What the report asks

| If | Then |
| --- | --- |
| no command failed, and the report's status is 0 with no line in it | the hint found nothing; go on |
| the report's status is 0 but it holds a line | show the operator the whole report and wait before any edit. No line counts as a suggestion |
| the report's status is other than 0 and 1 | the check stopped early. Show the operator the whole output, report included, and the status, and wait. Do not rerun the hint on your own: the operator decides whether and how to check again (the range call in reference-edge-cases.md § "Skill-removal hint: limits"). No other row of this table applies. This holds whatever the report holds, also a line that looks like a valid suggestion or warning |
| the report's status is 1 | show the operator the whole report and the status, and wait once for the operator's decisions before any block edit. For what each kind of line asks, read reference-edge-cases.md § "Skill-removal hint: report lines" |

For a follow-up commit, reuse warnings and the hint's limits, read the "Skill-removal hint" sections of reference-edge-cases.md.

## Pre-commit gate (mandatory — mirrors homelab pre-commit review loop)

If only config values change, skip this gate. If every changed file is under `~/.claude/projects/*/memory/` and is a memory note or the `MEMORY.md` index, skip this gate too. Agents write these notes many times a day. Other docs and Markdown changes, SKILL.md text included, get the peer review (steps 2–4): nothing tests a doc, so a wrong fact outlives a wrong line of code.
Any NEW or substantively CHANGED script/skill logic (`.sh`, `.py`, hook, SKILL.md workflow steps):

1. **Lint matrix** — every touched file type, all must pass:
   | Type | Gate |
   |---|---|
   | `.sh`, `.bash`, or a file with no dot in its name whose shebang runs bash (CI's rule) | `shellcheck` and the CI version of shfmt (below) |
   | `.py` | `uv run --with ruff ruff check` |
   | YAML | `yamllint` (K8s YAML → `/homelab-yaml-validate`) |
   | JSON | `jq empty <file>` |
   | TOML | `taplo check` |
   | `.js`/`.ts` | `node --check` / `bunx tsc --noEmit` if tsconfig present |

   From the root of the dotfiles source tree you are syncing, read the formatter tag with `tag=$(yq -er '.env.SHFMT_VERSION' .github/workflows/validate.yaml)`. Compare it with `shfmt --version` after removing a leading `v` from each. Use the first row that applies.

   | If | Then |
   | --- | --- |
   | The tag lookup fails | Report the error and stop before committing. |
   | The versions match | Run `shfmt -i 2 -d "$file"` on each touched shell file. |
   | shfmt is missing or the versions differ | Run `go run "mvdan.cc/sh/v3/cmd/shfmt@v${tag#v}" -i 2 -d "$file"`. Go may need network access. |

   If the formatter reports a diff, apply it with the same formatter using `-w`, then rerun `-d`. If it reports an error, stop before committing and report the error.

2. **Peer static review** — resolve the opposite-family reviewer with `peer-reviewed-implementation/scripts/reviewer-peer`, and take the action `peer-reviewed-implementation` (step 7) gives for its return value, `self-review` included. The review is file-reads only. Report the result of each check that ran (lint matrix, tests), and name each check you skipped. Ask for a verdict in one message. Include intent + tested behaviors in the prompt.
3. First follow the round table in `~/.codex/AGENTS.md` (heading "Round table"): cover the unchecked areas, then read the round outcome. That heading also says how to count a finding you dispute and when to call the council. If the round table calls for fixes, verify each finding against the code. If a finding is unclear, ask about it before you fix anything. If a finding is incorrect or asks for an unnecessary change, record why you dispute it. Fix the rest in severity order and re-test each fix. If the round table calls for another round, re-review the change since the last round, with each open finding, its disposition and the current text of the lines it cites.
4. If the round table permits a commit, commit and push. If it says to stop, give the open findings to the user.

If you need the reason for the pre-commit gate, read reference-edge-cases.md § "Why the pre-commit gate exists".

## Tools Allowed
- `Bash(chezmoi *)`
- `Bash(git -C ~/.local/share/chezmoi *)`
- `Bash(~/.agents/skills/chezmoi-sync/scripts/commit-push.sh *)`
- `Edit`, `Write`, `Read`
