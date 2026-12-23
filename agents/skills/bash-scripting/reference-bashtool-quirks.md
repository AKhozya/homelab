# Bash Scripting — Claude Code Bash-tool quirk catalog

Read the section that `SKILL.md` names for your symptom. Each one has the cause, the fix and the session that showed the problem. The last section says where each one applies.

Other files cite these section numbers, so keep them. Numbers 1 and 3 are not in use.

## 2. `!` prefix has NO TTY → interactive sudo impossible

`! ssh -t ... sudo ...` fails with `sudo: a terminal is required to read the password`. The `!` prefix runs in a non-interactive subshell — no PTY allocation, even with `-t -t`.

**Fix**: an agent never runs sudo over SSH. For one command, give the user the `ssh -t` line to run in their own terminal app (Ghostty/iTerm). For more than that, write a script, copy it over with `scp`, and ask the user to run it.

## 4. `cmd | head -N` under `set -o pipefail` SIGPIPE-kills upstream

When upstream produces > N lines, head exits early → SIGPIPE to upstream → pipe exits non-zero → `set -e` kills script silently OR `$()` captures empty string. Real bug found in `redis-master.sh` (returned empty, exited 0).

**Fix**: use `awk 'NR<=N'` (reads to EOF, only prints first N — no SIGPIPE).

```bash
# BAD
MASTER=$(kubectl exec ... | head -1)
# GOOD
MASTER=$(kubectl exec ... | awk 'NR==1')
```

## 5. macOS `/bin/bash` is bash 3.2

A script whose first line is `#!/bin/bash`, or a command that starts with `/bin/bash`, runs bash 3.2.57 on the Mac. `bash` on `PATH` and `#!/usr/bin/env bash` run Homebrew bash 5.3, which is also the Bash tool's shell.

```bash
/bin/bash -c 'mapfile -t X < <(printf "a\n")'   # → /bin/bash: mapfile: command not found (2026-12-12)
/bin/bash -c 'declare -A m'                     # → declare: -A: invalid option
/bin/bash -c 'v=AbC; echo "${v,,}"'             # → bad substitution
```

**Fix**: start each new script with `#!/usr/bin/env bash`. If a script must keep `#!/bin/bash`, write it for bash 3.2.

`UID=$(...)` fails in bash 3.2 and bash 5.3, where `UID` is read-only. Use another name.

## 6. `git-commit-style.sh` blocks ANY newline in a `git commit` command

`~/.claude/hooks/git-commit-style.sh` (PreToolUse) exits 2 if a command contains `git commit` AND a literal newline (`case "$COMMAND" in *$'\n'*`). Repeatedly tripped by the reflex `cd /path`⏎`git commit -m '…'` — the two-liner's newline alone blocks it, even though it's a single, clean commit. Forces a manual approve each time.

```bash
# BLOCKED (newline before git commit):
cd /repo
git commit -m 'msg'
# OK (one physical line, no cd):
git -C /repo add f1 f2 && git -C /repo commit -m 'msg'
```

**Rule**: when a Bash command contains `git commit`, emit it as ONE physical line — no `cd` prefix line, no `\`-continuation, no heredoc. Use `git -C <abs-repo>` (or `git -C <abs-worktree>`) for the directory. Hook also blocks heredoc bodies + AI markers (`Co-Authored-By: Claude`, `🤖`, `Claude Code`). See gitops-workflow §3.

## 7. `rg` can be missing inside a script (inverse of §2 and §6)

A tool that works in direct Bash-tool calls can FAIL inside a script. `rg` is a Homebrew program at `/opt/homebrew/bin/rg`. A script that runs with a short PATH does not find it: `env -i PATH=/usr/bin:/bin bash -c 'command -v rg'` prints nothing. The other Homebrew tools can be missing for the same reason, but `grep` is always at `/usr/bin/grep`.

**Rule**: in any `*.sh`, use `grep` / `grep -E` (always `/usr/bin/grep`), never `rg`. `rg` stays fine in direct Bash-tool one-liners. ERE maps cleanly: `rg -i 'a|b'` → `grep -iE 'a|b'`; `rg -o pat` → `grep -oE pat`; capture-replace `rg -r '$1'` → `grep -oE` + `sed`.

```bash
# in a script:
rg   -qi 'redirect.uri|not.allowed' f   # → command not found → silent fail
grep -qiE 'redirect.uri|not.allowed' f  # correct
```

Real bug (2026-06-02): `_shared/oidc-verify.sh` used `rg -qi` inside an `[[ ... ]] || rg ...` guard; non-interactively rg errored, the `||` fell through to else, and the redirect_uri allowlist probe silently reported PASS (false-negative). Fixed → `grep -qiE`. The kb-hygiene scripts use grep for the same reason.

## 8. A SIGINT to your own process group ends the Bash-tool call

A test of Ctrl-C behaviour often sends SIGINT to a whole process group: `process.kill(-pgid, 'SIGINT')` or `kill -INT -<pgid>`. If the test shares the Bash tool's process group, that signal reaches the tool's shell too. If you move the call into a script that still shares the tool's group, the signal still reaches the shell.

**Fix**:

1. Start the process under test as its own group leader. In Node: `const p = spawn(node, [script], { detached: true })`.
2. Wait for its ready line. The target prints it after it starts its children and installs its SIGINT handler.
3. Send SIGINT to that group only: `process.kill(-p.pid, 'SIGINT')`.

| Case | Observed |
| --- | --- |
| 2026-12-07, SIGINT to the test's own group from a Bash-tool call | the call ended: exit 1, no output |
| the same test with the target as group leader, one attached and one `detached: true` child | `{"attached":"SIGINT","detached":0}` |

## What each section holds

| Section | Applies |
| --- | --- |
| §2, §6 | to direct Bash-tool calls only |
| §4 | to direct calls and to scripts |
| §5 | to each script or command that `/bin/bash` runs |
| §7 | to scripts only: `rg` works in a direct call |
| §8 | to any process in the Bash tool's process group, a script that the tool starts included |
