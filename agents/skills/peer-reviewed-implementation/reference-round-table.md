# Round table details

The round table and council rules live in three files:

| File | Rules |
| --- | --- |
| `~/.codex/AGENTS.md`, heading "Round table" | the outcome table, the tag table, who to tell about a PRE-EXISTING finding, the no-verdict rules, who sits on the council and when to call it |
| [reference-council.md](reference-council.md) | the design council and the merge council |
| this file | how to count a round, how to scope a re-review, how to run the council, the conditions and the form for filing a PRE-EXISTING finding as an issue |

## Counting rounds and re-reviews

Use the first row that fits.

| If a dispatch returns a valid verdict | How to count it |
| --- | --- |
| you asked the peer for its council decision | keep the round and the LOW streak, even if the reply changes a finding or the verdict. Apply the council's result, then read the round outcome again |
| you asked only what an existing finding meant, and the reply only explains it | keep the round, verdict and LOW streak |
| you asked for a fresh assessment, or the reply adds, withdraws or otherwise changes a finding or the verdict | count a new round even if the code is unchanged. If the last allowed round has already finished, take the new assessment to the user |

- Scope each re-review to the change since the last round. Include each INTRODUCED finding that is still open, with its disposition and the current text of the lines it cites.
- If you dispute a CRITICAL, HIGH or MEDIUM finding, its severity or its tag before the last allowed round, the round still needs a re-review. Send the dispute in the re-review request. If the reviewer still disagrees on the disputed point, or the dispute starts in the last allowed round, call the council.

## The council

The council settles a dispute about a finding. It does not replace a review. If the decision depends on what the user wants, ask the user.

1. **Fresh agent.** Start a new subagent, not a fork of your session. If you have no subagent tool, start a new session of your own family. Ask for its decision and its evidence. Tell it to read only: no edits, no tests, no further agents.

   | Give it | Leave out |
   | --- | --- |
   | the requirement | who wrote the change |
   | the finding | who disputes the finding |
   | the diff or the code it needs | what you think |

2. **Peer reviewer.** Dispatch it with `reviewer-peer review`, as [reference-review-dispatch.md](reference-review-dispatch.md) says. Send your evidence and the fresh agent's evidence. This is not a full review, so leave out the output of `review-appendix` and start no agent for an unchecked area. Ask it to decide this dispute only, and to open with the `VERDICT:` line that the table below gives, because the wrapper refuses a reply without one.
3. **Author.** Read both answers and check their evidence against the code. If the evidence changes your assessment, revise your decision.
4. **Result.** Compare the three decisions once. Do not ask a member to reconsider.

| Decision | Means | Peer's `VERDICT:` line |
| --- | --- | --- |
| fix | the finding stands at its severity | `REQUEST-CHANGES` |
| lower the severity | the problem is real and the severity is too high. Name the new severity | `APPROVE-WITH-NITS` |
| reject | the problem does not exist, cannot happen or does no damage here | `APPROVE` |
| a tag, INTRODUCED or PRE-EXISTING | the text of the reply names the tag. Read the decision there, not in the verdict line | `APPROVE` for either tag |

| If | Then |
| --- | --- |
| all three give the same decision, with the same new severity if they lower it | act on it. Report the finding, the decision and the deciding evidence to the user |
| the decisions differ | stop. Give the user each position with its evidence. Wait for the user's decision before the next dispatch or commit |
| you cannot reach a member, or a member cannot decide from the evidence | stop. Tell the user which member is unavailable or which evidence is missing. Wait for the user's decision before the next dispatch or commit |

## Filing a PRE-EXISTING finding

The user's permission to file is in `~/.codex/AGENTS.md`, heading "Round table". It covers an issue only if every condition below holds. If GitHub does not create the issue, describe the finding to the user in chat instead.

| Condition | How to check it |
| --- | --- |
| the repo is on GitHub | `gh repo view` succeeds |
| the user owns the repo, or has authorized issue filing for this project | either `gh repo view --json isInOrganization,owner` shows `false` and the login that `gh api user -q .login` prints, and the user has named that login as their own; or a row in `~/.config/agents/standing-permissions.md` grants this task for this project, under the rules in Standing permissions |
| the issue exposes nothing | no line of the issue shows a secret, personal data, an unfixed security weakness, or anything else that some reader of the repo's issues should not see |

Write the issue or the chat note as a short brief, then these bullets:

- what is wrong
- where it is (`file:line`)
- why it matters
- how to see it

Follow Plain English (Writing section) and the `avoid-ai-writing` skill.
