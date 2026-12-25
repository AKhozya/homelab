# agent-diag: node SSH from the claude-telegram pod

The bot's node SSH key runs only `agent-diag`, a forced command. This page is a usage guide. If it and `node-maintenance/ansible/roles/base_config/files/agent-diag` disagree, follow the script.

`homelab-node-fix` does not work from the pod: there is no pty and no interactive shell. Operator sessions from the Mac use a different key and are unrestricted.

## Every call

| Rule | Example |
|---|---|
| One command per call. No pipes, redirects, quotes or `&&` | filter on your side: `ssh worker-node journalctl -u k3s-agent --since=-10min \| grep sandbox` |
| No space inside an argument | `--since=…`, not `--since '…'` |
| Options are an allowlist, spelled in full. The script refuses an abbreviation (`--sinc=`) or a cluster (`-qn`), because that is how `-H` (remote ssh) and `--vacuum-size` (deletes journals) get past a pattern | `--no-pager` |

## Commands

| Command | Allowed (the common options; `opt_ok` in the script has the full list) |
|---|---|
| `journalctl` | `--no-pager`, `-u`/`--unit=`, `-n`/`--lines=`, `--since=`, `--until=`, `-p`/`--priority=`, `-o`/`--output=`, `-k`, `-r`, `-x`. `--list-boots` lists the boots. For an earlier boot, attach the offset: `-b-1` or `--boot=-1`. The script refuses `-b -1`, because a lone `-1` counts as an option |
| `systemctl` | the subcommand comes first: `status`, `show`, `cat`, `is-active`, `is-enabled`, `is-failed`, `list-units`, `list-unit-files`, `list-timers`. Then the unit, then `--property=`, `--type=`, `--state=`, `--value`, `--all`, `--no-pager` |
| `ps` | `-e`, `-f`, `-ef`, `--sort=`, `aux` or `auxww`. Not `-o` or `-eo`: `ps aux` already shows RSS |
| `cat`, `ls` | only the paths below. `ls` with no path lists the login home |
| `uptime`, `vmstat` | |
| `sar`, `dmesg`, anything else | refused |

## Paths for `cat` and `ls`

If a path contains `..`, the script refuses it. The login account is the operator's own, so an open `cat` would read any file.

| Path | Allowed |
|---|---|
| `/etc`, `/sys`, `/var/log`, `/usr/local/bin`, `/usr/local/sbin` | everything below |
| `/proc` | the system-wide files (`/proc/meminfo`, `/proc/loadavg`, …), `/proc/pressure/{cpu,io,memory}`, and per process `status`, `stat`, `cmdline`, `io`, `limits`. Nothing deeper, because `/proc/self/root` links to `/` |
