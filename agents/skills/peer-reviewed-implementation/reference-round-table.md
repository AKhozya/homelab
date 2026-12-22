# Round table details

The round table rules live in two files:

| File | Rules |
| --- | --- |
| `~/.codex/AGENTS.md`, heading "Round table" | the outcome table, the tag table, who to tell about a PRE-EXISTING finding, the no-verdict rules |
| this file | how to count a round, how to scope a re-review, the conditions and the form for filing a PRE-EXISTING finding as an issue |

## Counting rounds and re-reviews

| If a dispatch returns a valid verdict | How to count it |
| --- | --- |
| you asked only what an existing finding meant, and the reply only explains it | keep the round, verdict and LOW streak |
| you asked for a fresh assessment, or the reply adds, withdraws or otherwise changes a finding or the verdict | count a new round even if the code is unchanged. If round 6 has already finished, take the new assessment to the user |

- Scope each re-review to the change since the last round. Include each INTRODUCED finding that is still open, with its disposition and the current text of the lines it cites.
- If you dispute a CRITICAL, HIGH or MEDIUM finding in rounds 1-5, the round still needs a re-review. Send the dispute in the re-review request. In round 6, give the user the finding and your reason for disputing it.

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
