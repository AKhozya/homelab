# Agent skills and rules

This folder is a read-only copy of the skills, helper scripts and rules that Claude Code
and Codex use to run this cluster. It is here for readers. No tool loads it.

The authoritative copy lives in the operator's dotfiles, in `~/.agents/skills/` on the Mac
that runs the agents. `~/.claude/skills/` and `~/.codex/skills/` link into that folder.
Edit a skill, a helper or the Codex rules in dotfiles, never here:
`scripts/sync-agents.sh --update` overwrites `skills/` and `rules/AGENTS.global.md` from
dotfiles. `rules/CLAUDE.global.md` is the one file edited here, by hand.

## Layout

| Path | Content |
|---|---|
| `skills/<name>/` | one skill: `SKILL.md`, plus any scripts and reference files it uses |
| `skills/_shared/` | helper scripts that several skills call |
| `rules/CLAUDE.global.md` | the global Claude Code instructions, edited by hand for publication |
| `rules/AGENTS.global.md` | the global Codex instructions, copied unchanged |
| `sync/allowlist.txt` | the skills and helpers that are copied here, one per line |

The rule files are not named `CLAUDE.md` or `AGENTS.md`, because Claude Code loads a
`CLAUDE.md` from any folder it reads a file in.

## Reading the skills

| A skill says | It means |
|---|---|
| `~/.agents/skills/<name>/…` | `skills/<name>/…` in this folder |
| `~/.agents/skills/_shared/<file>` | `skills/_shared/<file>` |
| `~/.claude/CLAUDE.md` or `~/.codex/AGENTS.md` | `rules/CLAUDE.global.md` or `rules/AGENTS.global.md`. `~/.claude/CLAUDE.md` imports the Codex rules through `@~/.codex/AGENTS.md`. If a pointer to the Claude file names an imported section, see `rules/AGENTS.global.md`. The Claude export leaves out personal sections, so a pointer can name a section it no longer has |
| a memory file (`reference_…`, `gotcha_…`, `feedback.md`, `[[…]]`) | the operator's private agent memory, not published |
| a skill with no folder under `skills/`, such as `peer-consultation` or `avoid-ai-writing` | this repo omits the skill. See "What is left out" |
| a helper with no file under `skills/_shared/`, such as `wait-for-room.sh` | this repo omits the helper: it serves the operator's Mac, not this cluster |
| a hook (`~/.claude/hooks/…`, the commit-style hook, the command-safety hook) | a local Claude Code hook, not published |
| a Git hook in `~/.config/git/` | a local Git hook, kept in the operator's private dotfiles |

The skills keep their home-folder paths because that is how they find each other when they
run. The repo's own conventions (`AGENTS.md`, `CLAUDE.md`, `.claude/`) apply to changes in
this repo; the skills are how the agents carry them out.

## The review loop

Every substantive change in this repo, a docs-only one included, gets a static review from the other
model family before the commit. Start with these:

| File | Role |
|---|---|
| `skills/peer-reviewed-implementation/SKILL.md` | the workflow: plan, spike the unknowns, peer-review the plan, implement, peer-review the code |
| `skills/peer-reviewed-implementation/scripts/reviewer-peer` | names the reviewer family and the review effort. If you pass `review`, it dispatches one review over one file and returns a verdict or a failure exit code |
| `skills/peer-reviewed-implementation/reference-review-dispatch.md` | the command for each author family, the exit codes and how to build the review file |
| `../AGENTS.md`, "Pre-commit review loop" | when a review round lets a commit through |

## What is left out

| Class | Why |
|---|---|
| third-party skills installed from other repos | not the operator's work; each has its own upstream |
| the operator's own skills that are not about this cluster | out of scope for this repo |
| tests and self-checks of the scripts | they stay in dotfiles with the scripts. A skill can still name one |
| helpers with no caller, or used only by the dotfiles CI | nothing here would run them |
| Claude Code hooks and settings, and Git hooks | local to one machine |
| agent memory | private notes |

`sync/allowlist.txt` names what is in. The list of what is out stays in dotfiles, because it
names every installed skill.

## Refreshing

On the operator's Mac, from a worktree of this repo:

```bash
scripts/sync-agents.sh --update   # copy the allowlisted sources; writes nothing if any check fails
scripts/sync-agents.sh --check    # exit 0 when this folder matches dotfiles and the pod's Codex model matches the Mac's
```

| Both modes | Entries or content |
|---|---|
| refuse | a symlink, a `CLAUDE.md`, an `AGENTS.md`, a dot entry other than `.DS_Store` |
| scan for | secrets (`gitleaks` with the repo's `.gitleaks.toml`), and a list of private names kept in dotfiles |

`--check` compares each rules export with its source:

| Export | Check | If it fails |
|---|---|---|
| `rules/CLAUDE.global.md` | line 1 must record the sha256 of `~/.claude/CLAUDE.md`. The hash covers that file only, not the `~/.codex/AGENTS.md` it imports | exit 1 until a hand edit of the export records the new sha256 |
| `rules/AGENTS.global.md` | byte comparison with `~/.codex/AGENTS.md` | exit 1 until `--update` copies it again |

`--check` also compares the Codex model that the pod writes at every start:

| Source | Check | If it fails |
|---|---|---|
| the `model` line in the Codex `config.toml` heredoc of `apps/claude-telegram/deployment.yaml` | must equal the top-level `model` in `~/.codex/config.toml` | exit 1 until you edit one of the two files. `--update` changes neither |

The script header lists every exit code.
