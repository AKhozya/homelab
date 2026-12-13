# Round table details

The round table rules live in two files:

| File | Rules |
| --- | --- |
| `~/.codex/AGENTS.md`, heading "Round table" | the outcome table, the tag table, the routing and issue filing of PRE-EXISTING findings, the no-verdict rules |
| this file | how to count a round, how to scope a re-review |

## Counting rounds and re-reviews

| If a dispatch returns a valid verdict | How to count it |
| --- | --- |
| you asked only what an existing finding meant, and the reply only explains it | keep the round, verdict and LOW streak |
| you asked for a fresh assessment, or the reply adds, withdraws or otherwise changes a finding or the verdict | count a new round even if the code is unchanged. If round 6 has already finished, take the new assessment to the user |

- Scope each re-review to the change since the last round. Include each INTRODUCED finding that is still open, with its disposition and the current text of the lines it cites.
- If you dispute a CRITICAL, HIGH or MEDIUM finding in rounds 1-5, the round still needs a re-review. Send the dispute in the re-review request. In round 6, give the user the finding and your reason for disputing it.
