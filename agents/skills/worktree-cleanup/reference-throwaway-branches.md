# Throwaway branches

`~/.codex/AGENTS.md` (heading "Cleaning up branches") says which branches you may delete without asking. This file says how to push and delete a throwaway branch, such as a probe.

Delete a throwaway branch only with `~/.agents/skills/_shared/branch-drop.sh`. Give each throwaway a unique name, for example `probe-<date>-<random>`.

| If you want to | Run |
| --- | --- |
| push a throwaway for the first time | `~/.agents/skills/_shared/branch-drop.sh create --repo <repo> --branch <name>`. If the remote already has that branch, the script fails. If it succeeds, it records that it created the branch |
| delete a throwaway | `~/.agents/skills/_shared/branch-drop.sh drop --repo <repo> --branch <name> --expect <oid> --remote origin`, with the full oid of the commit whose result you recorded. If you never pushed the branch, leave out `--remote` |

| `drop` exits | Means | Then |
| --- | --- | --- |
| 0 | it deleted what you asked for; it prints a restore command | done |
| 3 | it kept something: the branch moved, a worktree uses it, or the remote branch was not made by `create` | report the reason it prints |
| 2 | usage or git error; a remote check failed before any change | report the error; check what it printed before you retry |

If the script is not installed, keep the branch and tell the user.

If the throwaway has a worktree you created, remove that worktree before `drop`. First check it for ignored files (`git -C <path> status --ignored --short`; ignored paths start with `!!`), because `git worktree remove` deletes them. If the check fails, or the worktree holds ignored files you did not create, keep it. Otherwise run `git worktree remove <path>`, without `--force`. If the removal fails, keep the worktree and the branch, and report it.
