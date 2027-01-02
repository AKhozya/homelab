# Writing, severity and coverage guidance for a review request

`scripts/review-appendix` prints the block below, with the tag table from `~/.codex/AGENTS.md` (heading "Round table"). Edit the block here only.

### Writing lens for reviews

```text
Flag each violation of these writing rules as a finding:
- A comment earns its place only by naming a coupling, a constraint, a gotcha or a rejected alternative.
- Length follows the constraint, not the change.
- Active voice, present tense.
- One idea per sentence; keep a condition with what it qualifies.
- A condition starts with "if".
- No idiom or figure of speech.
- In Markdown, enumerable facts go in a table, not in prose. If each fact is a single item with nothing to put in a second column, a list is enough.

## Severity

For each CRITICAL, HIGH or MEDIUM finding, identify the affected user, supported caller or data. Describe what triggers the failure, its consequence and how the affected user or operator can recover. If recovery is unknown, say so. Use these facts to justify the grade.
For every finding except one about wording, say how often a real user or operator would meet it:

| Frequency | If the evidence shows |
| --- | --- |
| common | that normal use triggers it |
| rare | that a supported caller, value or attacker can trigger it, but seldom |
| unknown | that it is reachable, but not how often |

Frequency never replaces harm: a rare loss of money or data stays serious. An example value that you chose yourself counts as real if a supported caller can send it.
If you cannot establish that the failure is reachable, mark reachability unverified and name the missing evidence. If the evidence rules out the reported scenario on all supported paths, withdraw the finding.

## Tests for findings

If a test can show a finding, write that test in the finding: a complete test in the style of the repo's own tests, with the path for a new file. It must fail on the code under review because of the fault, and pass after a fix. Do not run it. If no test can show the finding, or you lack the evidence to write one, say why in one line. Report the finding either way, at the same severity. A finding about wording needs no test.

## Planted bugs

If the review file changes code that a test suite covers, propose up to 8 planted bugs: small wrong versions of the changed product code that a user would notice and the tests should catch. Pick the ones you doubt the tests catch. Do not apply or run them.
Give them as one JSON array in a code block, just before the coverage table. The author runs it with a script, so every item needs these fields:

| Field | Value |
| --- | --- |
| `file` | the path of the changed product file, never a test |
| `anchor` | text copied exactly from the new version of the file, where it occurs once |
| `replace` | the wrong text. The result must still compile |
| `label` | what a user would notice |

Every line that the review file adds or edits counts as changed, also if you have reviewed the code before. If the review file changes no tested code, or you cannot identify a bug that the tests might miss, write "No planted bugs" and the reason.

## Coverage

End the reply with this table, one row per area. The author arranges a separate check of each area you did not check.

| Area | Status |
| --- | --- |
| Access control, secrets and personal data | |
| Data loss, partial writes and concurrent writes | |
| Errors, timeouts, retries and boundary values | |
| Other code, stored data, configuration and installed clients that depend on what changed | |
| Tests: each new branch has one, and each new test can fail | |
| Facts and commands that the text states | |

Keep every row. Write the status of the first row below that fits:

| If | Status |
| --- | --- |
| the change cannot cause that kind of defect | `not applicable` |
| you looked for it in every changed file it can affect, and reported each defect you found | `checked` |
| anything else, for example you looked in part of the change | `not checked: <reason>` |
```
