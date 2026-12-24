# Build background and troubleshooting

Read this when GitHub Actions cannot build the image, when a local build stalls, when emulated test results look wrong, or when you need the reason behind a build step.

## Local build and push

The fallback for when the build workflow cannot run. The workflow and the required checks both run
in the homelab repo, so look at homelab's runs, not the fork's (§ "CI jobs with zero steps").

| If | Then |
|---|---|
| every homelab job ends with zero executed steps (a billing block) | stop before you build or push. The version-bump PR cannot merge, because its required checks cannot pass, and only the operator can change that. Tell the operator, and go on only after the checks can pass |
| other homelab jobs run their steps, and only the build workflow fails | build on the Mac with the steps below |

1. Make a worktree of the fork's latest `origin/main`, and run the fork's CI steps in it (SKILL.md § 2).
2. Pick the version: the next patch above the higher of the deployed tag and the newest git tag. If a
   Renovate PR is still open, the git tag is the higher one. Never reuse a version, because the push
   overwrites the image that has it.

   ```bash
   git -C /Users/akhozya/source-code/homelab fetch --tags origin main
   git -C /Users/akhozya/source-code/homelab show origin/main:apps/claude-telegram/deployment.yaml | grep -m1 'claude-telegram-bot:'
   git -C /Users/akhozya/source-code/homelab tag -l 'claude-telegram-v*.*.*' --sort=-v:refname | awk 'NR==1'
   ```
3. Start Rancher and set `DOCKER_HOST` (SKILL.md § 3), then build amd64, under emulation on Apple silicon:

   ```bash
   cd /Users/akhozya/source-code/claude-telegram-bot-<task>
   docker build --platform linux/amd64 \
     --build-arg BUILD_TS=$(date -u +%Y%m%dT%H%M%SZ) \
     -t ghcr.io/akhozya/claude-telegram-bot:<VERSION> .
   ```

   If a retry does not clear an `i/o timeout` on the base image, read § "BuildKit metadata stall".
4. Run the in-image checks (SKILL.md § 3), then push. This needs `write:packages` (`gh auth status` to confirm).

   ```bash
   docker push ghcr.io/akhozya/claude-telegram-bot:<VERSION>
   ```
5. Deploy by hand (SKILL.md § 4). That section also says when to tag the merge commit.
6. Check the running bot (SKILL.md § 5).

## Tag a local build

The workflow pushes the git tag itself, so tag only an image you built on the Mac. Tag the merge
commit, not the primary tree's HEAD, because another PR can merge after yours. Push only the tag:

```bash
git -C /Users/akhozya/source-code/homelab -c tag.gpgsign=false \
  tag -a claude-telegram-v<VERSION> -m "claude-telegram <VERSION>" <merge-commit-sha>
git -C /Users/akhozya/source-code/homelab push origin claude-telegram-v<VERSION>
```

If you need the reason for this order, read reference-deploy.md § "Why tag after the merge".

## Why no compile step and why --frozen-lockfile

The image has no compile step: `package.json` has no `build` script, and the image runs
`src/index.ts` directly. The fork's CI and the host check in SKILL.md § 2 both run
`bun build --compile` to check that the app bundles. Neither ships the resulting executable.

`--frozen-lockfile` here, deliberately: it proves the committed lockfile is what CI would
resolve. The Dockerfile uses `bun update` instead, so the image can float **past** the lock —
which is exactly why the checks must also run inside the image (SKILL.md § 3).

## BuildKit metadata stall

A retry does not always clear it. On 2026-08-13 two builds in a row died on the same line —
`failed to resolve source metadata for docker.io/oven/bun:<tag> ... dial tcp 98.84.245.6:443:
i/o timeout` — while `docker run alpine:3` pulled fine and reached the same registry from inside
the VM. BuildKit's metadata HEAD is the part that hangs, not egress. Pull the base image by hand,
then rebuild; the build then reads it from the local store and completes:

```bash
docker pull --platform linux/amd64 oven/bun:1.4-alpine   # not run here; use the tag in the Dockerfile's FROM lines
```

## Emulated vs native test results

| Run on an M-series Mac | Emulated (`docker run --platform linux/amd64`) | In the cluster (`kubectl exec`) |
|---|---|---|
| 2026-08-07 | 4-6 of 479 failed. With a raised hook budget, all 526 ran and 34 failed (`Not connected`) | 526 run, 0 failed, 22s |
| 2026-10-17, image 1.32.20 | 536 run, 0 failed, 42s | 536 run, 0 failed, 22s |

Nobody has measured why the MCP failures stopped, so the in-cluster run stays the post-deploy gate.
If an emulated run fails, compare each failing test with the in-cluster run. A test that also
fails in the cluster is a code defect. A test that fails only under emulation is the
`Not connected` class above.

## Skipped zip-fixture test in the image

On the host it passes, so host and image totals differ by one by design.

## CI jobs with zero steps

During a billing block GitHub still creates each run, but every job ends with zero executed steps.
Run these two commands, then take the row that fits in the table under § "Local build and push".

```bash
gh run list --repo AKhozya/homelab --limit 3
gh run view <id> --repo AKhozya/homelab --json jobs --jq '[.jobs[] | {name, steps: (.steps|length)}]'
```

## Why the CI-built image needs the in-image checks

They matter MORE on this path, not less: the missing `mcp-config.ts` defect was CI-build-specific
(a local build masks it with the developer's own config), so a CI-built image is exactly the one
to verify.

## Why start from the latest fork main

Renovate lands "Lock file maintenance" PRs on the fork, and **the lockfile is what
moves the Agent SDK**. If you build locally from an older commit, the image can get an older SDK. The surface
probe then reports that version, so it does not validate the updated dependency.

## In-cluster test run: safety and cost

Non-destructive: `test-preload.ts` redirects `AUDIT_LOG_PATH` and `TEMP_DIR`, and the MCP tests
use a chat id no real chat has. It costs the pod ~22s of CPU.

## Why the MCP-config check exists

Verified absent in both the 1.30.0 and 1.30.1 images (how
far back it goes was not checked). It went unnoticed because a *local* build picks up the
developer's own `mcp-config.ts` and looks fine, while a CI build has none — and neither the
suite nor the surface probe covers it.
