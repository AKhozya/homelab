# GitHub Workflows

This folder holds four workflows. The ruleset requires two checks:

| Fact (2026-10-05) | Effect |
|---|---|
| The `main` ruleset requires a PR whose `gitleaks secret scan` and `ci-ok` checks succeed. It requires no approval | a PR merges only after both checks succeed |
| The ruleset has no bypass actor | nobody, the owner included, can push to `main` directly or merge a PR before its checks succeed |
| The ruleset allows merge commits only, and blocks force pushes and branch deletion | the rules bind everyone, including Renovate and any app token |
| A branch need not be up to date with `main` before it merges | the checks run on GitHub's test merge with `main` as it was then. If `main` moves after that, only the merge commit's own run on `main` checks the combined result |
| Flux applies `main` every few minutes | if the merge commit's run fails, that commit still deploys |

If an outside contributor opens a PR from a fork, GitHub runs its workflows only after the owner approves the run.

| Workflow | Runs on | Does |
|---|---|---|
| `validate.yaml` | push to `main`, pull requests to `main`, by hand | the checks below |
| `gitleaks.yaml` | push to `main`, pull requests to `main`, by hand; no path filter | secret scan |
| `flux-update.yaml` | Sunday 06:00 UTC, or by hand | opens a PR to update the Flux components |
| `claude-telegram-build.yml` | Monday and Thursday 23:00 UTC, or by hand | builds and pushes the Telegram bot image |

## validate.yaml

| Job | Checks | Script |
|---|---|---|
| `yamllint` | YAML syntax and style | `yamllint .` |
| `shellcheck` (shown as "shell lint") | shellcheck `-S warning`, actionlint and the ast-grep rules in `scripts/ci/ast-grep/`, on the shell sources in the table below; zizmor on `.github/`, as "zizmor" below says | inline; `scripts/ci/check-embedded-shell.sh` and `scripts/ci/check-workflow-security.sh`, each after its offline tests in `scripts/ci/tests/` |
| `node-script-tests` | offline tests for the node-maintenance scripts, the Cloudflare route sync and the Executor scripts | the `test-*.sh` scripts under `node-maintenance/**/tests/` (the `db_switchover` tests run if that role or `validate.yaml` changes, or if Git cannot compare the commits); `python3 -m unittest` in `infrastructure/configs/cloudflare/route-sync/tests/`; `node --test` on `lib.test.mjs` and `account-health.test.mjs` in `apps/executor/scripts/`. The phase 2 wiring tests run if their files or `validate.yaml` change, or if Git cannot compare the commits |
| `alert-rule-tests` | The `vmsingle`, `vmalert` and `vmagent` image tags match `VMUTILS_VERSION`. The vmalert-tool unit tests in `monitoring/tests/vmalert/` pass against every VMRule group in git | `scripts/ci/vm-version-check.sh`, `scripts/ci/vmalert-rule-tests.sh` |
| `sops-check` | If a Secret value is neither empty nor null, it must start with the SOPS marker. If a file has a credential name, it must hold the marker | `scripts/ci/check-sops-encrypted.sh`, after its offline tests in `scripts/ci/tests/`. The job also runs the offline tests of `scripts/ci/check-tunnel-hosts.sh`, which itself runs only as a pre-commit hook |
| `init-resources` | every init container sets resource limits | `scripts/ci/check-init-resources.sh` |
| `image-pin` | A tag needs a numeric `major.minor.patch`, with an optional `v` prefix and an optional suffix such as `-alpine`. Two-part tags pass only for `postgres` and `postgresql`. Workload image strings and image-volume references pass with `@sha256:`. In HelmRelease values, the script checks a map that has `imageTag`, or has `tag` and either sits under a key ending in `image` (case-insensitive) or has `repository`. If such a map or an operator CR `image` map supplies a valid `sha256` digest, the script skips the tag check | `scripts/ci/image-pin-audit.sh` |
| `manifest-conventions` | the six conventions in the gate table at the top of the script. The check reads the YAML files in git outside `agents/`. It renders `clusters/flux-system` with kustomize to read the Flux controllers' values. It does not see objects that a Helm chart renders | `scripts/ci/check-manifest-conventions.sh`, after its offline tests in `scripts/ci/tests/` |
| `kubeconform` | manifest schemas in all seven Kustomize roots, one after another; the end of the log names each root that failed. The script fetches both schema repositories with git and validates from disk. Before the roots, it checks that kubeconform rejects a wrong Deployment and a wrong Certificate, so a repository without the pinned Kubernetes version, or with another layout, fails the job. It still skips a single kind that has no schema | `scripts/ci/kubeconform-roots.sh`, after its offline tests in `scripts/ci/tests/` |
| `homelab-analysis-drift` | key numbers in `docs/HOMELAB_ANALYSIS.md` still match the repo; warn-only (`continue-on-error: true`) | inline |
| `helm-render` | every HelmRelease chart renders at its pinned version; kubeconform checks only the HelmRelease resource, not the chart's templates. If a release sets `disableSchemaValidation: true` for both install and upgrade, the render skips the chart's values schema, as Flux does. The check then applies the release's `postRenderers` with kustomize, as helm-controller does. It fails if a patch fails, or if a patch target matches no rendered object | `scripts/ci/helm-render-check.sh`, after its offline tests in `scripts/ci/tests/` |
| `ci-ok` | every job above except `homelab-analysis-drift` succeeded; the ruleset requires this check | inline |

| Shell source | shellcheck | ast-grep rules |
|---|---|---|
| `*.sh` and `*.bash` files in git | yes | yes, but `mapfile-hides-failure` skips `agents/` |
| workflow `run:` blocks | yes, through actionlint | no |
| in YAML outside `agents/`, `node-maintenance/ansible/` and `.github/workflows/`: `sh -c` and `bash -c` scripts in command/args lists, ConfigMap `.sh` and `.bash` keys, steps of composite actions under `.github/actions/` | yes | yes |
| ansible `shell:` tasks, extensionless scripts, objects a Helm chart renders | no | no |

The `env` block of `validate.yaml` (for gitleaks, of `gitleaks.yaml`) pins each tool that CI downloads from a GitHub release to a version and a SHA-256 digest. For each tool the table marks "version and digest", Renovate's regex manager reads the `*_SHA256` line directly below the `*_VERSION` line. Renovate PR #1682 (kubeconform v0.6.7 to v0.8.0) rewrote both lines, and CI passed with the new digest. If a digest is wrong, the install step fails.

A GitHub release asset can be replaced under the same tag, and its old digest then fails every run. On 2026-12-12 ast-grep re-tagged 0.51.4 and rebuilt its zip after Renovate PR #1760 had pinned the first one. So ast-grep comes from PyPI, which never lets a published file be replaced. Renovate also waits 3 days after a release before it proposes any pin under `.github/` or in `.pre-commit-config.yaml`. The VictoriaMetrics group waits 3 days too, because `VMUTILS_VERSION` in `validate.yaml` must move in the same PR as the images.

`validate.yaml` and `gitleaks.yaml` retry these downloads:

| Download | Retry |
|---|---|
| tools from GitHub releases | `curl --retry 5 --retry-all-errors`, with no new attempt after 2 minutes |
| Helm charts and schema repositories | `scripts/ci/retry.sh`: three attempts, 5 and 15 seconds apart. A chart that does not render, or an object that breaks its schema, fails at once |

| Tool | Pin | Renovate |
|---|---|---|
| yq, kubeconform, shellcheck | `YQ_VERSION`, `KUBECONFORM_VERSION`, `SHELLCHECK_VERSION` | version and digest, one PR per tool |
| actionlint | `ACTIONLINT_VERSION` and the `.pre-commit-config.yaml` hook | version and digest; one PR moves both pins |
| ast-grep | `.github/ci/ast-grep-requirements.txt`: the PyPI package `ast-grep-cli` with the hash of every file of that version, installed with `pip install --require-hashes` | the `pip_requirements` manager rewrites the version and the hashes, one PR per release; 23 releases in the 12 months to 2026-12-04 |
| zizmor | `.github/ci/zizmor-requirements.txt`: the PyPI package with the hash of every file of that version, installed with `pip install --require-hashes` | the `pip_requirements` manager updates the version and the hashes together |
| yamllint | the `pip install` line (no digest) and the `.pre-commit-config.yaml` hook | one PR moves both |
| vmalert-tool | `VMUTILS_VERSION` (the `vmutils-linux-amd64` archive) | version and digest, in one PR with the VictoriaMetrics images. Docker Hub and GitHub can publish a release at different times. If any image tag differs from `VMUTILS_VERSION`, `alert-rule-tests` fails |
| kustomize | `KUSTOMIZE_VERSION` | not tracked: it must match the kustomize API that kustomize-controller and helm-controller embed |

The pre-commit shellcheck hook runs the shellcheck that shellcheck-py bundles, which can be older than `SHELLCHECK_VERSION`. The actionlint hook runs whatever shellcheck it finds on `PATH`. The embedded-shell hook runs the shellcheck and ast-grep on `PATH`. So a warning that only the newer shellcheck reports can first appear in CI.

### zizmor

zizmor looks for security faults in the workflows and in the composite actions under `.github/actions/`, for example text from a PR title that reaches a script, or a token with more rights than the job needs. A finding of medium severity or higher fails the `shell lint` job. A new zizmor release can add rules, so its Renovate PR can fail on a workflow that did not change.

| Choice | Reason |
|---|---|
| `--offline` | a new advisory or a GitHub API fault would fail PRs that did not cause it. So zizmor does not report a pinned action that has a known vulnerability |
| `--min-severity medium` | the low findings only ask for `$/` instead of `./` in front of a local action |
| every checkout sets `persist-credentials: false`, except the homelab checkout in `claude-telegram-build.yml` | later steps then find no token in the git config. That workflow pushes a git tag, so it sets `true`, which zizmor accepts at this level |
| `# zizmor: ignore[github-env]` in the two composite actions | they add a constant path to `GITHUB_PATH` |

If a finding is a false alarm, put `# zizmor: ignore[<rule>]` on a line that it covers, with the reason in a comment above. A `#` line inside a `run: |` block belongs to the script, so zizmor does not read it: put the comment after `run: |`.

## gitleaks.yaml

The ruleset requires the check name `gitleaks secret scan`. If you rename the job, update the
ruleset in the same change. It scans the same events as `validate.yaml`;
pushes to other branches are scanned by neither.

## flux-update.yaml

Every Sunday it reads the `Flux Version:` line in `clusters/flux-system/gotk-components.yaml` and
the version of the Flux CLI that the `fluxcd/flux2/action` step installs. If they differ, it
regenerates the file with `flux install --export` and opens a pull request whose body links the
release notes. It opens the pull request with the repo secret `FLUX_UPDATE_TOKEN`, a fine-grained
PAT for this repo with Contents and Pull requests write. The job runs a Flux CLI that no digest
pins, so its `GITHUB_TOKEN` can only read. If the secret is absent, the run fails:

| Why not `GITHUB_TOKEN` | Effect |
|---|---|
| the repo setting that lets Actions create pull requests is off since 2026-09-28 | the API refuses the pull request |
| GitHub starts no workflows for a pull request opened with `GITHUB_TOKEN` | `validate.yaml` would not run on it |

## claude-telegram-build.yml

It checks out the bot's own repository (`AKhozya/claude-telegram-bot`), builds a `linux/amd64`
image, pushes it to `ghcr.io/akhozya/claude-telegram-bot` with the next patch version (or the
version given by hand), and pushes a matching `claude-telegram-v<version>` tag to this repo. If
that git tag or that image tag already exists, it stops before the build. The
cluster runs whatever tag `apps/claude-telegram/deployment.yaml` pins, so a new image goes live only
through a commit that bumps it.
