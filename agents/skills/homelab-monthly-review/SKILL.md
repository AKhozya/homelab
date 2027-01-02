---
name: homelab-monthly-review
description: 'Use for the monthly homelab review ("monthly review", "homelab review", the 1st-week review wakeup): node security scans, Kyverno PolicyReports, trivy-scan image CVEs, the Popeye score diff, alerts, Flux/CI, certs, backups, disk, DB health, stale resources, renovate, rotation deadlines, pending items, upstream re-checks, skill stocktake and actualization, subsystem maps, docs, comment hygiene, memory/KB health, worktree-guard marker age; then fixes via a worktree and /gitops-workflow.'
---

# Homelab monthly review

**Lesson (2026-06-05): checklist-following ≠ completeness** — sweep every posture surface, then act.

## Phase 0 — prep
1. `git fetch origin main`. Never pull in the main tree: only `merge-worktree.sh` moves it.
2. Worktree: `git worktree add .claude/worktrees/monthly-review -b wt-monthly-review origin/main`.
3. Ledger: `~/homelab-monthly-review-<YYYY-MM>.md`, outside the worktree, because a cleanup run can
   delete a worktree that still holds uncommitted files (memory `gotcha_fresh_worktree_reaped_by_cleanup`).
   Record each finished item as one row with its evidence (commit, PR, command output).
4. Check that the homelab memory folder exists. `<memory-dir>` below means `~/.claude/projects/-Users-akhozya-source-code-homelab/memory`. If it is missing or holds no `MEMORY.md`, skip the memory work in steps 5 and 6, in Phase 2 item 6 and in Phase 5. Tell the user which checks you skipped, the rotation deadlines included.
5. Gather: ANALYSIS `Upcoming deadlines` table, `docs/SECRETS_ROTATION.md` due dates, memory `project_maintenance_schedules` rotation deadlines, HOMELAB_HISTORY last-month entries.
6. List overdue + due-this-month + event-gated items whose event fired (check evidence, e.g. kernel upgrade for UFW-class validations).

## Phase 1 — posture sweep (read-only, parallel-safe)

| Surface | How | Record (diff vs prior month) |
|---|---|---|
| Node security scans | compact grep below — NO sudo (logs `root:adm` 640, both users in adm) | suspect files / rootkits / warning count per node. arch-audit: the packages with known CVEs per node; `Update to at least` = an update exists; check that the weekly update installs it |
| Kyverno | `kubectl get vpol` (CEL ValidatingPolicies, all READY true + `validationActions: [Deny]` — sole engine since 2026-07-12, CPs/parity retired) + polr summary jq below | fail must = 0 |
| Image CVEs — trivy-scan (monthly CronJob in `trivy-scan` ns since 2026-07-14; replaced trivy-operator) | **Run it on review night**: `kubectl create job trivy-scan-manual-<date> --from=cronjob/trivy-scan -n trivy-scan` → ~15-30min for ~80 images (11min measured 2026-07-14 authenticated) → `kubectl logs job/... -c trivy` (per-image CRITICAL/HIGH tables; the job makes up to 3 attempts per image; if all fail, it prints `FAILED after`, scans the remaining images, then exits 1). Scheduled run (1st 08:00 UTC) output lands in Loki if pod already TTL-reaped (24h). **Saturday caveat**: weekly upgrade+rolling-reboot window = Sat 04:30 UTC + cascade — a reboot mid-scan kills the job; review night on a Saturday → launch well clear of the window (late evening UTC or Sunday) | per-image CRITICAL/HIGH tally trend; fixable = Renovate bump or upstream issue (see 3 filed 2026-07-05) |
| Popeye | `kubectl create job --from=cronjob/popeye popeye-manual-<date> -n popeye` → wait → logs | score + section deltas. Resource warns (POP-109/110/505) = right-sizing class, load-dependent — don't panic-tune. Operator-owned Service lints in `databases/` (POP-1106/1100/1102 on Percona/Redis svcs) = known cosmetic |
| Alerts | `bash ~/.agents/skills/_shared/check-alerts.sh` (VMAlert and Alertmanager; reports a failed fetch instead of an empty list) | only Watchdog |
| Flux | `flux get kustomizations` — READY is column 4, not 3 | all True |
| CI | `gh run list --branch main --limit 10` (both required workflows: Validate and Secret scan). Classify a red Validate run with `bash ~/.agents/skills/_shared/ci-red-classify.sh main <sha>`; for a red Secret scan, read its log. If concurrency cancels a Validate run because a newer push supersedes it (`cancel-in-progress`), judge the newer run | newest run of each green, or INFRA-RED with a GitHub incident to match |
| Certs | `kubectl get certificate -A` — any not Ready / renewal near | all Ready |
| Backups | 6 backup CronJobs last-run status + NAS replication recency | all on schedule |
| Disk | per-node `df` on `/` + W2 `/mnt/extra-storage` (DiskPressure history) | % used trend |
| DB health | CNPG status + Percona ready + Redis sentinel `ckquorum`; PG/MySQL primaries pinned W1 (`db-primary-pin` drift check — pin drifts SILENTLY on failover; Redis NOT pinnable, report-only) | healthy + on-pin |
| Stale resources | `/cluster-stale-cleanup` quick scan | cleanup recs |
| Node-maintenance | phase1/phase2 last `systemctl show -p ActiveState,Result` + CP `phase2-pending` absent + per-node `checkupdates` count | both `success`, no stuck flag, counts ≈ 0 — proves workers actually current, not just CP (AUR-build cascade left workers a week stale 2026-06-20; see `gotcha_node_maintenance_aur_build`) |
| Renovate | `gh pr list --state open` | open PRs triaged |
| Executor VPC Service | "VPC Service" in `apps/executor/README.md`: `npx wrangler@<version> vpc service list`, then `vpc service get <ID>`. Compare the tunnel with `CF_TUNNEL_UUID` from `sops -d infrastructure/configs/cloudflare/tunnel-mgmt-token.yaml`, read into a shell variable and never printed. A VPC Network is a binding in a Worker, not an account resource: run the README's binding loop for every Worker that the dashboard's Workers & Pages page lists (wrangler 4.173.1 cannot list Workers). The dashboard's Workers VPC → Networks tab lists the targets a Worker could bind, not the Workers that bind them | each a failure if it differs: exactly one service named `executor`; host and port equal the README; tunnel equals `CF_TUNNEL_UUID`; every VPC binding prints `-> executor`; no `FAIL` line |

```bash
# security scan rollup — all 4 nodes, current + prior month, prev computed
bash ~/.agents/skills/homelab-monthly-review/scripts/security-scan-rollup.sh

# kyverno violations summary (strict shared check — exit 2 on fetch fail)
bash ~/.agents/skills/_shared/check-kyverno.sh --summary
```

## Phase 2 — checklist core
1. **Skill review** — check every skill in `~/.agents/skills/` against the repo and the cluster, and correct the facts that changed. Start one read-only agent for each kind of check below. Before you edit, confirm against the repo that a claim is out of date. If you move text to another file, run `lossless-verify.sh`. Then run `/chezmoi-sync`:
   - **Mechanical**: `bash ~/.agents/skills/kb-hygiene/scripts/lint-skill-scripts.sh` (shellcheck + shfmt + rg-as-command) + `bash ~/.agents/skills/kb-hygiene/scripts/skill-sizes.sh` (FAT >1000w → relocate situational detail to `reference-*.md`, keep routing pointer in SKILL.md).
   - **Test suites**: run every skill test and require each to pass:
     `for t in $(find ~/.agents/skills -path '*/tests/test-*.sh' -not -path '*/node_modules/*'); do bash "$t" >/dev/null 2>&1 </dev/null && echo "PASS $t" || echo "FAIL $t"; done`
   - **Skill leftovers on the pod**: this check finds skill paths that the pod holds but dotfiles does not manage, and audits the Linux block of `.chezmoiremove`.
     1. Read reference-skill-review.md § "Skill leftovers on the pod". It says what to do with each exit code and each list, and which decisions the operator makes.
     2. Finish every dotfiles push of item 1. Push nothing to dotfiles until this check ends.
     3. Start `~/.agents/skills/chezmoi-sync/scripts/pod-skill-leftovers.sh --wait` on the Mac, in the background. It needs `kubectl`. It polls until the pod's checkout reaches `origin/master`, and then runs the audit. It starts no new poll after 40 minutes, but a poll that already runs may finish later. After that it runs the audit in any case.
   - **Descriptions**: frontmatter `description:` loads into EVERY session's system prompt — trim body-detail/history narration, but preserve ALL trigger phrases, "NOT for → sibling-skill" routing, and NEVER/ONLY safety rules. Touch only the description value, never other frontmatter keys (`metadata.triggers`, `user-invocable`).
   - **Retirement propagation**: for anything retired/replaced since last review, `grep -ril "<name>" ~/.agents/skills` — the dominant skill-rot class.
   - If you edit a skill body, read reference-skill-review.md § Changelog narration and codification.
     Keep incident dates, SHAs and repro steps that change what the operator does.
   - **Upstream skills**: check `~/.agents/.skill-lock.json` — never hand-edit upstream-installed skills (update clobbers); findings there = report or uninstall.
   - Flag skills with no invocation in >3 months for retirement review.
   - **Repo snapshot** (`agents/` in the homelab repo, a read-only copy of the skills that run the cluster; the user decided this scope on 2027-01-02). If `scripts/sync-agents.sh` is absent, or the review is not running on the Mac, skip the step and say so in the report. Otherwise:
     1. Work in this review's task worktree, never in the main tree.
     2. Run `scripts/sync-agents.sh --check`.
     3. Take the row for its exit code in reference-skill-review.md § "`sync-agents.sh` exit 1" or § "`sync-agents.sh` exit codes other than 1". If a row asks for `--update`, take the row for that run's exit code too. The same sections cover the public check and the commit.
     4. If exit 3 or 4 shows that `origin/main` contains a forbidden file or term, decide on a history rewrite before the next push.
2. **Subsystem-map verify** — the maps in `docs/subsystems/` carry structure/relations/gotchas only, per the content rules in `docs/subsystems/README.md`: NO image/chart versions, NO counts, NO changelog. Pass = 1-2 agents checking each map's path anchors + relation claims against manifests (trust manifest over doc), plus a rule-violation grep: `rg -n '\b\d+\.\d+\.\d+' docs/subsystems/` (hits other than IPs/ports = drift back into versions). No live-cluster fact dump — nothing in the maps should need one.
3. **Docs currency** — beyond the subsystem maps: ARCHITECTURE.md, HOMELAB_ANALYSIS platform facts, `docs/disaster-recovery/README.md`, `node-maintenance/README.md`, SECRETS_ROTATION. Spot-check dated claims, versions, counts, and schedules against live/repo; for anything retired or replaced THIS month, `git grep -il "<name>" docs/` and purge live-voiced references (same retirement-sweep method as the memory item below). Docs asserting something the cluster no longer does = highest-priority fix.
4. **Code comment hygiene** — two lenses over repo comments (start from subsystems touched in the last month, `git log --since` file list):
   - *Stale*: claim-bearing comments (versions, schedules, counts, "temporary", "since <date>", "X does Y") cross-checked against the code and docs they describe — reason about which side is wrong; a comment contradicting reality gets fixed or deleted in the same worktree.
   - *Restatements and padding*: follow the `comment-sweep` skill, which says what earns a comment its place and what never to cut.
5. **Over-engineering sweep** — read the script/tooling surface (`node-maintenance/**`, `scripts/**`, `.claude/hooks/`) for code that does more than its job needs: options nobody passes, wrappers around one call, hand-rolled logic an installed tool already does. Triage findings against GitOps conventions; drop nits that fit homelab patterns. See gap-note on scope before acting.
6. **Memory/KB health (light — full pass = `/kb-hygiene`)** — dominant rot class is staleness, esp. RETIREMENTS NOT PROPAGATED:
   - `bash ~/.agents/skills/kb-hygiene/scripts/index-integrity.sh <memory-dir>` — 0 orphans/dangling expected.
   - `wc -c <memory-dir>/MEMORY.md` — the read limit is 24.4KB. If the index is over 17.1KB, trim it line by line with the fact-coverage method in `~/.agents/skills/kb-hygiene/reference/authoring-guidance.md`.
   - Retirement sweep: for anything retired/replaced THIS month (gate, procedure, workload, role), `grep -ril "<name>" <memory-dir> ~/.agents/skills`. Mark each obsolete instruction as superseded.
   - Compare 3-5 versions or counts in the memories with the repo (`installed_plugins.json`, role count, image tags). Replace each with a pointer to the authoritative file, even if it still matches.
   - Run `/kb-hygiene` if its last full run is more than 6 months old, or if the notes have grown into long prose that is hard to scan. Memory `reference_kb_hygiene_review` lists the past runs.
7. **Worktree-guard marker** — `ls -la <repo>/.claude/.allow-main-edits 2>/dev/null`; older than a day → delete (stale marker = guard silently down; 3-week guard-down incident 2026-07-04, memory `reference_worktree_isolation`).

## Phase 3 — pending sweep + upstream re-checks
- Re-check each pending item's upstream issue state (`gh api repos/<o>/<r>/issues/<n>`); retarget or close with evidence.
- Anything metric-gated (memory limits, soak windows): query VMSingle through the API-server proxy, which needs no port-forward: `kubectl get --raw "/api/v1/namespaces/monitoring/services/vmsingle-vmsingle:8429/proxy/api/v1/query?query=<url-encoded max_over_time(...)>"`. Record peak windows, not just instant values. Limit ≠ reservation — don't shrink limits on critical-path (DNS) for cosmetic savings.

## Phase 4 — actions
- Decisions (security tradeoffs, live failovers) → AskUserQuestion ONCE, batched.
- Live cluster ops (failover tests, re-pins) serialized, AFTER GitOps edits validated; verify app reconnect (immich ioredis — see `db-primary-pin` caveats).
- Edits: worktree → `/homelab-yaml-validate` → peer static pre-commit review loop (per /gitops-workflow) → commit → `merge-worktree.sh` (a PR; the required checks gate the merge) → watch the merge commit's run (/gitops-workflow step 3c) → `fr` → verify. If GitHub Actions is down, nothing merges: re-run the cancelled jobs after it recovers (githubstatus.com).
- Rotation batch due (Phase 0 found it) → `secrets-rotation` skill, run after the Phase 1 sweep (baseline first). The agent runs it end to end, merges included, one engine per merge (operator, 2026-10-02).
- The review loop's state table decides when to commit.

## Phase 5 — docs + memory
1. ANALYSIS: `Upcoming deadlines` rows (close or retarget with evidence; add next month's items).
2. HISTORY: one dated entry at the top, per-item outcome + evidence. Then trim: HISTORY keeps 3 months. First read the `## Milestones` table at the top of HISTORY: if an entry you are about to delete falls in a quarter that no row covers, add a `| Q<n> <year> |` row that names that quarter's main changes, read from its entries. Delete every entry whose `### YYYY-MM-DD` date is more than 3 months before the review date. An entry runs from its heading to the next `## ` or `### ` heading. Git keeps the deleted text. Then, for each deleted date, find every reference to it. Most are plain text ("see HOMELAB_HISTORY 2026-06-28", "2026-07-31, see HISTORY"), not links, so search for the date near the word HISTORY as well as for anchors:

   - repo, outside HISTORY: `git grep -n -E -e 'HISTORY.{0,40}<date>' -e '<date>.{0,40}HISTORY' -- . ':!docs/HOMELAB_HISTORY.md' ':!agents/'`
   - inside HISTORY: `grep -n -E -e '\(#<date>' -e '<date> entry' docs/HOMELAB_HISTORY.md`
   - memory: `rg -n -F -e '<date>' <memory-dir>`, then read each match and keep those that send the reader to HISTORY

   Replace each with a commit: the commit that made the change or, if the change had no commit (a live fix), the commit that added the entry's heading line. Several entries can share a date, so search for the full heading line: `git log --format=%h -S '<heading line>' -- docs/HOMELAB_HISTORY.md | tail -1`. If the 2026-09-28 rewrite introduced the heading, this returns the rewrite commit. That commit's diff also holds the whole entry. Check each SHA with `git merge-base --is-ancestor <sha> origin/main`.
3. Memory: update each file whose claims changed (e.g. auth flow shape). If its point changed, also update its `description:` line and its `MEMORY.md` line.
4. `/chezmoi-sync` any `~/.claude/**` edits.
5. Teardown worktree.

## Known gap-classes (keep honest)
If you mark a Popeye score, a DB primary pin or an event-gated item clean, first read reference-gap-classes.md § Gap classes.
- Check DB primaries every review, even if nothing alerted.
- If you run the over-engineering sweep, first read reference-gap-classes.md § Over-engineering sweep scope.
