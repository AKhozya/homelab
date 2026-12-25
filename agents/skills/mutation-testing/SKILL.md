---
name: mutation-testing
description: "Use before claiming a test covers a behaviour, and after fixing a review finding that came with a new test. Runs _shared/mutate.sh, or _shared/mutate-list.sh for a list, to break the code on purpose and require the suite to go red. Returns VOID, not a verdict, if the mutant never applied, did not compile, the suite was already red or never finished, or the restore failed."
user-invocable: false
---

# Mutation testing

A green test proves the test runs. It does not prove the test would notice the
code being wrong. Delete or invert the line the test claims to cover; if the
suite stays green, the test is decorative.

Apply this when:

- a test is written for a bug fix or a review finding — the fix is a hypothesis
  until a mutant dies
- a whole feature lands and its handler tests all pass on the first run
- a reviewer asks whether coverage is real

## The command

```bash
~/.agents/skills/_shared/mutate.sh \
  --file src/config.ts \
  --anchor 'value >= 0' \
  --replace 'value > 0' \
  --test  'bun test src/transcribe.test.ts' \
  --check 'bun run typecheck'
```

Verdict on stdout, detail on stderr. `--check` is mandatory; pass `--no-check`
only for a language with no build step.

| Exit | Verdict | Means |
|---|---|---|
| 0 | KILLED | suite went red — the anchor is covered |
| 1 | SURVIVED | suite stayed green — coverage gap, write the test |
| 2 | VOID | the run proved nothing; do not report a verdict |
| 130, 141, 143 | none | if `mutate.sh` catches INT, PIPE or TERM, it restores the file and exits. Run the mutant again |

Multi-line anchors go through `--anchor-file` / `--replace-file`, which read raw
bytes and never cross a shell boundary.

## Pick a mutant that still compiles

The mutant has to be *wrong*, not *broken*. `if (false)` and deleting a whole
block usually fail to typecheck, and a mutant that fails `--check` is VOID — it
tells you nothing about the test.

| Instead of | Mutate to |
|---|---|
| deleting a guard | flip its comparison: `>=` becomes `<` |
| `x === undefined` | `x !== undefined` |
| deleting a call | keep the call, drop its argument or swap two arguments |
| a constant `-76` | a neighbouring value the test should reject |
| in bash with `--check 'shellcheck …'`, deleting a variable's last use, or `x=$x` | keep the use and break the value: for example, append to a pattern a suffix that no input the tests use contains (`re='^-0-g[0-9a-f]+NEVER$'`). If the deleted line was the last use, shellcheck reports SC2034 (unused); `x=$x` gives SC2269. Either makes the mutant VOID |

Mutating an off-by-one boundary is the strongest form: it fails only if the test
asserts the boundary rather than the happy path.

## Loop over several anchors

If you have more than one mutant, write the list as JSON and run
`_shared/mutate-list.sh`. It:

- checks the whole list before the first run;
- calls `mutate.sh` once per mutant;
- runs the baseline suite only on the first call;
- stops if `mutate.sh` exits with anything other than 0 or 1.

```bash
cat > mutants.json <<'EOF'
[{"file": "src/config.ts", "anchor": "value >= 0", "replace": "value > 0", "label": "boundary"},
 {"file": "src/config.ts", "anchor": "raw.trim() === \"\"", "replace": "raw.trim() !== \"\""}]
EOF
~/.agents/skills/_shared/mutate-list.sh --list mutants.json \
  --test 'bun test src/transcribe.test.ts' --check 'bun run typecheck'
```

**Not run:** the `bun` commands stand for your project's suite and check. The
JSON ran through `mutate-list.sh` against a stand-in `grep` suite, which killed
both mutants.

| Exit | Means |
| --- | --- |
| 0 | every mutant KILLED |
| 1 | at least one SURVIVED, and no VOID |
| 2 | a VOID or another `mutate.sh` exit stopped the list (the `STOPPED` line names the entry), or the input is invalid |

If you call `mutate.sh` by hand for each mutant, pass `--no-baseline` to a call
only if an earlier call ran the same `--test` command on the current, unmutated
tree and it passed. A call with `--no-baseline` skips that check, so if the suite
already fails, `mutate.sh` can report KILLED for that existing failure. A new
or changed test command needs its own baseline: one that always fails reports
KILLED for every mutant. Stop the list if a call exits with anything other than
0 or 1.

### If a run hits the limit

`mutate.sh` gives each run of `--test` and `--check` 600 seconds. At the limit it
stops the command, restores the file and reports VOID, which also stops a list. The
slowest of 1,490 runs in a month took 592 seconds.

| If | Then |
| --- | --- |
| the baseline takes over 200 seconds, or a mutant can make the code loop forever | pass `--timeout <seconds>`, about three times the baseline's run time |
| the suite hit the limit on the mutant | run only the test that covers the mutated line, first without the mutant and then with it. If it passes without the mutant and hangs with it, count the mutant as KILLED. Otherwise report it as unverified: the machine can be slow, or the mutant can slow another test |
| a list stopped at the limit | run the entries after the one that `STOPPED` names |
| one call can take longer than your own tool allows (it makes up to three runs) | pass a shorter `--timeout`, or run the call in the background if your session gets the notice when it ends |

Never put `timeout` around `mutate.sh` or `mutate-list.sh`. On 2026-12-06 one ended a
list while the file still held a mutant. A `timeout` inside `--test` still works, but
the script reads its exit as a red suite, so a hang there shows as KILLED.

Each run tries to restore the file before it exits. If the restore fails,
`mutate.sh` reports VOID `restore failed` and prints the backup path and a copy
command that you can run as printed.

## Why VOID exists

Every guard below fired for real and turned a believable verdict into a lie.
A VOID result is not a failure of the run — it is the run refusing to lie.

| VOID reason | The lie it prevents |
|---|---|
| `anchor not found` | the edit never applied; "0 failures" reads as SURVIVED |
| `anchor matches N places` | the first match was a comment, so the code was untouched |
| `file unchanged after mutation` | anchor and replacement were the same text |
| `mutant fails check` | the suite failed to compile, not to assert — reads as KILLED |
| `… still running after N s` | the command never finished, so it gave no result. See "If a run hits the limit" |
| `could not start the command` | the suite never ran, so its exit says nothing. The error is on stderr. If stdin is closed, open it with `</dev/null` |
| `baseline red` | the suite was already failing, so every mutant "kills" |
| `the test command rewrote <file>` | a formatter or generator in the suite moved the target — checked before the mutation and again after the suite, so a suite that repairs what it tests cannot read as SURVIVED |
| `the check command rewrote <file>` | the mutant was undone before the suite ran, so green means nothing |
| `restore failed` | a mutant is still in the working tree |

## Do not edit, test and restore in your own loop

If you call `mutate.sh` in your own loop, stop the loop on any exit other than 0 or 1. Do not write a loop that edits the file, runs the tests and restores the file itself. Such a loop repeats the faults that the script guards against:

| Trap | What happens in a hand-written loop | How `mutate.sh` avoids it |
| --- | --- | --- |
| the anchor also matches a comment | the loop can edit the comment instead of the code, so the tests pass without testing a change | VOID `anchor matches N places` |
| the mutant does not compile | the suite fails to build, which reads as KILLED | pass `--check <compile command>`; the script then reports VOID `mutant fails check` |
| `cp` is an interactive alias (`cp -i`) | the restore copy waits for a "y" that never arrives, or skips the file, so the mutant stays in the tree | calls `command cp -f`, which bypasses any alias (search `mutate.sh` for `command cp -f`) |
| the output goes through `\| head` | if `head` exits early, the next write gets SIGPIPE; if that kills the loop before its restore line, the mutant stays in the tree | traps `PIPE` and restores the file before it exits with 141 |

## What it does not check

The test and check commands must not write to the file under test. The file is compared
against the mutant before and after the suite, which catches a formatter or generator
that moves it, but a command that rewrites the file and puts it back within the same run
defeats any before/after comparison. Point `--test` at a suite, not at a script that
edits its own input.

## Reading a result honestly

- SURVIVED on a test you just wrote for a review finding means the fix is
  unproven. Fix the test, not the verdict.
- KILLED only proves the *mutated* line is covered. It says nothing about the
  lines beside it.
- **Running the test against the pre-fix code is not a substitute for mutants.** That
  baseline can only fail on bugs the old code had. It cannot fail on a bug your own fix
  introduced, so those stay invisible. On 2026-08-07 a fixed script passed 15 assertions and
  the pre-fix copy failed 8 — yet two of the six mutants targeted defects the fix itself had
  added, and the baseline passed both cleanly. Run both: the baseline shows the
  test catches the original class, the mutants show it catches regressions in the new code.
- A test that passes because of a language quirk — `NaN` comparing false
  against everything, a truthy empty object — is testing the quirk. Mutate the
  quirk itself and see whether anything notices.
