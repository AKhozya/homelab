---
name: bash-scripting
description: "Use when writing or editing any bash/shell script (.sh, .bash, a shebang file) or a multi-line bash snippet meant to persist, and for Claude Code Bash-tool quirks (! prefix has no TTY for sudo, a newline blocks git commit, rg missing inside a script). Enforces set -euo pipefail. Prefers installed brew tools over hand-rolled parsing. Gates commits on shellcheck + shfmt. Catches SC2015, unquoted globs, cd-and-cmd, ls|grep, /tmp/$$, missing trap cleanup, SIGPIPE under pipefail."
user-invocable: false
---

# Bash Scripting

Standards for any shell script in this environment.

## Mandatory header

```bash
#!/usr/bin/env bash
set -euo pipefail
```

Relax only with explicit local override:
- `kubectl get x || true` — expected failure, ignore
- `set +e; ...; set -e` — bounded section needing failure passthrough
- `set -u` only — if script intentionally relies on unset-var defaults (rare)

## Anti-patterns (catch in review)

| Bad | Why | Fix |
|---|---|---|
| `A && B \|\| C` | C runs if B fails (SC2015 real bug) | `if A; then B; else C; fi` |
| `ls $dir` in script | unquoted, breaks on spaces | `find` / `fd` |
| `ls \| grep X` | parsing ls is fragile | `find -name '*X*'` / `fd X` |
| `cat X \| jq` | UUOC; also `cd && git` violates safe-bash allow | `jq '.' X` |
| `cd dir && cmd` | breaks safe-bash allow patterns; hangs | `git -C dir cmd` or pass `--cwd`/`-C` |
| `/tmp/$$` | predictable, race condition | `mktemp` |
| a temp file or folder with no cleanup trap | it stays on disk after an error or a Ctrl-C, and it can hold a secret | `tmp=$(mktemp -d)`, then on the next line `trap 'rm -rf "$tmp"' EXIT`. In bash, the EXIT trap also runs when SIGINT or SIGTERM ends the script. Do not add `INT TERM` to that trap: the script can then carry on after the signal |
| `wget X` no fallback | silent fail | `wget -qO- X \|\| { echo fail >&2; exit 1; }` |
| `if [ $? -eq 0 ]` | brittle | `if cmd; then` directly |
| `for f in $(ls)` | breaks on spaces/newlines | `for f in *.sh` or `find -print0 \| while IFS= read -r -d ''` |
| `read line < file` no `-r` | mangles backslashes | `read -r line` always |
| trap leak between iterations | cleanup runs once at EXIT | combine cleanup, set `trap '' EXIT` to disable when needed |
| `sudo -n cmd` over SSH | non-interactive sudo fails → pam_faillock counter ticks toward lockout | An agent never runs sudo over SSH. Give the user the `ssh -t` command to run in their own terminal, or a script for anything longer than one command. See `/homelab-node-fix` |
| `kubectl … -o json \| jq '.items[]…'` as a safety check | `jq` exits 0 on empty input, so a failed read looks like "none" (the permissive answer) | shape-check first: `jq -e 'type == "object" and (.items \| type) == "array"'` (memory `gotchas.md` "`jq` exits 0 on EMPTY input"; `_shared/restart-workload.sh` `json_list_ok`) |
| a predicate function relying on `set -e` | if `if`, `!`, or a non-final position in an `&&`/`\|\|` list tests a function's status, errexit is off for its whole body, so a read error falls through to "not blocked" | `if ! var="$(…)"; then return <blocked>; fi` on every call |
| a helper that `exit`s, called as `var="$(helper)"` | `exit` ends only the substitution subshell, never the caller. If Bash ignores errexit for the caller, the caller carries on with whatever `var` captured | check the assignment's status: `if ! var="$(helper)"; then …; fi` |
| `reply=$(cmd)` when trailing newlines matter, as in a protocol reply | `$(...)` strips every trailing newline, so `ok` and `ok\n\n` look the same | end the output with a sentinel: `reply=$(rc=0; cmd \|\| rc=$?; printf 'x%d' "$rc")`, then `rc=${reply##*x}` and `reply=${reply%x*}`. The `\|\|` keeps the sentinel if `inherit_errexit` is on. If `cmd` is a shell function, the `\|\|` also turns off errexit in its body, so a function that relies on `set -e` runs on after a failed step and can return 0. A separate script keeps its own `set -e`. A variable cannot hold a NUL byte, so this does not work for binary output |
| `cmd >>"$f" 2>/dev/null` to hide a failed redirect | redirects apply left to right, so the shell prints the `>>` error before `2>` takes effect | `{ cmd >>"$f"; } 2>/dev/null` |
| `exec 9>>"$f" 2>/dev/null` | an `exec` with no command applies its redirects to the whole shell, so the shell discards all later stderr | brace-group it: `{ exec 9>>"$f"; } 2>/dev/null` |
| `set -C` as the only guard for a new file | noclobber refuses a regular file or a dangling symlink, but opens a FIFO or a device, also through a symlink. So a FIFO at the name can hang the script or take its output | refuse any existing name first: `[[ ! -e $f && ! -L $f ]]`. Keep `set -C` for a regular file made after the check. A FIFO made after the check still opens. If that matters, write inside a new `mktemp -d` folder, which denies access to other unprivileged users (`review-snapshot`) |
| `mktemp -d` on macOS, with or without `-t prefix` | it ignores `TMPDIR` and writes under `/var/folders/...` (probe on macOS 27.2.1). GNU `mktemp -d` with no template honours `TMPDIR` | put the folder in the template: `mktemp -d "${TMPDIR:-/tmp}/x.XXXXXX"` |
| `sha256sum -c` as the only hash check | macOS `sha256sum -c` exits 0 on a line it cannot parse, so a malformed or empty hash passes (probe on macOS 27.2.1, 2026-12-07) | check the format first: `[[ $sha =~ ^[0-9a-f]{64}$ ]]`, then `sha256sum -c` |
| `n=$(wc -l <file)` compared as a string | macOS `wc -l` pads the number with spaces (`      3`), so `[[ $n == 3 ]]` is false | compare as a number: `[[ $n -eq 3 ]]`. `grep -c .` and `awk 'END{print NR}'` count other things (non-empty lines; a last line with no newline) |
| a comment that starts `# shellcheck …` | shellcheck reads any comment that starts with the word `shellcheck` as a directive, and a prose comment there fails with a parse error | start the comment with another word: `# The shellcheck release …` |
| `cmd \| head -N` under `set -o pipefail` | head exits early → SIGPIPE upstream → pipe exits non-zero → `set -e` kills script silently or captures empty `$()` | Use `awk 'NR<=N'` (reads all, prints first N — no SIGPIPE). Incident: `reference-bashtool-quirks.md` §4. |

If you sweep a repo for every reference to a string, read reference-tools.md § "Anti-pattern: rg misses tracked files in ignored dirs".

## Testing a script

| Check | Failure it prevents |
|---|---|
| prove a test harness from a **fresh clone**, not the working tree | the homelab `.gitignore` ignores `*.log`, and git keeps no empty directory, so fixtures that exist locally can be missing from the commit |
| run node-script tests on Linux too: in homelab, `node-maintenance/lib/tests/heal-harness/run-all.sh check` (Docker) and the `node-script-tests` CI job | macOS `stat` is BSD: a test can pass on macOS and fail on the real platform |
| pin every real-clock input (file mtimes, `stat`) to the fake clock a test uses | if real time passes the test's fixed time, the test result changes |

Memory `gotcha_shell_test_harness` has all 13 traps and their incidents.

## Prefer brew-installed tools (check with `command -v`)

In a script, search with `grep -E`, not `rg`: `rg` is a Homebrew program, and a script that runs with a short PATH does not find it.
If you need to choose a tool for JSON, YAML, CLI output, search, lint or format, read `~/.claude/reference/tools.md`. For the tools that you must not call in a script, and for traps in `yq`, `rg` and the macOS tools, read reference-tools.md.

## Pre-commit gate (run BOTH, both must exit 0)

```bash
shellcheck script.sh
shfmt -i 2 -d script.sh    # -w instead of -d fixes the file
```

**Without `-i`, shfmt expects tabs**, so `shfmt -d` passes a script with tabs that a repo with spaces refuses. Use the width the repo uses: dotfiles, skills included, uses `-i 2`. If the repo's scripts use tabs, leave `-i` out.

SC info-level rules are NOT cosmetic. SC2015 in particular is a real bug.

## Bash tool (Claude Code) — quirk catalog → load `reference-bashtool-quirks.md`

When a Bash-tool symptom below fires, load `reference-bashtool-quirks.md` and follow the matching section — don't improvise.
If you write a script, read reference-bashtool-quirks.md § "What each section holds" to see which sections apply there.

| Symptom | Section (`reference-bashtool-quirks.md` §) |
|---|---|
| `! ssh -t ... sudo ...` → "a terminal is required" (no TTY) | §2 `!` prefix has NO TTY → the user runs it in their own terminal |
| `$()` captures empty / `set -e` silent kill on `cmd \| head -N` (SIGPIPE) | §4 `head -N` SIGPIPE under pipefail → use `awk 'NR<=N'` (redis-master.sh bug) |
| `mapfile: command not found`, `declare: -A: invalid option` or `bad substitution` from a script | §5 macOS `/bin/bash` is bash 3.2 → `#!/usr/bin/env bash` |
| `git commit` Bash call blocked on a newline / `cd`-then-commit two-liner | §6 `git-commit-style.sh` blocks newline → one physical line, `git -C` |
| `rg: command not found` inside a script (yet `rg` works in direct Bash-tool calls) | §7 a short PATH does not hold `rg` → use `grep`/`grep -E` in scripts |
| a test that sends SIGINT to its own process group interrupts the Bash-tool call | §8 start the target as its own group leader (`spawn(..., { detached: true })`), wait for its ready line, then signal that group |

## Loops / parallel

- Iterate files null-safely:
  ```bash
  find ... -print0 | while IFS= read -r -d '' f; do
    process "$f"
  done
  ```
- Spawn parallel: `xargs -P N -n 1` for CPU-bound; **sequential for kubectl** (server rate-limits) and SSH (key auth handshake).

## Exit codes (document at top of script)

- `0` success
- `2` misuse / bad args
- `3` missing required resource (file, secret, cluster object)
- `≥10` domain-specific failure

## Reference

- ShellCheck wiki: `https://www.shellcheck.net/wiki/SC<NNNN>`
- `man bash` POSIX vs bash extensions — bash extensions OK in `#!/usr/bin/env bash`, not in `#!/bin/sh`.
