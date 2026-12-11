# Audit evidence and publication

## State models

Record the initial state, event order, inputs, property and exploration bounds. Keep the shortest failing trace. Replay the same inputs in the same order against the proposed rule and check the intended outcome. A rule that rejects every operation can satisfy a safety property.

Add a case where the operation must succeed. Replace the rule with one that always refuses that case. Confirm the positive test fails. State which results came from the model, application code, a device or a hosted service. A bounded search establishes the property only for the explored states and schedules.

## Downloadable proof packets

| When | Evidence to retain |
| --- | --- |
| Before each run | Hash the runner that the recipient will receive. Record its relative path, arguments and expected result files for each test family. Identify a result that records the asserted outcome. An empty console log can accompany a successful or skipped test. |
| After each run | Record the exit status and hash the runner again. Compare both hashes with the copy in the packet. Map each raw result from the work directory to its packet path and compare the bytes. Read the assertion results before accepting the run. |
| After the last edit | If the runner changes, rerun the affected families. Then rebuild the file manifest and archive. Verify that the manifest covers every regular file except itself. |
| After upload | Follow the [attachment readback procedure](../brave-automation/SKILL.md#attach-a-file-to-a-github-pr). Record the permalink and SHA-256 with the audit. Extract the verified download into an empty directory and run the extracted copy of the verifier from outside that directory after confirming its digest matches the trusted local copy. |

If the ZIP stores each run at `<root>/checks/final-<family>/run-attestation.json`, use [the receipt checker](scripts/check-audit-receipt.py) on each family. Use Python 3.11 or later. Pass the independently chosen runner and result paths from the first row. The checker compares the retained work files with ZIP members. The packet's own verifier checks its full manifest and assertions.

| Attestation fields | What the checker compares |
| --- | --- |
| `family`, `exit`, `scriptPath` | Expected family, successful exit and expected runner |
| `bootstrapSha256AtLaunch`, `bootstrapSha256AfterExit` | Runner digest before and after the run against the packaged file |
| `workDirectoryReceiptMap` | Original work files against their copies in the ZIP |

From the skill directory, inspect the arguments with `python3 scripts/check-audit-receipt.py --help`.

## Filing issues from an audit

1. Give each finding a stable identifier and assign one writer for the batch. Keep the repository, finding ID, evidence link and eventual issue number in a local ledger.
2. Fetch the repository's open and closed issue index once, including pagination. Look for an existing report of the same defect. Keep a machine-readable batch and finding marker in each new issue body. A title can change.
3. Check each issue against the filing conditions in the global agent instructions under `Code review → Round table`. If a condition fails, you cannot confirm it, or GitHub does not create the issue, leave the item pending and tell the user. Record the intended write before submitting. Save the returned issue number and URL immediately. If the request times out, read the repository's open and closed issues numbered above the highest number in the initial index (zero for an empty index) from the REST list endpoint, newest first, and check their bodies for the marker before another write. If no issue appears and the first request's outcome is uncertain, leave that item pending. If two issues match, ask the user which issue to keep.
4. Pace writes and honor GitHub's retry interval. Resume from the ledger after a rate limit. For each issue record, read back the issue by repository and number and verify its marker and evidence link. Report pending items separately.
