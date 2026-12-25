# Kyverno Policy Promotion — scripts

Read this when you need the flags, exit codes or limits of a script in `scripts/`.

| Script | Use |
|---|---|
| `scripts/scan-violations.sh [--policy <name>] [--json] [--force-regen]` | Lists PolicyReport fails. Read-only unless you pass `--force-regen`, which deletes all policy reports and restarts the reports controller. Exit codes: the table below. |
| `scripts/seccomp-violators.sh [--json] [--count] [--exclude-ns a,b]` | Read-only LIVE-pod seccomp audit (RuntimeDefault), grouped ns/owner. Bypasses lagging PolicyReports; point-in-time (also check CronJob/Job templates). Exit 0 clean / 1 violators. |
| `scripts/check-policy-action.sh <policy-name>` | Read-only. Prints live vpol `spec.validationActions` (Audit / Deny / unknown). |
| `scripts/prepare-enforce.sh <policy-file-path>` | Local edit: `validationActions` [Audit] → [Deny]. Runs plain `--dry-run=server` (NOT `--server-side`). Does NOT commit. |

| Exit code of `scan-violations.sh` | Means |
|---|---|
| 0 | clean |
| 1 | violations |
| 2 | a usage or dependency error, or the script could not read the reports |
| 3 | the script does not trust an empty or old report set, or the reports were still growing at the timeout |
| 4 | the script could not delete the reports, or the controller did not restart |

## Script quality

All scripts are `set -euo pipefail` with `shellcheck`/`shfmt` clean.
