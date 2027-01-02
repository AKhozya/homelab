# Agent skills

This folder is a read-only copy of the skills and helper scripts that Claude Code and Codex
use to run this cluster. It is here for readers, and the runbooks in `docs/` call some of its
helpers. No agent loads it.

Last changed: 2027-01-02. The monthly cluster review copies newer versions, so a skill here can
be about a month older than the one in use. If a skill and the cluster's configuration in this repo
disagree, trust the configuration.

The authoritative copy lives in the operator's dotfiles, in `~/.agents/skills/` on the Mac
that runs the agents. `~/.claude/skills/` and `~/.codex/skills/` link into that folder.
Edit a skill or a helper in dotfiles, never here: `scripts/sync-agents.sh --update` overwrites
`skills/` from dotfiles.

## Layout

| Path | Content |
|---|---|
| `skills/<name>/` | one skill: `SKILL.md`, plus any scripts and reference files it uses |
| `skills/_shared/` | helper scripts that several skills call |
| `sync/allowlist.txt` | the skills and helpers that are copied here, one per line |

## Reading the skills

| A skill says | It means |
|---|---|
| `~/.agents/skills/<name>/…` | `skills/<name>/…` in this folder |
| `~/.agents/skills/_shared/<file>` | `skills/_shared/<file>` |
| `~/.claude/CLAUDE.md` or `~/.codex/AGENTS.md` | the operator's private global rules, not published |
| a memory file (`reference_…`, `gotcha_…`, `feedback.md`, `[[…]]`) | the operator's private agent memory, not published |
| a skill with no folder under `skills/`, such as `peer-reviewed-implementation` or `kb-hygiene` | this repo omits the skill. See "What is left out" |
| a helper with no file under `skills/_shared/`, such as `wait-for-room.sh` | this repo omits the helper: it serves the operator's Mac, not this cluster |
| a hook (`~/.claude/hooks/…`, the commit-style hook, the command-safety hook) | a local Claude Code hook, not published |
| a Git hook in `~/.config/git/` | a local Git hook, kept in the operator's private dotfiles |

Some steps call a skill or a script that this repo omits, for example the peer review before a
commit, or the knowledge checks in the monthly review. Those steps work only on the operator's
machines.

The skills keep their home-folder paths because that is how they find each other when they
run. The repo's own conventions (`AGENTS.md`, `CLAUDE.md`, `.claude/`) apply to changes in
this repo; the skills are how the agents carry them out.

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

`--check` also compares the Codex model that the pod writes at every start:

| Source | Check | If it fails |
|---|---|---|
| the `model` line in the Codex `config.toml` heredoc of `apps/claude-telegram/deployment.yaml` | must equal the top-level `model` in `~/.codex/config.toml` | exit 1 until you edit one of the two files. `--update` changes neither |

The script header lists every exit code.
