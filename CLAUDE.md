# CLAUDE.md — s3ntin3l8/.github

Central home for **reusable GitHub Actions workflows**, **repo blueprints**, and org
health files consumed by my other repositories. If you are an AI agent or contributor
editing this repo, read this first.

## ⚠️ Consumers pin `@main` — changes go live immediately

Every reusable workflow is referenced downstream as
`s3ntin3l8/.github/.github/workflows/<name>.yml@main`. **A change merged to `main`
here is live in every consumer's *next* CI run — there is no staging.** Therefore:

- **Stay backward compatible.** New inputs must have `default:` values; never rename or
  remove an input/secret a caller relies on; don't silently raise the permissions a
  reusable workflow requires (that breaks callers — see below).
- **Reusable workflows can't run standalone.** This repo's CI (`lint-workflows.yml`) runs
  actionlint, zizmor and `hermes-harness` (`scripts/test-hermes-review.sh`, which runs
  `hermes-review.yml`'s own steps against a fake `gh` and a fake Hermes; the same job also runs
  `scripts/test-docker-publish-merge.sh` for `docker-publish.yml`'s merge job and
  `scripts/test-actions-cache-prune.sh` for `actions-cache-prune.yml` and
  `scripts/test-rerun-unacquired-jobs.sh` for `rerun-unacquired-jobs.yml`); all three are
  required to merge. For any other workflow, and for a final check of Hermes changes, the
  real test is a consumer: point a throwaway branch in a consumer repo (e.g. `runway`)
  at your feature ref — `uses: s3ntin3l8/.github/.github/workflows/<x>.yml@<your-branch>` —
  open a PR, confirm its checks pass, then revert. Local YAML parsing and shell-snippet
  checks are necessary but **not** sufficient.

### Pinning policy

- **Consumers track `@main`.** Don't pin a consumer to a SHA or a tag: everything here has one
  owner, so a pin adds no trust boundary, only a bump PR per fix. The safety net is this repo's
  required checks (actionlint, zizmor, `hermes-harness`) plus a consumer canary for whatever
  the harness can't run.
- **SHA-pinned exception.** `.github/workflows/hermes.yml` (self-review, below) is bumped after
  every `hermes-review.yml` change. No consumer pins a caller any more:
  runway-ai-usage-tracker's `check_workflow_pins` gate accepts exactly `@main` for this
  repository (runway#1017) and keeps third-party actions on full SHAs.
- **Composite actions follow the same rule.** `s3ntin3l8/.github/.github/actions/*` (for example
  `dockerhub-login`) is referenced on `@main`, from consumers and from this repo's own reusable
  workflows alike. zizmor's `.github/zizmor.yml` allows a ref pin for the `s3ntin3l8/*` owner.
  A consumer that pins a reusable workflow to a SHA still gets the action at `main`: the pin
  covers the workflow file only, and the consumer's own pin gate cannot see inside it.
- **Third-party actions in this repo** stay pinned to a full SHA with a `# vX.Y.Z` comment, and
  Dependabot bumps them (weekly, 7-day cooldown, grouped). A merge is live everywhere, so
  check each major bump against how we use it first, and watch for a tool's own major
  hiding behind an action bump (cosign-installer v4 installs cosign v3, #153).
- **Caller file names.** A consumer's caller is named after the reusable workflow it calls, in
  `.github/workflows/`: `release-please.yml`, `ghcr-cleanup.yml`, `claude-code.yml`,
  `hermes.yml`, `codeql.yml`, `dependency-review.yml`, `actions-cache-prune.yml`; CI is `ci.yml` or `ci-cd.yml`. Mullion's
  **Run** button finds the release workflow by the exact name `release-please.yml`, and the
  caller must declare `workflow_dispatch:` (next to `push: branches: [main]`) or GitHub
  rejects the dispatch with a 422. Rename the file only, never its `name:` or job ids, so
  required check names stay the same.
  runway-ai-usage-tracker keeps its older file names (`cleanup-ghcr.yml`, `claude.yml`, ...),
  because renaming there means touching its pin gate.

## ⚠️ The caller-permissions contract (the #1 failure mode)

A called workflow's `GITHUB_TOKEN` permissions are **capped by the caller**, and most
repos default to a **read-only** token (`Settings → Actions → Workflow permissions`).
If a caller job does not declare a `permissions:` block, any reusable workflow that
needs write scopes makes the **entire run fail at startup with zero jobs** (not a
per-step error — the whole run is rejected at parse time). `secrets: inherit` forwards
secrets but does **not** grant permissions.

When you change what permissions a workflow needs, update the per-workflow
`permissions:` documentation in [README.md](README.md). Current requirements:

| Workflow | Required caller `permissions:` |
|----------|-------------------------------|
| `ci-python` / `ci-node` / `ci-go` / `ci-tauri` / `ci-mobile` / `file-length` | none beyond default `contents: read` |
| `docker-publish` | `contents: read`, `packages: write`, `id-token: write` |
| `codeql` | `actions: read`, `contents: read`, `security-events: write` |
| `release-please` | `contents: write`, `pull-requests: write` |
| `ghcr-cleanup` | `packages: write` |
| `actions-cache-prune` | `actions: write`, `pull-requests: read` |
| `dependency-review` | `contents: read` |
| `rerun-unacquired-jobs` | `actions: write`, `checks: read` |
| `verify-release-assets` | `contents: read`, `issues: write` |
| `claude-code` | `contents: read`, `pull-requests: write`, `issues: read`, `id-token: write`, `actions: read` |
| `hermes-review` | `contents: read` (all `gh` calls use the Hermes App token) |
| `visual-refresh` | `contents: write`, `pull-requests: write`, `actions: write` (self-approves its own bot-branch runs) |
| `visual-check` | `contents: read`, `pull-requests: write` (the optional `health` job: `contents: read`; with `pages: true` the caller also grants `contents: write`, `pages: write`, `id-token: write` for the `publish` and `deploy` jobs) |
| `visual-report-deploy` | `contents: read`, `pages: write`, `id-token: write` |

## Hermes reviews this repo's own PRs

`.github/workflows/hermes.yml` is a normal caller of `hermes-review.yml`, pinned to a
full SHA (not `@main`) so a PR editing the reusable workflow is reviewed by the merged
version. **After changing `hermes-review.yml`, bump that pin** (and add any new
`secrets:` it declares to the caller's explicit lists). The pin covers only the
workflow file: the prompts are read from `main` at run time, so a prompt edit is live
for every consumer on its next run. The on-demand `@s3ntin3l8-hermes Review`
comment only works once the caller is on `main`.

## Layout

- `.github/workflows/*.yml` — reusable workflows (`workflow_call`; `hermes.yml` and
  `repo-settings-audit.yml` are this repo's own callers/jobs, not reusable): `ci-python`,
  `ci-node`, `ci-go`, `ci-tauri`, `ci-mobile`, `file-length`, `docker-publish`, `codeql`, `release-please`,
  `ghcr-cleanup`, `actions-cache-prune`, `dependency-review`, `rerun-unacquired-jobs`,
  `verify-release-assets`, `claude-code`, `hermes-review`, `visual-check`,
  `visual-report-deploy`, `visual-refresh`.
- `blueprints/python/` — files to **copy into** a new project (Makefile,
  `pre-commit.yaml`, `pyproject.toml`, README template). These are parallel copies of
  what the **[`python-backend-template`](https://github.com/s3ntin3l8/python-backend-template)**
  repo ships — **keep the two in sync** when you edit either.
- `blueprints/node/` — files to **copy into** a new Node.js/TypeScript project
  (Makefile, `pre-commit.yaml`). Keep these in sync with
  **[`node-backend-template`](https://github.com/s3ntin3l8/node-backend-template)**.
- `blueprints/go/` — files to **copy into** a new Go project (Makefile,
  `pre-commit.yaml`). Keep these in sync with
  **[`go-http-template`](https://github.com/s3ntin3l8/go-http-template)**.
- `blueprints/tauri/` — files to **copy into** a new Tauri v2 project (Makefile,
  `pre-commit.yaml`). These are parallel copies of what the
  **[`tauri-app-template`](https://github.com/s3ntin3l8/tauri-app-template)** repo
  ships — **keep the two in sync** when you edit either, same convention as the
  Python blueprint/template pair.
- `blueprints/mobile/` — files to **copy into** a new Android/iOS/Go project (Makefile,
  `pre-commit.yaml`), the counterpart of
  **[`mobile-app-template`](https://github.com/s3ntin3l8/mobile-app-template)**. The
  blueprint also covers a Go module at the root and the gomobile build, which the
  template does not ship.
- `dependabot.yml`, `SECURITY.md`, `.github/PULL_REQUEST_TEMPLATE.md` — org defaults.

## Conventions

- **Conventional Commits** (this repo and its consumers use Release Please).
- **Graceful, layout-agnostic workflows.** `ci-python` installs from
  `requirements-dev.txt`, else editable-installs a `pyproject.toml`/`setup.py` project
  (`pip install -e ".[dev]"`), else `requirements.txt` — so it works whether deps live
  in requirements files or pyproject. Don't hardcode repo-specific assumptions (e.g.
  the package name — use the `coverage-source` input, default `app`).
  `ci-go` keeps itself layout-agnostic via a convention hook: it runs
  `.github/ci-prebuild.sh` if present (most commonly to stub `//go:embed` assets) —
  reviewable, version-controlled, no command string passed through inputs. It reads
  the Go version from `go.mod` by default (`go-version` is empty by default; setup-go
  gives `go-version` precedence over `go-version-file`, so leave it empty for go.mod
  to win).
- **Detect npm scripts by exact key** (`npm pkg get scripts.X`), never by grepping
  `npm run` output (it matched substrings and ran the `npm init` `exit 1` stub).
  `ci-node` supports an explicit `test-script` input (default `test`) so callers can
  opt into coverage by passing `test-script: 'test:coverage'`. When coverage is
  generated as an istanbul `json-summary` report (`coverage/coverage-summary.json` —
  vitest v8, jest, c8, …), it is uploaded to Codecov and an optional
  `coverage-fail-under` threshold can be enforced. Similarly, `typecheck-script`
  (default `''` = skip) lets callers opt into type checking between lint and test
  (e.g. `typecheck-script: 'typecheck'` for `npm run typecheck`), and `build-env`
  passes extra `KEY=VALUE` env lines into the build step (e.g.
  `NEXT_TELEMETRY_DISABLED=1`).
  For monorepos, `ci-node` also accepts `working-directory` (default `.`) and
  `cache-dependency-path` (default `package-lock.json`) inputs. The former
  applies to all `run:` steps via `defaults: run: working-directory`; the
  latter is passed to `actions/setup-node`. `hashFiles()` is workspace-root
  relative, so a `Probe coverage artifacts` step in the workflow does a
  shell-based file existence check (which naturally respects
  `working-directory`) and exposes the result as a step output that the
  Codecov-upload steps use for their `if:` condition. The Codecov
  `directory:` input is prefixed with `WD_PREFIX` so it stays
  workspace-root-relative regardless of the working directory.
- **Secrets scan and test isolation.** `ci-python` and `ci-node` both take
  `detect-secrets` (default `true`) and `detect-secrets-scope` (`all`|`changed`) so a
  repo with a Python and a Node job scans once. The `changed` scope writes its NUL-
  delimited file list to `$RUNNER_TEMP` (never a fixed `/tmp` path: a self-hosted runner
  can host two jobs) and must not fail open. `ci-python` runs pytest with a throwaway
  `HOME`/XDG root exposed as `TEST_ISOLATION_ROOT`; `test-parallel` (xdist) and
  `ci-node`'s `test-pool` (Vitest) are opt-in speedups. All documented in README.md.
- **Stamping the built commit into an image.** `docker-publish` passes `COMMIT_SHA=<the commit it
  checked out>` to every build (the tag's commit for a release) and sets the image's
  `org.opencontainers.image.revision` label to it; `COMMIT_DATE` (that commit's committer date, ISO 8601) is passed the same way for a build-date stamp. A Dockerfile that wants the commit declares
  `ARG COMMIT_SHA` in the stage that consumes it and maps it to the app's own name
  (`ENV APP_GIT_SHA=$COMMIT_SHA`). Callers never pass `${{ github.sha }}` as a build arg: it is the
  commit that triggered the *caller*, which differs on a manual dispatch or a rebuild of an older tag.
- **Action versions** are bumped by Dependabot (`.github/dependabot.yml`, the
  `github-actions` ecosystem) — don't hand-pin unless fixing a specific break. See
  [Pinning policy](#pinning-policy).

## Quick reference: minimal consumer

```yaml
jobs:
  test-python:
    uses: s3ntin3l8/.github/.github/workflows/ci-python.yml@main
    with:
      coverage-source: 'my_pkg'   # omit if your package is named 'app'
    secrets: inherit
  test-node:
    uses: s3ntin3l8/.github/.github/workflows/ci-node.yml@main
    with:
      node-version: '24'
      typecheck-script: 'typecheck'     # opt into type checking
      test-script: 'test:coverage'     # opt into coverage + Codecov upload
      coverage-fail-under: '80'         # optional: fail below 80%
    secrets: inherit
  build-docker:
    needs: [test-python]
    permissions:                  # REQUIRED — ci-python needs none, docker-publish does
      contents: read
      packages: write
      id-token: write
    uses: s3ntin3l8/.github/.github/workflows/docker-publish.yml@main
    with:
      image-name: 's3ntin3l8/${{ github.event.repository.name }}'
    secrets: inherit
```
