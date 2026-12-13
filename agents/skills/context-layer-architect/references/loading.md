# How Claude Code loads the context layer (checked against code.claude.com/docs, 2026-12)

Re-check `https://code.claude.com/docs/en/memory.md` if this file is more than a few months old.

## When each file loads

| File | Loads | Cost |
|---|---|---|
| `CLAUDE.md`, `.claude/CLAUDE.md`, `CLAUDE.local.md` in the launch dir and every dir above it | At launch, top dir first | Every session. Root survives `/compact` (re-read from disk) |
| `@path` imports inside any of those | With the file that imports them (max 4 hops) | Same as the importer. **Imports organise; they never save tokens** |
| `.claude/rules/*.md` with no `paths:` | At launch, like `.claude/CLAUDE.md` | Every session |
| `.claude/rules/*.md` with `paths:` globs | When Claude reads/edits/writes a matching file (Read/Edit/Write, or `cat`/`head` of one file) | Only on matching work |
| `CLAUDE.md` in a subdirectory below the launch dir | When Claude reads/edits/writes a file in that subdirectory | Only on work there; reloads on demand after `/compact` |
| Skill `description` (+ `when_to_use`) | At launch, in a listing capped at ~1% of the context window, each entry ≤1,536 chars | Small, every session |
| Skill body (`SKILL.md`) and its files | When invoked (by `/name` or by Claude matching the description, or a matching `paths:`) | Only when used |
| Nested skills in `<subdir>/.claude/skills/` | Become available once Claude works on files in that subdir | — |
| `AGENTS.md` | Read natively **only if no `CLAUDE.md`/`.claude/CLAUDE.md`/`CLAUDE.local.md` exists in the launch dir or above** (default setting) | Like CLAUDE.md |
| Block HTML comments `<!-- … -->` | Stripped before injection | Free |
| `permissions.deny`, hooks that print nothing | Never in context; enforced by the client | Free, and the only hard enforcement |
| Plain stdout or `additionalContext` of a `SessionStart` hook | At the start of the conversation, before the first prompt | Every session |
| Plain stdout or `additionalContext` of a `UserPromptSubmit` hook | With every prompt | Every prompt |

## Traps

- **Hook output over 10,000 characters is not delivered.** Claude Code saves it to a file and gives Claude
  the path and a preview of up to the first 2,000 characters, without asking Claude to read the rest
  (code.claude.com/docs/en/hooks, "JSON output"). A hook that `cat`s a long doc delivers only its start.
  The inventory counts such a hook as 2,000 characters, an upper estimate.

- **Adding a CLAUDE.md to an AGENTS.md repo hides AGENTS.md** from Claude. If both must exist, make the
  CLAUDE.md start with `@AGENTS.md` (an import, not the words "read AGENTS.md") and add only Claude-specific
  lines below it. A subdirectory with both: Claude reads that dir's CLAUDE.md, not its AGENTS.md.
- **On-demand files have a size cap.** A subdirectory CLAUDE.md, its imports, or a path-scoped rule over
  40,000 characters (200K-context sessions; 150,000 on 1M-context sessions with current models) is cut off;
  Claude sees the start and a note to read the rest. The cap applies from Claude Code v2.1.309.
  Split it into several rules files instead.
- **Subdirectory nodes do not load at launch.** A rule an agent needs *before* it opens any file in that
  directory (e.g. "never create files under `generated/`") belongs in the root or a path-scoped rule that
  matches where the agent would be working, or a `permissions.deny`.
- **Explore and Plan subagents skip CLAUDE.md** (they still lazy-load subdirectory nodes when they read
  files there). Custom subagents load it unless `omitClaudeMd: true`.
- **Contradictions are resolved arbitrarily.** Root, nested, rules, user `~/.claude/CLAUDE.md` and
  `~/.claude/rules/` all concatenate; none overrides another.
- Instructions are context, not configuration. "Never X" that must hold every time needs a hook.
- Personal or per-machine notes belong in `CLAUDE.local.md` (gitignored) or auto memory, not the shared file.
  Claude's auto memory (`~/.claude/projects/<repo>/memory/`) already keeps learnings and corrections.

## Codex reads only AGENTS.md-family files (checked against developers.openai.com/codex/guides/agents-md, 2026-12)

| Codex reads | When |
|---|---|
| `~/.codex/AGENTS.override.md`, else `~/.codex/AGENTS.md` | At the start of each run |
| In each folder from the project root down to the launch folder: `AGENTS.override.md`, else `AGENTS.md`, else a name from `project_doc_fallback_filenames` | At the start of each run; one file per folder |
| Never: `CLAUDE.md` (unless listed as a fallback name), `.claude/rules/`, `@path` imports, or a node in a folder below the launch folder | — |

The combined size stops at `project_doc_max_bytes` (32 KiB by default; check `~/.codex/config.toml`).

So in a repo whose `AGENTS.md` is shared:

- A fact in a `CLAUDE.md`, a rule or a hook is Claude-only. Mark it so in the ledger.
- A nested `AGENTS.md` reaches Codex only if it lies on the path from the root to the folder Codex starts in
  (`backend/AGENTS.md` loads for a start in `backend/` or `backend/api/`). A Codex session started at the
  root, as a peer reviewer usually is, needs a routing line in the root `AGENTS.md` that names the file.

## Sizes the docs give

- Target under 200 lines per CLAUDE.md; Claude Code warns at startup for long files and for a large total.
  This skill aims lower for the root (~100) because the root loads on every task.
- The old "~150 instructions" ceiling and fixed line budgets per level are folklore; measure launch tokens
  with the inventory script or `/context all` instead.

## Built-in tools that overlap this skill

- `/init` drafts a first CLAUDE.md (`CLAUDE_CODE_NEW_INIT=1` makes it interactive and offers skills/hooks).
- `/doctor` proposes trims of derivable content; `/doctor prompt-audit` finds conflicts, stale paths and
  lines written for older models. Run it after this skill as a second check.
- `claudeMdExcludes` (settings) skips other teams' nodes in a large monorepo.
