# Councils

In a council, three members judge the same question separately. The table under "The council decides" in `~/.codex/AGENTS.md` (heading "Round table") names them. There are three kinds:

| Kind | Question | When | Rules |
| --- | --- | --- | --- |
| finding | is this review finding real, how severe is it, which tag fits? | the author and the reviewer still disagree | [reference-round-table.md](reference-round-table.md#the-council) |
| design | which approach should we build? | before the plan, if two or more good approaches remain, the choice is hard to undo, and no project convention settles it | "Design council" below |
| merge | what could this change break outside the files it edits? | once before a risky merge, after the last code review | "Merge council" below |

A council gives no permission. It does not replace a plan review or a code review, and it is not a review round.

## Rules for the design and merge councils

- **Same brief, separate answers.** Write one brief. Each member answers it before it sees another answer. Write your own answer to a file before you start the other two.
- **Neutral brief.** Leave out your preference and who proposed what. List the options in an order that does not show it.
- **Clean the brief.** Send only what the decision needs. Take out secrets, credentials and personal data, and say what you took out. For a design council, the permission is the "Design council" row under "Standing permissions" in `~/.codex/AGENTS.md`. For a merge council, send only what a code review of this change may send.
- **Fresh agent.** Start a new subagent, not a fork of your session. If you have no subagent tool, start a new session of your own family. It starts no further agents and answers in one turn. Put the brief in a folder that holds no other member's answer, and tell the agent to read nothing else there.
- **Peer reviewer.** Dispatch it with `reviewer-peer review`, as [reference-review-dispatch.md](reference-review-dispatch.md) says. Leave out the output of `review-appendix`, and ignore the steps there on coverage tables and planted bugs. The wrapper refuses a reply that does not open with a `VERDICT:` line, so the prompt must say which line to use.
- **One round.** Compare the three answers once. Votes do not settle a fact: if members disagree on one, check it in the code or with a small test.
- **A missing member.** If you cannot reach a member after three tries, or a rule forbids sending the brief to the peer, the council has no result. Give the user the answers you have, say who is missing and why, and let the user decide.

## Design council

If a small experiment would settle the choice, run the experiment instead. If the user asks for a council, hold it.

1. Write the brief as the file for `--diff`. Allow an option that is not on the list. Give:

   - the goal and the constraints;
   - the facts you checked;
   - if the thing exists already, who uses it and what it costs to keep;
   - what would count as failure;
   - the options, in neutral words.

2. Ask each member for these parts:

   | Part | Holds |
   | --- | --- |
   | Choice | the approach it picks, and the reason that decided it |
   | Objection | the strongest argument against that choice |
   | Change of mind | the one observation that would make it choose differently |

3. Tell the peer to open with `VERDICT: APPROVE`. Here the line only satisfies the wrapper: read the choice in the text.
4. Act on the result:

   | If | Then |
   | --- | --- |
   | all three choose the same approach, and the user has no trade-off to decide | use it. Tell the user the choice, the reason and the best argument against it |
   | the answers differ, or the choice depends on what the user wants | put it to the user with the `ask-me` skill. Give each position with its reason |

5. Record the choice, the reason and the rejected options in the plan. The plan review still follows.

## Merge council

A merge is risky if the change does any of these:

- touches payments, sign-in, access checks, secrets or cloud permissions;
- changes or deletes stored data, or the way the program reads it;
- changes what an installed app, another service or another repo relies on;
- removes or rewrites code across many files;
- is hard to undo after it is live.

1. Write the brief: what the change does, the main reason why it is safe, what you checked, and the question "What could this break outside the files it edits?" Ask for callers, stored data, settings, installed older clients, timing and other repos.
2. The fresh agent also tests the main reason by running code. Give it its own worktree or a scratch folder at the commit to merge, and tell it to touch no live system. It reports the command and the output.
3. Give the peer the diff and the brief, with `--reads repo` if the rules there allow it. Meaning of its first line: `VERDICT: APPROVE` means it found no damage elsewhere, and `VERDICT: REQUEST-CHANGES` means it found some.
4. Check each claim of damage against the code. If the test of the main reason fails, find out why before you go on. Then act on every row that fits. Merge only if the last row is the only one left:

   | If | Then |
   | --- | --- |
   | a claim of damage is true, or the failed test shows that the main reason is false | treat it as a new review finding, with the tag and the severity that the evidence supports. Follow the round table |
   | a member still holds a claim after you sent it your evidence once | give the user each position with its evidence, and wait |
   | nobody could test the main reason, or its test gave no clear result | tell the user what you could not verify. If the user waives that test by name, count it as passed |
   | the main reason passed its test, and no claim is left | the council agrees. If the user's permission covers this merge, merge. Otherwise ask, and give the result |

5. Hold one council for each risky pull request, not one for each commit. If the change gets a later fix, ask the members again only about what changed since, and only if the fix could break something elsewhere.
6. Put the result in the pull request with the other proofs: the main reason, how the fresh agent tested it or that the user waived the test, and the risks that remain.
