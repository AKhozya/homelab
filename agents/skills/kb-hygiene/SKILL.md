---
name: kb-hygiene
description: Use to cross-review agent knowledge (memory files, gotchas, skill .md/.sh, CLAUDE.md, repo docs) for duplication, stale claims or drift, or when asked to "clean up memory/skills", "dedup gotchas", "find stale memory" or run a periodic KB hygiene pass. Knowledge-base maintenance only; not for source-code review.
---

# KB Hygiene Cross-Review

## Why this exists

Agent knowledge (memory, gotchas, skills, CLAUDE.md, repo docs) accretes duplication, stale claims, and drift. This skill finds it and fixes it **without quality loss**.

Core law: **lean ≠ lossy** — keep every why/gotcha/repro/date/SHA. Almost all cross-corpus overlap is complementary-by-design — skill = how-to (canonical), memory/gotcha = why + SHA + history, repo-doc = authoritative mechanics — so bias **KEEP-BOTH**, expect near-zero forced deletes. A pass that cuts substance to look terse is the opposite failure.

## When to use / not

- **Use**: periodic KB sweep; user says "cross-review memory/gotchas/skills", "dedup memory", "find stale gotchas", "do a KB hygiene pass".
- **Not**: source-code/diff review (→ a code review; in Claude Code, the built-in `code-review` skill); a single known-file edit (just edit it).

## Where the memories are

Find the repo's memory folder first (`{MEMORY_DIR}` in `prompts/axis-prompts.md`). If the folder does not exist, run only axes 4 and 6. Put the run line that "Output" asks for in your reply, and tell the user that no memory was checked.

## How to run

### Phase 1 — Find (read-only — 8 axes total, scoped runs pick a subset)

If an axis covers only a few files, check it yourself. Give an axis with a lot of reading to its own read-only agent via the **Agent tool**, `subagent_type: general-purpose` (or `Explore` for pure find). Each returns `file:line + verdict` and makes **NO edits**. The reusable prompts live in `prompts/axis-prompts.md` (shared preamble + one block per axis — paste the preamble plus the axis block into each agent's prompt). The axes are independent, so you can run up to two agents at once (`~/.codex/AGENTS.md`, heading "Shell").

Axis 1's mechanical checks are scripted: run `scripts/index-integrity.sh <MEMORY_DIR>` first (deterministic orphans / dangling index links / broken `[[wiki-links]]`) and give its output to whoever checks axis 1, who then does only the semantic dup + count-drift judgment.

| # | Axis | Scope |
|---|---|---|
| 1 | within-memory dup + index integrity | `memory/*.md` + `MEMORY.md` (orphans, broken `[[links]]`, count drift) |
| 2 | memory/gotchas **stale** | each claim vs live repo/cluster — conservative: mark UNVERIFIED, never delete on a guess |
| 3 | memory ↔ skills | `memory/*.md` vs skill `.md`/`.sh` |
| 4 | skill `.sh` captain-obvious comments | `skills/**/*.sh` |
| 5 | memory/gotchas ↔ **repo truth** | vs `docs/`, the repo's `AGENTS.md`, both `CLAUDE.md` (the global one with the `~/.codex/AGENTS.md` it imports, and `~/.claude/reference/` if it exists), `.claude/review-invariants.md` (repo authoritative; memory copy = drift-risk) |
| 6 | skills ↔ CLAUDE.md (with `~/.codex/AGENTS.md` and `~/.claude/reference/` if it exists) + skill specs | operationalize = keep vs re-declare = dup; shipped+surpassed specs in the repo's plan dir (homelab `docs/plans/`, which git ignores) = report them; the user decides whether to delete them |
| 7 | gotchas ↔ skills | most operational memory, most echoed — don't skip (user-flagged axis) |
| 8 | prose bloat + doesn't-belong | memory-corpus runs: per-file prose-density + RELOCATE (changelog restatements vs HISTORY, dead work, generic knowledge). Validated run 6 — expect most files OK; wins concentrate in session-journal project files |

**Choose the axes that match the request:**

| If the user asks for | Run |
|---|---|
| memory only | axes 1, 2, 3, 5, 7 and 8 |
| skills only | axes 3, 4, 6 and 7 |
| a smaller `MEMORY.md`, or the index is over its size target (17.1KB; sessions read only the first 24.4KB) | no axis. Follow the index recipe in `reference/authoring-guidance.md`. Before you shorten any line, read `~/.claude/reference/memory-index.md` |

In each of these runs, also search the notes for anything retired that month. Notes that still describe a retired thing as current are the most common fault: in run 6, six files did so for one retired gate.

Axis 4's mechanical lint is scripted: run `scripts/lint-skill-scripts.sh [SKILLS_ROOT]`, whose checks `reference-scripts.md` lists. Whoever checks axis 4 then judges only comments that restate the code.

The axes overlap by design (axes 3/5/7 all touch skills↔memory↔repo) → the same `file:line` will surface in several tables. That redundancy is the point — it cross-checks. Do NOT collapse the axis set to avoid it.

### Phase 1.5 — Consolidate

Merge the axis tables into one, deduped by `file:line`. On a verdict conflict for the same finding, **the more conservative verdict wins**: KEEP-BOTH beats DUP-COLLAPSE, UNVERIFIED beats STALE. This is the single source of truth Phase 2 acts on.

### Phase 2 — Fix

Apply findings under the rules in `reference/authoring-guidance.md` — **read it before editing**.

Default KEEP-BOTH + add cross-pointers both ways. Collapse only a true verbatim dup where one side is canonical AND nothing is lost. Shrink-to-pointer ONLY after grepping the target confirms it holds every dropped fact. **UNVERIFIED rows are not fixed** — you (the orchestrator, who can grep the repo / kubectl the cluster a read-only finder could not) verify them, then treat as STALE or OK; never auto-edit on an unverified claim.

## Gates (mandatory)

- **Dual peer-review**: review the CHANGES (losslessness) AND the PLAN; fold both.
- **Lossless gate** after any relocate / shrink-to-pointer: `scripts/lossless-verify.sh OLD NEW...` confirms no SHA/command/port/flag/filename dropped + sweeps for subagent tag-leaks (`scripts/tag-leak-sweep.sh`). Don't trust an agent's self-check (trap table: `reference/authoring-guidance.md`).
- **Peer static pre-commit review** (opposite-family reviewer via `peer-reviewed-implementation/scripts/reviewer-peer`; dispatch it with the command in `peer-reviewed-implementation/reference-review-dispatch.md`) on the as-built diff — this is the TRUTH gate: lossless-verify checks token PRESENCE, not truth; a fix-agent can resurrect a refuted claim only a diff-vs-repo review catches. But VERIFY its findings before acting — reviewers have produced false CRITICALs from misread context. Dated incidents behind both rules: `reference/authoring-guidance.md` traps + `[[reference_review_invariants]]`.
- **chezmoi**: the memory dir IS chezmoi-tracked (`dot_claude/private_projects/.../memory/`). `chezmoi re-add` EXPLICIT files only; status carries unrelated drift. Commit with `chezmoi-sync/scripts/commit-push.sh`, which takes only the files you name. Deleted memory files → `chezmoi forget --force`. Route the sync through `/chezmoi-sync`.

## Output

Produce: (1) the consolidated findings table, (2) a one-line-per-change summary of what was edited and why nothing was lost, (3) the commit SHA(s). Append a dated run line to memory `[[reference_kb_hygiene_review]]` (see its "Run 1 — 2026-06-01" entry for the shape: SHAs, file count, agent count, forced-delete count).

## Scripts

Never hardcode skill word counts: they drift. Run `scripts/skill-sizes.sh`.
Before you run a script, read `reference-scripts.md` for its flags, exit codes and checks.
If you edit `index-integrity.sh` or `lint-skill-scripts.sh`, run its test in `scripts/tests/`. If a subagent writes a file, run `scripts/tag-leak-sweep.sh` on it.

All `set -euo pipefail`, `shellcheck`/`shfmt` clean. grep/sed/find, plus `jq` to read the skill lock — `rg` is a Homebrew program, and a script that runs with a short PATH does not find it.

## Pointers

- `prompts/axis-prompts.md` — the 8 read-only find-agent prompts (shared preamble + per-axis block; axis 8 overrides the preamble output contract).
- `reference/authoring-guidance.md` — full sentences in instruction files, token-efficiency lens, KEEP-BOTH heuristics, verdict→action map, the traps.
- `scripts/` — see § Scripts (index-integrity, skill-sizes, lossless-verify, tag-leak-sweep, lint-skill-scripts, tests/).
- Memory `[[reference_kb_hygiene_review]]` — run history + spec origin (run 1: 2026-06-01).
