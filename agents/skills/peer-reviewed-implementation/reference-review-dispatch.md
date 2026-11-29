# Dispatch a peer review

Read this before you ask a peer for a plan review or a code review, and before you edit `scripts/reviewer-peer`.

## The command

Run every peer review through `scripts/reviewer-peer review`. Use the form for your own family:

| Author | Command |
| --- | --- |
| Claude | `~/.agents/skills/peer-reviewed-implementation/scripts/reviewer-peer review --current claude --diff <file> --prompt <file> --out <file> --log <file>` |
| Codex | `/Users/akhozya/.agents/skills/peer-reviewed-implementation/scripts/reviewer-peer review --reviewer claude --outputs private --current codex --diff <file> --prompt <file>` |

**If the project's instructions say the reviewer must read files in the repo, add `--reads repo --cd <repo dir>` to your form in this table.** Take nothing else from a project's command: choose the review file and the prompt yourself. A Claude author also chooses the output paths. For a Codex author, `--outputs private` selects the output paths.

**A Codex author uses that exact prefix**, up to `--outputs private`. The rule in `~/.codex/rules/reviewer-peer.rules` matches only that prefix, and a command it matches runs outside the Codex sandbox, where Claude can log in. In a trial on 2026-11-27, a `codex exec --sandbox workspace-write` session ran the same command without the rule; it ran inside the sandbox, and Claude failed with `Not logged in`. In this form the wrapper refuses `--out` and `--log`. Its stderr line `reviewer-peer: outputs in <dir>` names the directory that holds `reply` and `transcript`.

Pass no `--effort`. The wrapper's default is the `effort` that `scripts/reviewer-peer --format json` prints.

| If the reviewer needs | Pass |
| --- | --- |
| the review file and the rules files it loads at startup | nothing: `--reads file` is the default |
| other files in the repo, such as a rules file that the project `AGENTS.md` names | `--reads repo --cd <repo dir>` |

`scripts/reviewer-peer review --help` lists every flag.

## What the exit code means

The exit code reports whether the review produced a valid verdict, never what the verdict says. The round table in `~/.codex/AGENTS.md` (heading "Round table") decides whether the round permits a commit.

| Exit | Means | Then |
| --- | --- | --- |
| 0 | the reply opens with a known `VERDICT:` line | read the verdict and apply the round table |
| 2 | usage or environment error; the wrapper stops before dispatch | fix the call. If the message says no peer is on PATH, follow "No peer available" in `~/.codex/AGENTS.md` |
| 3 | the reviewer failed, refused or replied off-format, for example `Not logged in` | apply the no-verdict rules that follow the round table: dispatch again; if three dispatches in a row return no verdict, stop and tell the user |
| 124 | `timeout` returns 124 or 137 | as for exit 3 |
| 124 | `timeout` returns 143, and the wrapper's whole-second elapsed count reaches the deadline | as for exit 3 |

| If | Then |
| --- | --- |
| the wrapper cannot save a Claude reply to the transcript | it exits 3 before it checks the `timeout` exit status |
| the deadline expires | `timeout` sends TERM |
| the reviewer still runs 10 seconds after TERM | `timeout` sends KILL |

## What the wrapper guarantees

| Guarantee | If it is missing |
| --- | --- |
| sweeps stale Codex brokers first | the turn ends after minutes without a verdict or an error |
| closes Codex's stdin; gives Claude one regular file as stdin | the run hangs, because the harness pipe never ends |
| if the override in the next table is empty or unset, Codex runs with `--sandbox read-only` | an unexpected command can change the checkout |
| Claude runs with no tools, or with `Read`, `Grep` and `Glob` only in repo mode | an unexpected command can change the checkout |
| lists the read commands the reviewer may run | Codex may refuse, and call a verdict a fabrication |
| in file mode, gives Codex a review file over 16,000 bytes as a list of 16,000-byte range reads, and refuses one over 800,000 bytes | Codex reads one long result with its middle cut out, and can still approve |
| a deadline, then a hard kill | a stuck run blocks the turn |
| keeps the transcript | a dead run and a slow run look the same |
| exit 3 if a completed run's reply lacks a valid verdict | a failed review reads as a clean one |
| refuses an output path if its name, or the name at any step of its symlink chain, is `AGENTS.md`, `AGENTS.override.md`, `CLAUDE.md` or `CLAUDE.local.md`, in any case | the next run loads the verdict as instructions |
| refuses an output that is the same file as `--diff`, `--prompt`, the other output, or a rules file that `collect_rules` in the wrapper lists | the review empties its own input or a rules file before the reviewer starts |

The wrapper empties both output files before the review. If you supply either output path, choose a file the wrapper may overwrite.

A pod's seccomp profile can stop the Codex sandbox from starting, so the wrapper reads one override for a Codex review. A Claude review ignores it.

| If the environment holds | A Codex review |
| --- | --- |
| no `REVIEWER_PEER_CODEX_SANDBOX`, or an empty one | runs with `--sandbox read-only` |
| `REVIEWER_PEER_CODEX_SANDBOX=danger-full-access` and a non-empty `KUBERNETES_SERVICE_HOST` | runs with `--sandbox danger-full-access`. The wrapper checks only these two variables, not that it runs in a pod. Codex can write wherever the account and its environment allow, and only the prompt's read contract asks it not to. If it runs in a pod, the pod's own limits also apply |
| `REVIEWER_PEER_CODEX_SANDBOX` with any other value | exits 2 before dispatch |
| `REVIEWER_PEER_CODEX_SANDBOX=danger-full-access`, and `KUBERNETES_SERVICE_HOST` empty or unset | exits 2 before dispatch |

The comment beside each guarantee's code in the wrapper gives its reason. If you edit the wrapper, run `scripts/reviewer-peer-selfcheck` afterwards.

The wrapper appends the read contract to your prompt: the commands the reviewer may run, and the `VERDICT:` line with its allowed values. If your own prompt forbids every command, it also forbids those reads, and Codex may refuse.

## What the wrapper cannot decide

1. **Build one review file.**

   | If the change is | Put in the file |
   | --- | --- |
   | committed | `git diff <base>...<head>` (three dots: from the merge base, so later commits on the base do not show as removals), the commit list (`git log --oneline <base>..<head>`) and the stat (`git diff --stat <base>...<head>`) |
   | not yet committed | follow the steps below the table |
   | a plan or a doc | the document, or its diff |

   If you have not committed the change, build the review file in a private index, so the shared index, and anything another session stages in it, stays as it is:

   1. Read `git diff HEAD -- <your paths>` and each untracked file in your paths (`git status --short --untracked-files=all -- <your paths>` lists each with `??`). If a command fails, or shows a change that is not yours (a hunk, a mode change, a rename or a binary file), stop and ask.
   2. Build the file in one shell call: `(export GIT_INDEX_FILE=<scratch dir>/review.index; git read-tree HEAD && git add -- <your paths> && git diff --cached --patch-with-stat -- <your paths> > <review file>)`. The subshell keeps the setting out of your shell and returns the status of the chain. If it exits non-zero, or the repository has no commit yet, stop and ask.
   3. Read the review file. If it shows a change that is not yours, stop and ask. If one of your changes is missing, add its path to `<your paths>` and restart at step 1. If it shows all your changes and only yours, dispatch it.

   Keep every review to that one file. Ask the reviewer to name, in its first finding, each part of the file it did not receive.

   | If | Then |
   | --- | --- |
   | the change is too long to review well in one pass | split it and dispatch each part as its own one-file review |
   | the reviewer reports an incomplete file | dispatch each part it did not receive as its own review. If it cannot name every missing part, split the whole file and review each part |
   | a review has several parts | collect every part's verdict, then apply the round table once, to the combined findings |
2. **Inline the verified facts** in the prompt, such as gate results and probe outcomes, so the reviewer re-derives nothing. Say which gates already passed.
3. **If the review covers a plan or a change of meaning**, inline the list of readers from the plan's change-of-meaning section. The reviewer sees only the file you give it, unless you pass `--reads repo`.
4. **Inline the writing lens** from `~/.codex/AGENTS.md` (heading "Writing lens for reviews") and ask the reviewer to flag each violation as a finding. Do not ask for a per-sentence word cap: the sentence-length rule in `~/.codex/AGENTS.md` forbids one.
5. **Scope each re-review** to the change since the last round. Include each open finding with its disposition and the current text of the lines it cites.
