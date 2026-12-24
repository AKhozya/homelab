---
name: claude-telegram-release
description: Use to build, publish and deploy a new claude-telegram-bot image ("rebuild the bot", "new bot version", "publish the bot image", "release the bot"). Covers GitHub Actions and, if the Actions build cannot run, the local amd64 build on the Rancher socket, plus the live tool-surface probe and the homelab deployment bump.
user-invocable: true
---

# claude-telegram bot release

Repos: fork `/Users/akhozya/source-code/claude-telegram-bot` (source + tests) ·
`/Users/akhozya/source-code/homelab` `apps/claude-telegram/deployment.yaml` (deployment).

The bot builds in **homelab's** `.github/workflows/claude-telegram-build.yml`, which checks out the
fork via `repository: AKhozya/claude-telegram-bot`. The fork itself holds only `ci.yml`: there is no
build workflow there to find.

| If | Then |
|---|---|
| Renovate has an open PR for the bot image, or you wait for the next scheduled build | § 1, the normal path |
| a fork change must ship now, or the version needs a minor bump | § 2, then §§ 3-5 |
| GitHub Actions cannot run the build | reference-build.md § "Local build and push". It first says when to stop, because a billing block also stops the merge. Then §§ 4-5 |

**Never leave the deployment pulling anonymously.** The `claude-telegram-ghcr` pull secret on the
ServiceAccount keeps pulls fast, so do not remove it. The image is about 742MB. GHCR throttles
anonymous downloads, which caused a 28-minute outage on 2026-07-19.

## 1. Normal path: scheduled build, Renovate PR, merge

1. The workflow runs Mon/Thu 23:00 UTC. It builds fork `main`, raises the patch version, and pushes
   the image and the `claude-telegram-v<VERSION>` git tag.
2. Renovate opens a homelab PR that updates all three image refs in `deployment.yaml`:

   ```bash
   gh pr list --repo AKhozya/homelab --state open --search 'claude-telegram-bot in:title'
   ```
3. Run the in-image checks (§ 3) on the PR's version.
4. The owner reviews and merges Renovate PRs (`renovate.json`). Merge one yourself only if the user
   asked for the release.
5. Watch the merge commit's run, then check the running bot (§ 5).

## 2. Build on demand

The workflow builds the fork's `main` on GitHub, so your local checkout does not affect it. If you
dispatch the workflow without a fork change, skip to "Then dispatch the workflow".

**Change the fork in a worktree of the latest `origin/main`.** Never run `git pull` in the main
checkout: other sessions share it. If you need the reason for the latest `main`, read
reference-build.md § "Why start from the latest fork main".

```bash
git -C /Users/akhozya/source-code/claude-telegram-bot fetch origin main
git -C /Users/akhozya/source-code/claude-telegram-bot worktree add \
  /Users/akhozya/source-code/claude-telegram-bot-<task> -b <task> origin/main
```

Make the change there. Then run the same steps as the fork's CI, in order. If they pass, push the
branch and merge it into the fork's `main` through a PR: `main` is protected and requires the checks
`test` and `gitleaks`.

```bash
cd /Users/akhozya/source-code/claude-telegram-bot-<task>
bun install --frozen-lockfile
bunx prettier --check .
bun run typecheck
bun build --compile src/index.ts --outfile "$(mktemp -d)/bot-ci-smoke"
bun test
```

If you change the Dockerfile or the host build command, read reference-build.md first, section "Why no compile step and why --frozen-lockfile".
That section says why the image has no compile step and why the host run uses `--frozen-lockfile`.

Then dispatch the workflow:

```bash
# Dispatch ONE of the two forms:
gh workflow run claude-telegram-build.yml --repo AKhozya/homelab                      # patch bump (empty input auto-increments)
gh workflow run claude-telegram-build.yml --repo AKhozya/homelab -f version=<VERSION> # explicit — the only way to bump minor
gh run list --repo AKhozya/homelab --limit 1 --json databaseId,workflowName   # grab the run id
gh run view <id> --repo AKhozya/homelab --json status,conclusion   # poll until completed/success
```

Auto-increment only ever moves patch, and the **Mon/Thu 23:00 UTC scheduled rebuild moves it too** —
check what the deployment pins right before choosing a version, not earlier in the session (a
scheduled build bumped 1.31.6→1.31.7 overnight mid-task on 2026-08-07 and a stale read made the
first tag-bump `sd` a silent no-op).

The workflow checks out fork main, builds, pushes the image **and** the `claude-telegram-v<VERSION>`
git tag — do not tag again. Confirm what it produced:

```bash
git -C /Users/akhozya/source-code/homelab ls-remote --tags origin 'claude-telegram-v1.*' | tail -3
```

If every job dies with `steps: 0`, Actions is blocked: read reference-build.md § "CI jobs with zero steps".

## 3. Check the image before the deploy

These checks need a Docker socket. Rancher Desktop provides it, and it is often NOT running: no
socket means every docker command dies `dial unix ... no such file or directory`:

```bash
[ -S ~/.rd/docker.sock ] || ~/.rd/bin/rdctl start --no-modal-dialogs   # ~30s to socket; engine needs a few more — wait for `docker info`
export DOCKER_HOST="unix://$HOME/.rd/docker.sock" PATH="$HOME/.rd/bin:$PATH"
```

Keep `--no-modal-dialogs`: on 2026-12-24 a plain `rdctl start` stayed in
`STARTING` and made no socket. If you started Rancher, run `~/.rd/bin/rdctl shutdown` after the checks. The
first pull after a cold VM boot can flake `i/o timeout`; retry once before diagnosing.

Pull the image, unless you built it here. **`--platform linux/amd64` is required**: the image ships
no arm64 manifest, so a bare pull fails on Apple silicon:

```bash
docker pull --platform linux/amd64 ghcr.io/akhozya/claude-telegram-bot:<VERSION>
```

If you need the reason a CI-built image needs these checks, read reference-build.md § "Why the CI-built image needs the in-image checks".

Then, in the image — **`--platform linux/amd64` on every `docker run` too**, not just the
pull: without it the daemon looks for an arm64 manifest and fails `no matching manifest for
linux/arm64/v8` (bit the 1.32.0 release):

```bash
docker run --rm --platform linux/amd64 --entrypoint sh ghcr.io/akhozya/claude-telegram-bot:<VERSION> -c \
  'cat node_modules/@anthropic-ai/claude-agent-sdk/package.json | grep version; \
   node_modules/@anthropic-ai/claude-agent-sdk-linux-x64-musl/claude --version'
docker run --rm --platform linux/amd64 --entrypoint sh ghcr.io/akhozya/claude-telegram-bot:<VERSION> -c 'bun test'
docker run --rm --platform linux/amd64 --entrypoint sh ghcr.io/akhozya/claude-telegram-bot:<VERSION> -c 'bun test src/security.test.ts'
docker run --rm --platform linux/amd64 --entrypoint sh ghcr.io/akhozya/claude-telegram-bot:<VERSION> -c \
  'TELEGRAM_BOT_TOKEN=x TELEGRAM_ALLOWED_USERS=1 bun -e "await import(\"/app/src/config.ts\")" 2>&1 | grep -i mcp'
```

- **agent-sdk 0.3.X and the vendored CLI 2.1.X move in lockstep** — a mismatch is a red flag.
- Expect **1 skipped** test in-image (zip fixture; the image has `unzip`, not `zip`).
- **An emulated `bun test` result is not evidence.** On Apple silicon, `docker run` of this image is
  QEMU emulation. Anything that spawns a process can be ~100x slower there, so the MCP stdio tests
  can lose their transport (`Not connected`) and Bun's 5s hook budget expires. Do not raise timeouts
  for them: that only turns tests that never ran into tests that ran and failed. The emulated run
  counts only for the SDK/CLI version pair and the MCP-config line, neither of which spawns anything.
  The in-cluster run in § 5 is the test gate.

  If an emulated test fails, read reference-build.md § "Emulated vs native test results".
- **The last command must print `Loaded 2 MCP servers from mcp-config.ts`.** `mcp-config.ts` is
  gitignored, so the Dockerfile copies `mcp-config.example.ts` in as the image default; if that
  breaks, the only symptom is one startup line reading `No mcp-config.ts found` and `ask_user` /
  `send_file` silently do not exist.
  If you need the history of this defect, read reference-build.md § "Why the MCP-config check exists".

## 4. Deploy by hand, if no Renovate PR carries the version

```bash
cd /Users/akhozya/source-code/homelab
git worktree add .claude/worktrees/bot-<VERSION> -b wt-bot-<VERSION>
```

Bump **all three** image refs in `apps/claude-telegram/deployment.yaml` (init containers share
the tag — `rg -c` should return 3 before and after). Then `/homelab-yaml-validate` and commit.
`git -C <repo>` targets the MAIN worktree; commits inside a release worktree need
`git -C <worktree-path>`. Merge the version-bump PR:

```bash
~/.agents/skills/_shared/merge-worktree.sh wt-bot-<VERSION> --teardown
```

| Exit | Then |
|---|---|
| 0 | continue |
| 3 | GitHub has merged the change, and Flux reads GitHub, not the local checkout. So continue, then fix what the message names |
| any other | follow the exit table in gitops-workflow step 3 |

The `OK:` line names the merge commit. After exit 3, read it with `gh pr view <n> --json mergeCommit -q .mergeCommit.oid`.

The workflow already pushed the git tag, so do not tag again. If you built the image on the Mac, tag
the merge commit now: reference-build.md § "Tag a local build".

Finish with `worktree-cleanup` — `--repo` takes a PATH, not a repo name
(`--repo homelab` exits 3 `not a git repo`).

## 5. Check the running bot

Watch the merge commit's run (gitops-workflow step 3c). If it is GREEN, `flux reconcile` and:

```bash
kubectl rollout status deploy/claude-telegram -n claude-telegram --timeout=480s
kubectl get pod -n claude-telegram -l app=claude-telegram --no-headers
kubectl logs -n claude-telegram -l app=claude-telegram -c claude-telegram --tail=15
```

Healthy log ends with `Bot started: @ClaudeSelfHostedBot` and the loopback trigger listening.

**Budget ~6-7 min for the rollout, and do not read a `rollout status` timeout as a failure.**
Read `kubectl logs -c chezmoi-init`
before intervening. If those logs stop advancing, treat it as stuck.
If you need the measured rollout timing, read reference-deploy.md § "Rollout timing".

**Run the test suite in the cluster**, which is real amd64 and takes seconds:

```bash
pod=$(kubectl get pod -n claude-telegram -l app=claude-telegram -o jsonpath='{.items[0].metadata.name}')
if kubectl exec -n claude-telegram "$pod" -c claude-telegram -- \
  sh -c 'set -o pipefail; cd /app && bun test 2>&1 | tail -6'; then echo "TESTS PASS"; else echo "TESTS FAIL"; false; fi
```

`pipefail` keeps the exit status of `bun test`. Without it, a failed run exits 0.

If you need to know whether the in-cluster run is safe, read reference-build.md § "In-cluster test run: safety and cost".

**Probe the live tool surface.** It spawns the CLI, so run it natively with an authenticated
environment, never emulated. The gate defaults to deny, so the model cannot call a tool the
CLI adds.

If you run the probe, first read reference-tool-surface.md, section "What the probe covers".
It says what the probe answers for and why the probe uses each option.
Name the pod you probe: if a rollout is in progress, `.items[0]` can select the outgoing pod.
Leave `options.tools` unset, and keep `settingSources` the same as in `session.ts`, or the
probe measures a surface the bot never sees.

```bash
cat > /tmp/tool-surface.ts <<'TS'
import { query } from "@anthropic-ai/claude-agent-sdk";
const manifest = require(process.env.SDK_MANIFEST!);
let seen = false;
for await (const e of query({
  prompt: "hi",
  options: {
    maxTurns: 1,
    strictMcpConfig: true,
    mcpServers: {},
    settingSources: ["user", "project"],
  } as any,
}) as any) {
  if (e.type === "system" && e.subtype === "init") {
    console.log("CLI " + manifest.version);
    console.log("SURFACE " + e.tools.filter((t: string) => !t.startsWith("mcp__")).sort().join(" "));
    seen = true;
    break;
  }
}
// Exit non-zero if no init event arrived, so a failed probe cannot read as a clean one.
process.exit(seen ? 0 : 1);
TS
```

In the pod:

```bash
# Quote the -o value: unquoted, the shell can expand `[0]` as a glob.
kubectl get pod -n claude-telegram -l app=claude-telegram \
  -o 'custom-columns=NAME:.metadata.name,IMAGE:.spec.containers[0].image,AGE:.metadata.creationTimestamp'
pod=<the pod you mean>
kubectl cp /tmp/tool-surface.ts claude-telegram/$pod:/tmp/tool-surface.ts -c claude-telegram
kubectl exec -n claude-telegram "$pod" -c claude-telegram -- \
  sh -c 'cd /app && SDK_MANIFEST=/app/node_modules/@anthropic-ai/claude-agent-sdk/manifest.json bun run /tmp/tool-surface.ts'
```

If you probe a Renovate SDK PR on a checkout before it deploys, read reference-tool-surface.md § "Probe a checkout".

Do not pipe either command into `tail`. The pipeline then reports `tail`'s status, so a failed
probe reports success. Diff the `SURFACE` line against the last run in reference-tool-surface.md, then classify each new
name in `ALLOWED_BUILTIN_TOOLS` or `DENIED_TOOLS` in `src/security.ts`.

If the new `SURFACE` line differs from the last run, read reference-tool-surface.md, section
"Past probe results". It lists past runs, the surfaces they printed, and the claims they refute.
Read a missing tool name as a property of the environment that produced it, never of the build.
Record where each probe ran: a surface without its environment answers nothing.
If you want the reason the surface needs a probe, read reference-tool-surface.md § "Why the surface needs a probe".

**Read the bot's own tool-gap warning after the rollout.** `session.ts` diffs
`ALLOWED_BUILTIN_TOOLS` against the init event and logs `Allowed tools not served by the CLI:`
once per distinct gap. Send the bot one message, then:

Read the whole log for the current container, not a recent window.

```bash
# `&&` so the search runs only if retrieval succeeds: a failed `kubectl logs` truncates the file,
# and an unguarded search then reports no gap. `grep -c` prints the count and exits 1 if that
# count is 0, which stops a `set -e` script.
kubectl logs -n claude-telegram "$pod" -c claude-telegram > /tmp/bot.log \
  && grep -c 'not served by the CLI' /tmp/bot.log
```

Before you act on the count, read reference-tool-surface.md, section "Tool-gap count: what it
means".
If the image predates commit `5f6a200`, a count of `0` does not prove the gap check passed:
that build has no warning to print.

## Model and effort

Set in `deployment.yaml`, not in the fork.

- **`ANTHROPIC_MODEL`** pins the model and overrides `~/.claude/settings.json` (verified against
  CLI 2.1.220). `CLAUDE_CODE_DEFAULT_MODEL` was **inert** — no consumer in the CLI, SDK or bot —
  and has been removed. Do not reintroduce it.
- **`CLAUDE_CODE_EFFORT_LEVEL`** pins effort.

**Effort and thinking are coupled — check both before changing either.** `effortLevel: "xhigh"`
with `thinking: {type:"disabled"}` is an API 400 (`output_config.effort 'xhigh' is not supported
when thinking is disabled on this model`); it took the bot down on 2026-07-28. `effortLevel` is a
*Settings* field, not an `Options` field, so the bot cannot correct it from `query()` — bot code
must stay compatible with whatever the deployment pins. session.ts now defaults to
`thinking: {type:"adaptive"}`, which is accepted at every effort level; `src/session.test.ts`
guards it. Raising effort here is safe as long as thinking is never `disabled`.
If you need the background or a valid model identifier, read reference-deploy.md § "Model and effort background" and § "Get a valid model identifier".

## Known drift

Dockerfile `ARG` pins (`KUBECTL_VERSION`, `FLUX_VERSION`) are **not** Renovate-managed and drift
from the cluster. Minor-matched is the accepted policy — check, mention, don't auto-bump.

## Cross-refs

`gitops-workflow` (commit + reconcile) · `homelab-yaml-validate` · `worktree-cleanup`
