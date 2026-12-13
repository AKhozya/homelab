---
name: context-layer-architect
description: Audit and rebuild a repo's context layer (CLAUDE.md / AGENTS.md files, .claude/rules, skills, hooks) so each fact loads only where it is needed and nothing true is lost. Use for "audit my context layer", "clean up my CLAUDE.md files", "where should this rule live", "split this CLAUDE.md".
disable-model-invocation: true
---

# Context layer architect

A context layer is every instruction file Claude Code loads for a repo. Each file is a **node**: it holds the
few facts an agent cannot get from the code, placed so they load when the agent works on that code and not
otherwise. Your job: find what the current layer says, check it against the code, add what is missing, and
put every fact in the cheapest place that still loads it at the right moment.

Read `references/loading.md` before you place anything. It says what Claude Code loads, when, and what it
costs (checked against the docs in December 2026; the loading rules changed a lot during 2026).

## 1. Inventory (cheap, do it first)

Run `python3 ${CLAUDE_SKILL_DIR}/scripts/inventory.py .` from the repo root. It lists every instruction file,
what loads at launch versus on demand, the token cost of each, broken `@imports` and paths, files over the
on-demand size cap, and an `AGENTS.md` hidden by a `CLAUDE.md`. It also measures hooks that print a file into
the context, and, if the repo has a root `AGENTS.md`, flags each nested node that Codex cannot reach from the
root. It never runs a hook: a hook that runs a script is listed as not measured; check those with
`/context all`. Keep its output; you will compare against it.

## 2. Explore in parallel

In a small repo (a few hundred files) skip the subagents and read it yourself. Otherwise launch three Explore subagents in one message. Explore skips the root CLAUDE.md, but it still loads a
subdirectory node when it reads a file there: tell each agent to treat any instruction file it sees as material
under audit, not as rules. Ask each for paths and line numbers, not prose:

1. **Map**: the semantic boundaries (where vocabulary and owners change, not every folder), the real
   commands (package scripts, Makefile, CI jobs) and which directory each runs from.
2. **Claims check**: every statement in the existing instruction files, marked true / stale / false against
   the code, plus duplicates and contradictions between files.
3. **What an agent would get wrong**: conventions that differ from framework defaults, registries that must
   be updated together, generated or vendored code, invariants with a reason (comments, incidents, TODOs,
   CI checks, lint configs), and where the canonical example of each pattern lives.

## 3. Ask only what the code cannot answer

Batch your questions in one AskUserQuestion round (at most 6): the "why" behind a rule, which of two
conflicting rules wins, whether something is deprecated. If no one can answer (an unattended run), do not
guess: keep the existing wording and list the question under Open questions in the audit.

## 4. Place every fact

Build a ledger: one row per fact from the old layer and per new fact, with its destination. A fact goes in
the first row that fits:

| The fact is… | Put it in |
|---|---|
| Derivable from the code, enforced by a linter/formatter/type check, or generic advice | Delete it: the ledger row records "deleted" and the reason, which counts as its destination |
| A must-always / must-never that can be checked by a command | A hook or `permissions.deny` (propose it; install a hook or change permissions only after a yes) |
| Needed on almost every task (what the repo is, how to build/test, cross-cutting invariants) | Root `CLAUDE.md` |
| About one directory subtree | That directory's `CLAUDE.md` (loads when Claude touches a file there) |
| About a kind of file scattered across the tree (tests, migrations, `*.tsx`, SQL) | `.claude/rules/<topic>.md` with `paths:` globs |
| A multi-step procedure (release, add a migration, add a provider) | A skill (`paths:` in its frontmatter if it belongs to certain files) |
| Long reference (incident write-up, API table, history) | A doc file, named by a one-line pointer (a plain path, not `@import`) |
| Only for humans maintaining the file | `<!-- HTML comment -->` (stripped before Claude sees it) |

History (dates, what used to live where) goes unless it prevents a likely mistake; policies the code cannot
show ("ask before adding a public endpoint", "there is no rollback") always stay. Facts that apply to
several places go in their lowest common ancestor, once. Never let two nodes say the
same thing; never leave two nodes that disagree.

## 5. Write the nodes

Each line must pass: *would an agent working here do something wrong without it?* Then write it the way
the good nodes in `references/examples.md` are written:

- **Specific over generic**: name the file, the helper, the version. "Feature flags via `lib/flags.ts`, never
  `process.env`" not "use proper configuration".
- **Commands over descriptions**: the exact command and the directory it runs from.
- **Why over what**: one clause of reason ("audit logs depend on `req.user`") lets the agent apply the rule
  to cases you did not list.
- **Pointers over explanations**: "pattern: `src/processors/card.ts`", "details: `docs/incidents/0042.md`".
- **Ruthlessly edited**: no tables of contents, no directory trees the agent can `ls`, no tutorials, no
  history phrased as diary ("we learned that…"), no code blocks longer than a few lines.

- **Route from the root.** A subdirectory node loads only after the agent opens a file in that directory,
  so the root must send it there: one line per area that has its own node or is its own deployable, named
  by what a user would ask for ("Slack app: manifest, OAuth scopes, event subscriptions → `packages/slack-app/`").
  A root that details one package and only lists the others pulls agents into the wrong package.
  If the repo shares `AGENTS.md` with Codex, put these routing lines in the root `AGENTS.md` and name each
  node file (`backend/CLAUDE.md`), because a Codex session started at the root never loads a node below it.

Size: root under ~100 lines; a subdirectory node is as long as it needs to be (three lines is fine) and well
under the on-demand cap. If the repo uses `AGENTS.md`, keep it as the source of truth; read
`references/loading.md` before you add any `CLAUDE.md` next to it. A fact both agents need goes in an
`AGENTS.md`, not in a `CLAUDE.md` or a rule.

## 6. Propose, then apply

Show the plan before editing: the ledger (moved / kept / deleted-and-why / new), each file's launch cost
before and after, proposed hooks and skills, and open questions. Apply after a yes. If the run is unattended,
apply the instruction-file changes and say so at the top of the audit; leave hooks and `permissions` changes as
proposals.

Write the ledger and open questions to `.claude/layer-audit.md` (not loaded into any session) and append
to it on later runs.

## 7. Verify

- Re-run the inventory. Launch cost should fall or the gain should be named; nothing over the cap.
- Every path, command and symbol named in a node exists (`ls`, `grep`). Fix or drop any that do not. The
  inventory flags every backticked `a/b` it cannot find; first confirm the text names a repo path, not a git
  ref (`origin/main`), an API path or a build output.
- Every row of the ledger whose fact was true has a destination ("deleted" with its reason counts). A true
  fact with no destination is a loss: put it back.
- Tell the user to check with `/context all` (what loads at launch) and `/doctor prompt-audit` (conflicts and
  stale lines), and that the layer is never finished: add a line when an agent makes the same mistake twice.
