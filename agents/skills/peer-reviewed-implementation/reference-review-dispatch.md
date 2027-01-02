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
| to check what depends on the change, for example callers, a script that parses a changed file, or text that restates a changed rule | `--reads repo --cd <dir>`, with the smallest folder that holds those files. Step 7 below says when to keep file mode instead |

**Beyond the review file and its startup rules files, a Codex reviewer reads only the files under `--cd`, and only if you pass `--reads repo`.** If the prompt needs another file, such as the change since the last round or the last verdict, paste its text into the prompt. On 2026-12-06 a round-3 prompt named a delta file under `/private/tmp` while `--cd` was `$HOME`, and Codex could not open it.

`scripts/reviewer-peer review --help` lists every flag.

## What the exit code means

| If | Then |
| --- | --- |
| The picker returns `self-review` and you find an error in the family you passed or in PATH | Correct the error and run the picker again. |
| The picker returns `self-review` with the correct family and PATH | Review the plan or diff yourself at the effort the picker prints. Follow "No peer available" in `~/.codex/AGENTS.md`. If a peer becomes available before implementation starts, send the plan. If a peer becomes available before merge, send the diff. |
| The user explicitly waives peer review | Review the plan or diff yourself at the `self-review` effort that `scripts/reviewer-peer efforts` prints. The picker prints the peer's effort, which can differ. Apply the round table. |
| A dispatched reviewer hits a rate limit and returns no verdict | Follow the row for `reviewer-peer review` exit 3 in the next table. |

The next table applies to `reviewer-peer review`, after the picker has selected a peer. The command's exit code tells you whether it obtained a verdict. Use the verdict and the "Round table" in `~/.codex/AGENTS.md` to decide whether to commit.

| Exit | Means | Then |
| --- | --- | --- |
| 0 | the reply opens with a known `VERDICT:` line | if stderr names areas that the reviewer did not cover, follow the `not checked` row in step 1 of "What the wrapper cannot decide" first. If the reply holds tests for findings, follow step 8 there. If it proposes planted bugs, follow step 9 there. Then read the verdict and apply the round table |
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
| if the prompt holds the coverage table, names on stderr each area that the reply does not report as `checked` or `not applicable` | an approval hides the areas nobody checked |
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

   If you have not committed the change, build the review file with `review-snapshot`. In the commands below, replace `<rs>` with its full path, `~/.agents/skills/peer-reviewed-implementation/scripts/review-snapshot`, and `<top>` with the top of the work tree (`git rev-parse --show-toplevel`). It works in a private index, so the shared index, and anything another session stages in it, stays as it is. Write each round's files to a scratch folder outside the work tree, and keep them until the review is complete:

   1. List every change in the work tree: `git -C <top> status --short --untracked-files=all --ignore-submodules=none`. The last flag shows a moved submodule even if `diff.ignoreSubmodules` hides it. Run it from `<top>`, so it prints each path the way the script takes it. Add each path of yours to `<your paths>`, including a file outside the folders you expected, such as a new test. Read `git -C <top> diff --ignore-submodules=none HEAD -- <your paths>` and each untracked file among them (marked `??`). If a command fails, or shows a change in your paths that is not yours (a hunk, a mode change, a rename or a binary file), stop and ask.
   2. Run `git -C <top> rev-parse 'HEAD^{tree}'` and keep the id it prints as the base. If it fails, for example because the repository has no commit yet, stop and ask.
   3. Run `<rs> --repo <top> --base <base> --out <scratch>/round-1.patch -- <your paths>`. Give the paths relative to the top of the work tree. The script writes the patch to `round-1.patch` and the base for the next round to `round-1.patch.tree`. If it exits non-zero, stop and ask.
   4. Read `round-1.patch`. If it shows a change that is not yours, stop and ask. If one of your changes is missing, delete `round-1.patch` and `round-1.patch.tree`, add the path to `<your paths>` and run step 3 again with the same base. If it shows all your changes and only yours, dispatch it.

   Keep every review to that one file. Ask the reviewer to name, in its first finding, each part of the file it did not receive.

   | If | Then |
   | --- | --- |
   | the change is too long to review well in one pass | split it and dispatch each part as its own one-file review |
   | the coverage table marks an area `not checked` or leaves out its row, or the reply has no table | for each such area that the change can affect, start a fresh agent of your own family. Give it the same file and that one area, and treat its findings as part of the same review. If you cannot start one, check the area yourself. Tell the user who covered it. Do not send the area to the same reviewer again: it may decline again |
   | the reviewer reports an incomplete file | dispatch each part it did not receive as its own review. If it cannot name every missing part, split the whole file and review each part |
   | a review has several parts | collect every part's verdict, then apply the round table once, to the combined findings |
2. **Report what each check showed.** In the prompt, mark the observed result as verified. Name the check, what it exercised and any relevant case it did not cover. For example, a passing test with two sequential retries leaves concurrent retries unverified. Present your interpretation as a claim the peer can challenge.
   If you submit a batch or PR for code review, give your shipping judgment, the checks that support it and any remaining uncertainty ("Code review" in `~/.codex/AGENTS.md`).
3. **If the review covers a plan or a change of meaning**, inline the list of readers from the plan's change-of-meaning section. The reviewer sees only the file you give it, unless you pass `--reads repo`. If the review covers a plan, also append [reference-plan.md](reference-plan.md) to the prompt as the standard to review against: the reviewer cannot open this skill's files.
4. **Include the writing, severity and coverage guidance** from [reference-review-prompt.md](reference-review-prompt.md). Ask the reviewer to apply that guidance. `scripts/review-appendix` prints it and the tag table of step 6. If `scripts/review-appendix` succeeds, append its output to the prompt: `scripts/review-appendix >appendix.md && cat my-prompt.md appendix.md >prompt.md`. If it exits 2, read the error it prints. It names the source file it could not read, or the block it could not find. Do not ask for a per-sentence word cap: the sentence-length rule in `~/.codex/AGENTS.md` forbids one.
5. **Scope each re-review** to the change since the last round. Include each open INTRODUCED finding with its disposition and the current text of the lines it cites.

   If you have not committed the change, build each later round's file the same way, with a new name for each round:

   1. List every change in the work tree: `git -C <top> status --short --untracked-files=all --ignore-submodules=none`. A fix can add a file outside `<your paths>`, such as a new test. Add each new path of yours to `<your paths>`.
   2. Run `<rs> --repo <top> --base <base> --out <scratch>/round-<n>.patch -- <your paths>`. The base is the id in the `.tree` file of the last round that received a verdict.
   3. Read `round-<n>.patch`. If it shows a change that is not yours, stop and ask. If it misses one of your changes and you have not dispatched it, delete `round-<n>.patch` and `round-<n>.patch.tree`, add the path and run step 2 again. Never delete or overwrite a file you dispatched.
   4. If HEAD moved after round 1, for example because you merged `origin/main`, a listed folder can also show the files that the new commits changed. To keep them out, list files rather than folders.

   | If `<rs>` exits | Then |
   | --- | --- |
   | 0 | dispatch `round-<n>.patch`. If the dispatch returns no verdict, send the same file again |
   | 3 | nothing changed in the listed paths since the base, and the script wrote no file. If you dispute a finding, send the dispute with the last patch that received a verdict |
   | 2 | the script wrote no file. If the message says a path "did not match any files" and an earlier round you dispatched showed that path's deletion, drop the path from the list and run step 2 again. If no path is left, follow the row for 3. Otherwise stop and ask |

   If a dispute depends on a caller or configuration outside the diff, choose the read mode for the next required review:

   | If | Then |
   | --- | --- |
   | The checkout matches the patch, contains the disputed caller or configuration, and step 7 permits repository reads | Use repository-read mode under "The command". If the patch is uncommitted, verify the relevant files against that round's `.tree` before dispatch. |
   | The checkout lacks the evidence, you cannot verify the match, or step 7 limits access | Use file mode. Supply verified, redacted excerpts or name the missing evidence. |

   To compare one regular file's bytes, set `review_tree` to the tree ID from the round's `.tree` file, `review_path` to the repository-relative path and `review_copy` to a fresh temporary file outside the checkout. From the checkout root, run `git cat-file blob "$review_tree:$review_path" > "$review_copy" && cmp "$review_copy" "./$review_path"`. If either command fails, use the second row.

   If file type or executable mode matters, compare the tree entry from `git --literal-pathspecs ls-tree "$review_tree" -- "$review_path"` with the checkout permissions from `ls -ld "./$review_path"`. For a regular file, Git records the owner's execute bit. If the type or that bit differs, or you cannot verify it, use the second row.

   In your report to the user for this round, state what the reads settled or what remains unverified.

   If you need a clarification, quote the finding and reuse the review file from the round that last assessed it. Ask only what the peer meant. Include that round's verdict line. The wrapper requires a verdict line at the start of the reply, so the peer can repeat it above the explanation. Reusing the file preserves the most recent assessed patch's `.tree` as the base for the next re-review. Count the reply with the table in [reference-round-table.md](reference-round-table.md). Then read the outcome under "Round table" in `~/.codex/AGENTS.md`.

6. **Ask the reviewer to tag each finding INTRODUCED or PRE-EXISTING**, with the tag table from `~/.codex/AGENTS.md` (heading "Round table"). If the review file does not hold the plan's scope section, the user's requirement or the code before the change, inline the relevant text, so the reviewer can tell whether the system before the change has the same exposure.
7. **Check what the peer will receive** before every dispatch. For either peer family, read the final prompt and review file, including deleted lines and pasted test output. Omit unrelated chat history. Redact credentials, secrets and unnecessary personal identifiers from the copies you send. In the prompt, tell the peer which evidence you redacted without revealing the value. If the change is uncommitted, retain the original patch and its `.tree` file locally for the next round. If repository reads would expose material beyond what the user's request or the applicable standing permissions authorize, use file mode with the relevant redacted excerpts. See "Standing permissions" in `~/.codex/AGENTS.md`.
8. **Run the tests that came with findings.** The reviewer did not run them, so treat each one as a claim. Read it first. If it does more than test the code, for example if it reaches a live system or deletes files outside a temporary folder, do not run it. Then run it on the reviewed code:

   | Result | Then |
   | --- | --- |
   | it fails because of the fault that the finding names | the fault is real. The round table still decides by tag and severity whether this change fixes it. If you fix it, keep the test if it meets the repo's standards |
   | it fails for another reason, or does not run | it proves nothing. Correct the test, or check the finding in the code |
   | it passes | this case does not show the fault. Check the finding in the code before you dispute it |

9. **Run the reviewer's planted bugs.** The reviewer may suggest bugs that the author overlooked. If the reply holds a JSON array of planted bugs, do this before you read the round outcome:

   1. Read each item. If the replacement does more than change behaviour in that file, for example if it starts a command or sends data, discard the item.
   2. Save the other items as `mutants.json`.
   3. Run the list as the `mutation-testing` skill says.
   4. Act on each result:

      | Result | Then |
      | --- | --- |
      | KILLED | nothing: the tests notice this bug |
      | SURVIVED, and a user would notice the bug | count it as an open MEDIUM INTRODUCED finding. Add a test that kills it |
      | SURVIVED, and no user would notice | record the reason, and send it to the reviewer if a re-review follows |
      | VOID, and the reason says `still running` | follow "If a run hits the limit" in the `mutation-testing` skill. If that settles nothing, count it as not run |
      | any other VOID | the item proved nothing. Correct its `anchor` or `replace`, keep the bug the same, and run it again. If you cannot, count it as not run. In the next review request, name each item you corrected |

   5. Give the user these four counts. They add up to the number of proposals:

      | Count | Items |
      | --- | --- |
      | caught | KILLED |
      | missed | SURVIVED, and a user would notice the bug |
      | no effect | SURVIVED, and no user would notice |
      | not run | discarded, or still VOID. Give the reason for each |
