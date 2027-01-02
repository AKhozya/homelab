---
name: peer-reviewed-implementation
description: Use for non-trivial feature implementation, bug fixes, refactors, or workflow/tooling changes. Enforces a worktree, a plan with assumptions and cut corners, spikes for unknowns, opposite-agent peer review before and after coding, focused checks, and commit/push only after review is addressed.
---

# Peer-Reviewed Implementation

Use this for substantive implementation work. Skip for tiny one-line edits,
pure read-only review, or when the user explicitly requests a different
workflow.

If the task uses a bounded state model, delivers a proof archive, or files a batch of audit issues, follow [audit evidence and publication](reference-audit-evidence.md).

## Workflow

1. **Isolate**
   - If touching a git repo, use an existing isolated workspace or create a
     worktree.
   - Do not disturb unrelated dirty changes.

2. **Plan**
   - If [reference-council.md](reference-council.md) calls for a design council,
     hold it first.
   - Write a concise plan.
   - Include assumptions, known cut corners, and unknowns.
   - Identify the smallest checks that would prove the change.

3. **Research and Spike**
   - Read the relevant code and docs before choosing the implementation.
   - Test every item that is not ✅ verified with a spike, as steps 1 and 2 of
     [reference-plan.md](reference-plan.md) say.
   - If the order of events could break a rule, write the program that tries
     every order now: step 2 of [reference-plan.md](reference-plan.md).
   - Update the plan when research changes scope, risk, or file targets.

4. **Pre-Implementation Review**
   - Before dispatch, follow [reference-plan.md](reference-plan.md) for tracing changes of
     meaning and sending the spec and plan to a fresh reader.
   - Run `scripts/reviewer-peer --current <current-family> --format json` from
     this skill.
   - If the picker returns a reviewer, ask it to review the plan. Dispatch it
     with `scripts/reviewer-peer review`, in the form for your family
     that `reference-review-dispatch.md` gives. Pass no `--effort`: the wrapper
     uses the `effort` the picker prints.
   - If the picker returns `self-review`, state that fallback.
   - If the picker cannot find a peer, the user waives review or the dispatch
     fails, follow the [fallback rules](reference-review-dispatch.md#what-the-exit-code-means).
   - Load the `receiving-code-review` skill when available.
   - If a peer reviews the plan, follow [Receiving findings](#receiving-findings).
   - If two rounds in a row find the same class of defect, apply the
     root-cause rule in step 7. If your fix from the last round causes a new
     CRITICAL, HIGH or MEDIUM finding, apply the rethink rule there.

5. **Implement**
   - Make the smallest change that satisfies the plan.
   - Reuse existing project patterns and installed tooling.
   - Track deliberate simplifications in the plan or final note.

6. **Verify**
   - Run focused checks first.
   - If the change talks to an outside service or changes what a device shows, run it
     once for real before step 7: "Try the real system" in "Verification" in
     `~/.codex/AGENTS.md`.
   - Run the full suite once, on the final code, before you report. Broaden the
     other checks only if the change touches shared behavior or release surfaces.
   - Save the proofs during verification. "Put the proofs where the user reviews
     the change" under "Verification" in `~/.codex/AGENTS.md` lists them. Step 8
     publishes them.
   - Follow the mutation-testing rule in "Verification" in `~/.codex/AGENTS.md`
     for new or changed tests and existing tests used to verify this change.
   - If the change touches a CI gate, run the gate's own step body once per
     branch. Do not read it and reason. A secret-scanning gate passed review on
     2026-08-08 with every fallback branch exiting 0; running each branch found
     them.
     1. Extract: `yq -r '.jobs.<job>.steps[<n>].run' <workflow> > step.sh`.
        Index by job, because a step name repeats across jobs and some steps
        have no name.
     2. Run it under the command GitHub builds, not your login shell. Resolve
        the shell in this order: the step's `shell:`, then `defaults.run.shell`
        on the job, then on the workflow, then the runner default. Then use that
        shell's whole template, because the flags differ and change the exit
        code. Substitute the extracted path for `{0}`.

        The command template for each resolved shell is in reference-ci-gate.md; read it before you run the step.
     3. Supply the step's `env:` values, once per branch.
     4. Assert the exit code. Do not assert the message.
   - This substitutes extracted text for the program CI runs. Check each row
     before trusting the result.

     Before you trust the result, read reference-ci-gate.md § Where the extracted body differs
     from CI. It lists the rows to check, with a remedy for each.
     If the step has `continue-on-error` and must gate the job, drop the flag.

7. **Code Review**
   - Re-run `scripts/reviewer-peer --current <current-family> --format json`.
   - If the picker returns a reviewer, ask it to review the actual diff before
     commit/push. Dispatch it with `scripts/reviewer-peer review`,
     in the form for your family, and follow `reference-review-dispatch.md`: it
     covers the review file, the prompt and what the exit code means. Pass no
     `--effort`.
   - If the picker cannot find a peer, the user waives review or the dispatch
     fails, follow the [fallback rules](reference-review-dispatch.md#what-the-exit-code-means).
   - If the reply holds tests for findings or proposes planted bugs, run them:
     steps 8 and 9 of "What the wrapper cannot decide" in
     `reference-review-dispatch.md`.
   - Process findings through `receiving-code-review`.
   - If a peer reviews the code, follow [Receiving findings](#receiving-findings).
   - A finding in this round and a finding in the last round are the same class
     of defect if one underlying cause explains both. If you accept the findings
     of such a class and they are INTRODUCED:
     - fix the cause, not each finding;
     - if the cause is that some order of events breaks a rule, write a small
       program before the next review. It must reproduce each accepted finding
       of the class in the version that had it, and then try every order
       within stated bounds on the new version without a failure. A crash
       between two steps and a late or repeated message count as events.
       Follow "State models" in
       [reference-audit-evidence.md](reference-audit-evidence.md#state-models);
     - if the round table calls for a re-review, name the cause in that
       request.

     The round table still decides whether to fix, re-review, commit or report
     to the user.
   - **If your fix from the last round causes a new CRITICAL, HIGH or MEDIUM
     finding, rethink that part before you change it again.** A fix that breaks
     something else often means the design is too complex.
     1. If the new finding is only a slip, such as a wrong name, fix it and go
        on.
     2. Otherwise, write down in one sentence how the fix led to the new
        finding.
     3. Replace that fix with the simplest design in which neither problem can
        occur. Cut what no requirement needs.
     4. Ask the user before you cut something they asked for or a safety check.
     5. In the next review request, give that sentence and say what you removed.
   - Severity decides whether you may commit. The round count decides when to
     escalate. The round table is in `~/.codex/AGENTS.md`, heading "Round table".
     Read [reference-round-table.md](reference-round-table.md) to count rounds
     or scope a re-review.

     Document any accepted residual risk.

8. **Commit and Push**
   - Before a risky merge, hold the
     [merge council](reference-council.md#merge-council). It says which merges
     are risky.
   - Commit only after verification and review findings are addressed.
   - Push only when the user asked for push or the repo workflow requires it.
   - If you open a pull request, put the verdict section below first in its body.
     After it, follow the repo's PR template and keep its headings in their order.
     If the repo has no template, use these headings after the verdict:

     | Heading | Holds |
     | --- | --- |
     | `## Summary` | what changes and why |
     | `## Evidence` | output or pictures from before and after |
     | `## Risk` | who a fault would affect, and how to undo the change |

     The verdict section:

     ```markdown
     ## Verdict: <OK to merge | Look first | Don't merge yet>

     **Still open:** <each open item in plain words, or "nothing">
     ```

     | Verdict | First row that fits |
     | --- | --- |
     | Don't merge yet | a check fails, the tests miss a planted bug that a user would notice, or an INTRODUCED finding is open |
     | Look first | a check did not run or its result is unclear, no peer reviewed the change, the author disputed a finding, a PRE-EXISTING finding that this change does not fix is open, or the user must decide something |
     | OK to merge | everything else |

     If a later push changes the answer, update the section.
   - Publish the proofs from step 6, with or without a pull request. "Put the
     proofs where the user reviews the change" in `~/.codex/AGENTS.md` says
     where. If something that a check covers has changed since the check ran,
     run it again before you publish its result.

## Receiving findings

Check each finding against the requirement and the cited code or plan before
acting on it. Look for a case that would disprove the claim. If a focused
runtime check can settle the claim, run it. Assess the diagnosis and the
proposed fix separately. A fix for a real defect can still break a caller or
violate a requirement.

| If | Then |
| --- | --- |
| You disagree with the diagnosis, severity, tag or fix | In your report to the user for this round, put the finding under **Disagreements**. State the reviewer's claim, what you dispute and your evidence. |
| The claim has more than one plausible meaning after you check the cited evidence | Clarify the meaning before making any fixes. State the possible readings. If the question concerns the user's intent or the round table requires you to stop, ask the user. Otherwise ask the peer which reading they meant. |
| The evidence cannot settle the claim | In your report to the user for this round, mark the claim **Unverified** and name the missing evidence. If neither agent can obtain it within the authorized scope and the finding affects whether the change can proceed, ask the user for the evidence or a decision before the next dispatch. |

A disputed or unverified finding stays open until the peer withdraws it or
the council decides. Until then, count each open INTRODUCED finding at its
reported severity when applying the round table. If you dispute a tag, count
the finding as INTRODUCED until the peer agrees or the council decides the tag. "Round table"
in `~/.codex/AGENTS.md` says which disputes go to the council and when. To run
it, follow [The council](reference-round-table.md#the-council). If the table
calls for another review, send the peer each open dispute with its evidence
and each unverified finding with the evidence still needed.
