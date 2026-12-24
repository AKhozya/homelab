---
name: gitops-verify
description: 'Use ONLY to verify after a PR merges infra changes, after a Flux reconcile, or before/after a maintenance window: git, dry-run, Flux, pods, events, VMAlert+Alertmanager, Kyverno and priority-class checks with a PASS/FAIL/WARN/SKIP report. NOT for symptom-driven diagnosis → k8s-diagnostics.'
---

# /gitops-verify

## When to Activate
- After pushing infra changes
- After Flux reconciliation
- Health check before/after maintenance

## Instructions

Run all checks via script, then format the table from JSON.

```bash
bash ~/.agents/skills/gitops-verify/scripts/run-checks.sh          # JSON
bash ~/.agents/skills/gitops-verify/scripts/run-checks.sh --text   # human summary
```

**`?` or `unavailable` in any field means that the fetch failed. It is never a PASS.** Report that check as FAIL and give the reason. For any other value, use this table. If the status is not PASS, run the command in the last column for the detail:

| Field | Status | Detail |
|---|---|---|
| `git.dirty_files` | 0 → PASS, else WARN | `git -C ~/source-code/homelab status --porcelain` |
| `yaml` | `fail` above 0 → FAIL. If `fail` and `pass` are both 0 → SKIP. Else PASS, with the `skipped` count | `kubectl apply -f <file> --dry-run=server` |
| `flux` | `failed` above 0 → FAIL. Else `reconciling` above 0 → WARN: run the script again when it settles. Else PASS | `bash ~/.agents/skills/_shared/flux-status.sh --failed` |
| `pods` | `unhealthy=0` → PASS, else FAIL | `bash ~/.agents/skills/_shared/pod-health.sh` |
| `events_warn_recent` (last 5 min) | 0 → PASS, else WARN (judgment: any actionable?) | `kubectl get events -A --field-selector=type=Warning --sort-by='.lastTimestamp'` |
| `alerts` | `vmalert=0 alertmanager=0` → PASS, else FAIL | `bash ~/.agents/skills/_shared/check-alerts.sh`. VictoriaMetrics stack: `/monitoring-check` |
| `kyverno_violations` | 0 → PASS. Only known acceptable ones (stale null namespace reports) → WARN. New actionable ones → FAIL | `bash ~/.agents/skills/_shared/check-kyverno.sh` |

What the script does not cover:

- `yaml` tests at most five YAML files: those that differ between the commit before `HEAD` and the working tree of `~/source-code/homelab`. If that tree has uncommitted edits, the five can include them.
- `flux` counts only Kustomizations, by their Ready state. Also run `bash ~/.agents/skills/_shared/flux-status.sh --all` and report a FAIL in each of these cases:
  - a HelmRelease is not Ready
  - anything is suspended (`True` in the fourth column)
  - the output has `(flux helmrelease fetch failed)`. The command still exits 0, but it checked no HelmRelease. Run it again before you give a verdict

Report one row per check (`#`, Check, Status, Details) and an overall verdict. Show details for every check that is not a PASS.

## Optional add-on check

Run BOTH after any priorityClassName-touching commit:
```bash
bash ~/.agents/skills/_shared/audit-priority-class.sh --count    # baseline comparison
bash ~/.agents/skills/_shared/audit-priority-class.sh --missing   # MUST be empty for "fully closed" claim
```
- `--count` catches regression: `homelab-critical` should stay ≥ baseline.
- `--missing` is the only honest signal: lists Running pods at NULL priority. **`--count` alone misses workloads silently kept at NULL** (e.g. F-30 2026-05-29 — 4 setup Jobs were missed by the file-map investigator and only caught by `--missing` post-deploy). Always run `--missing` before declaring a tier-injection task done.
- `~/.agents/skills/_shared/REFERENCE-postrenderer-priorityclass.md` says how to check whether a chart reads `priorityClassName` and what to do if it does not. Read it before you add the value to a HelmRelease, and if `--missing` lists a pod from a HelmRelease that already sets it.
