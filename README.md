# s3ntin3l8/.github

This repository contains centralized workflows, security policies, and repository templates for my projects.

## 🚀 Reusable Workflows

These building blocks allow any repository to implement a robust CI/CD pipeline with just a few lines of YAML.

> [!IMPORTANT]
> **Caller jobs must grant the permissions the reusable workflow needs.** A called
> workflow's permissions are *capped by the caller*, and most repos default to a
> read-only `GITHUB_TOKEN` (`Settings → Actions → Workflow permissions`). If the
> caller job does not declare a `permissions:` block, any reusable workflow that
> needs write scopes makes the **entire run fail at startup with zero jobs**. Grant
> the permissions listed below on each calling job (`secrets: inherit` does *not*
> grant permissions — it only forwards secrets).

### [CI-Python](.github/workflows/ci-python.yml)
ruff, mypy, pytest+coverage, Codecov (coverage **and** Test Analytics), pip-audit, detect-secrets.
- **Caller permissions:** none beyond the default `contents: read`.
- **Secrets:** `CODECOV_TOKEN` (optional) — pass via `secrets: inherit`. `DOCKERHUB_USERNAME`/`DOCKERHUB_TOKEN` (optional) authenticate Docker Hub pulls (e.g. testcontainers); without them pulls are anonymous and may hit the rate limit.
- **Inputs:** `python-version`, `coverage-fail-under`, **`coverage-source`** (set this if your package isn't named `app`).
  - **`run-tests`** (default `true`) — `false` skips pytest and the Codecov uploads. See [Skipping the tests of an untouched workspace](#skipping-the-tests-of-an-untouched-workspace).
  - **`test-parallel`** (default `''` = serial; e.g. `4`) — run pytest with that many `pytest-xdist` workers, using `--dist loadfile` so each test module stays in one worker. The caller must have `pytest-xdist` installed.
  - **`timeout-minutes`** (default `15`) — timeout of the whole `type-and-test` job. Raise it for a long suite, e.g. in a private repository, whose GitHub-hosted runners have fewer cores.
  - **`detect-secrets`** (default `true`) — set `false` when the caller already runs its own secrets gate over the same tree (e.g. a Node job in the same workflow).
  - **`detect-secrets-scope`** (default `all`) — `changed` scans only files that differ from the base commit (plus every file the *previous* baseline listed, so removing a baseline entry is still caught). It deepens the checkout fetch. Falls back to a whole-tree scan when no base commit is available.
- **Test isolation:** pytest runs with a throwaway `HOME`, `USERPROFILE`, `APPDATA`, `LOCALAPPDATA` and `XDG_*` under `$RUNNER_TEMP/test-isolation`, and `--basetemp` there, so a test that reads the environment cannot touch the runner's real files. That root is exported as **`TEST_ISOLATION_ROOT`**: a repo's `conftest` can use it to give each xdist worker its own config root (otherwise workers share one database file). This applies to every caller and is not opt-in; a suite that depends on files in the real `~` will not find them.
- **Expects:** dev tooling installable via `requirements-dev.txt`, **or** a `pyproject.toml`/`setup.py` (installed with `pip install -e ".[dev]"`).

### [CI-Node](.github/workflows/ci-node.yml)
Runs `lint` / `typecheck` (opt-in) / `test` npm scripts when present (the default `npm init` `exit 1` test stub is skipped), detect-secrets, then builds.
- **Caller permissions:** none beyond the default `contents: read`.
- **Secrets:** `CODECOV_TOKEN` (optional) — pass via `secrets: inherit`.
- **Detect-secrets:** opt-in on file presence, no caller YAML change needed — runs advisory-only the moment the repo has a `.secrets.baseline` at its root. Generate one with `detect-secrets scan > .secrets.baseline`. Set **`strict-checks`** to `true` once the baseline is verified clean (`detect-secrets scan --baseline .secrets.baseline` reports nothing new) to make it a hard gate.
- **Inputs:**
  - **`run-tests`** (default `true`) — `false` skips the test and coverage steps and the `shard-plan`, `test-shard` and `test-merge` jobs. See [Skipping the tests of an untouched workspace](#skipping-the-tests-of-an-untouched-workspace).
  - `node-version` (default `22`)
  - `working-directory` (default `.`) — directory containing `package.json`, relative to the repo root. All shell steps run there; the Codecov `directory:` is computed relative to the repo root.
  - `cache-dependency-path` (default `package-lock.json`) — path to the lockfile relative to the repo root, for npm cache keying. Override to `web/package-lock.json` for monorepos.
  - `build-script` (default `build`)
  - **`shard-build-script`** (default `''` = use `build-script`) — overrides `build-script` for the `test-shard` jobs **only**. Set it to `''` to skip the build step in every shard: a shard job runs its tests against the SOURCE tree, so a caller whose tests import `src/` directly pays for a full `npm run build` per shard for nothing. `lint-and-test` still builds once, so a broken build is still caught.
  - **`build-env`** (default `''`; extra env for the build step as `KEY=VALUE` lines, e.g. `NEXT_TELEMETRY_DISABLED=1`)
  - **`typecheck-script`** (default `''` = skip; set to `typecheck` to run type checking between lint and test)
  - **`format-check-script`** (default `''` = skip; set to `format:check` to check formatting)
  - **`test-script`** (default `test`; set to `test:coverage` to enable coverage upload and threshold enforcement)
  - **`coverage-fail-under`** (default `0` = disabled; set e.g. `80` to require ≥80% line coverage)
  - **`test-shards`** (default `1` = disabled; set e.g. `4` to split tests across a 4-way matrix via `vitest`/`jest` `--shard` syntax). `1` is a no-op — the single `lint-and-test` job runs exactly as before, so no existing caller is affected unless it opts in. Above `1`, tests move into a `test-shard` matrix (parallel with `lint-and-test`, so lint/typecheck/build no longer wait on tests) plus a `test-merge` job that combines every shard's coverage and enforces `coverage-fail-under` **once, over the union** — never per-shard. Requires the coverage reporter list to also include istanbul's `json` reporter (vitest: add `"json"` to `coverage.reporter`; jest: add `"json"` to `coverageReporters`) alongside `json-summary`, and a test script that accepts pass-through CLI args.
  - **`test-shard-matrix`** (default `''` = disabled) — the shard matrix as a JSON array of shard indices (e.g. `'[1,2,3,4]'`), consumed directly by the `test-shard` matrix. Unlike `test-shards`, this needs no `shard-plan` job to compute the array — GitHub cannot build a numeric range into a matrix, which is why the count-based input has to spend a whole runner job on `jq`. When set, it wins over `test-shards` and the `shard-plan` job is skipped; the shard COUNT is still taken from the matrix's own length, so `test-shards` only has to be `> 1` to enable the sharded path.
  - **`artifact-prefix`** (default `''`) — namespaces this caller's shard coverage artifacts: `coverage-shard<prefix>-<n>`, downloaded by `test-merge` as `coverage-shard<prefix>-*`. **Set it when one workflow run calls this reusable workflow more than once with sharding on.** Artifact names are scoped to the RUN, not to the caller, so two sharded callers both uploading `coverage-shard-1` collide — and `test-merge` then downloads the *other* caller's map, silently merging two workspaces' coverage into one report and enforcing the threshold against a number that means nothing. Give each sharded caller its own prefix (`'-backend'`, `'-frontend'`, ...). Empty keeps today's names exactly, which is right for the common case of a single sharded caller per run.
  - **`detect-secrets`** (default `true`) — set `false` when the caller already runs a secrets gate over the same tree (e.g. a Python job in the same workflow), so the repository is not scanned twice.
  - **`detect-secrets-scope`** (default `all`) — `changed` scans only files that differ from the base commit (plus every file the previous baseline listed). It deepens the checkout fetch and falls back to a whole-tree scan when no base commit is available.
  - **`test-pool`** (default `''` = Vitest's default) — Vitest worker pool, e.g. `vmThreads`, which reuses one jsdom environment per worker instead of building one per test file.
  - **`turbo-cache`** (default `true`) — cache `**/.turbo` under `working-directory` across runs (keyed by commit SHA, OS-scoped restore-key fallback). On by default: safe even for non-Turborepo callers (`actions/cache` no-ops on a missing path) and can't produce a stale/wrong result (Turbo's own hashing is content-based). Set `false` to opt out.
  - **`next-cache`** (default `true`) — cache `**/.next/cache` under `working-directory`, keyed by the lockfile + a hash of the JS/TS sources (restore-key fallbacks to the lockfile, then the OS) so `next build` starts warm. On by default for the same reason as `turbo-cache` (no-op without a `.next/cache`). Set `false` to opt out, e.g. if Turborepo already restores `.next`.
- **Expects:** a `package-lock.json` (uses `npm ci`). For coverage, a test setup that writes an istanbul `json-summary` report to `coverage/coverage-summary.json` (vitest v8, jest, c8, …).
- **Test Analytics (optional):** if the test runner emits JUnit XML (vitest `--reporter=junit --outputFile=./test-results/junit.xml`, or jest with jest-junit), it's uploaded to Codecov Test Analytics. On the sharded path the results are uploaded even when a shard failed (the coverage merge, threshold and upload are skipped then, and `test-merge` still fails).

### [CI-Go](.github/workflows/ci-go.yml)
gofmt, `go vet`, `go build`, tests via `gotestsum` (race + coverage + JUnit), Codecov coverage **and** Test Analytics upload, `govulncheck`.
- **Caller permissions:** none beyond the default `contents: read`.
- **Secrets:** `CODECOV_TOKEN` (optional) — pass via `secrets: inherit`.
- **Inputs:** `go-version` (default empty — override the version, e.g. `'1.23'`), `go-version-file` (default `go.mod` — derives the version when `go-version` is empty), `coverage-fail-under` (default `0` = disabled), `govulncheck-ignore` (default empty — comma-separated finding IDs, e.g. `'GO-2026-5932'`, to suppress; use only for individually reviewed findings with no available fix, and drop the ID once one exists), **`run-tests`** (default `true` — `false` skips the tests, the coverage threshold and the Codecov uploads; see [Skipping the tests of an untouched workspace](#skipping-the-tests-of-an-untouched-workspace)), `timeout-minutes` (default `15` — caps the whole job; keep any `go test -timeout` below it).
- **Pre-build hook:** if a `.github/ci-prebuild.sh` exists in the repo, it runs before build (e.g. to stub `//go:embed` assets). Keep that logic in the script — there is no command-string input.
- **Expects:** a `go.mod` at the repo root (or override `go-version-file`).

### Release pull requests
`ci-python`, `ci-node`, `ci-go`, `ci-tauri` and `visual-check` recognise a release-please pull request and skip what it does not need. Callers change nothing. Such a pull request only changes a version, a changelog and a lockfile, and the code in it was already tested by the push to the default branch.

| Workflow | Skipped on a release pull request |
|----------|-----------------------------------|
| `ci-python`, `ci-go` | the test, coverage and coverage upload steps |
| `ci-node` | the same steps, and the `shard-plan`, `test-shard` and `test-merge` jobs |
| `ci-tauri` | the test and coverage steps of `lint-and-test`; the `build` job still runs |
| `visual-check` | the whole check, including `publish`, `deploy` and `health` |

In the `ci-*` workflows, lint, format, typecheck, build, secret detection and vulnerability scans still run, and required checks still report.

**Merge a release only when the default branch's latest CI run is green**, because that run is what tested the code. The same goes for a commit added by hand to a release branch: its tests first run after the merge.

A release pull request is one that meets all four parts of this condition, so a person's pull request from a branch named `release-please--x` runs everything. To skip your own jobs on it too, negate the condition in their `if:`:

```yaml
if: >-
  ${{ !(github.event_name == 'pull_request' &&
  github.event.pull_request.user.login == 'github-actions[bot]' &&
  github.event.pull_request.head.repo.full_name == github.repository &&
  startsWith(github.head_ref, 'release-please--')) }}
```

Don't put it on a job that calls one of these workflows: see the next section for why.

### Skipping the tests of an untouched workspace

`ci-python`, `ci-node` and `ci-go` take **`run-tests`** (default `true`). The caller sets it from its own change detection. Don't put an `if:` for this on the calling job instead: the called jobs then never report, and a required check such as `test-node / test-merge` stays "Expected" and blocks the merge. A job or step that the reusable workflow skips itself satisfies a required check.

With `false`, only tests, coverage and coverage uploads are skipped. Lint, format, typecheck, build and security scans still run.

This example has a Python backend (`app/`, `tests/`) and a Node frontend (`web/`):

```yaml
jobs:
  changes:
    runs-on: ubuntu-latest
    outputs:
      backend: ${{ steps.diff.outputs.backend }}
      web: ${{ steps.diff.outputs.web }}
    steps:
      - uses: actions/checkout@3d3c42e5aac5ba805825da76410c181273ba90b1 # v7.0.1
        with:
          persist-credentials: false
          fetch-depth: 0
      - id: diff
        shell: bash   # sets pipefail
        env:
          BASE_SHA: ${{ github.event.pull_request.base.sha }}
        run: |
          backend=true
          web=true
          # Only a pull request is filtered. A push always runs everything.
          if [ "$GITHUB_EVENT_NAME" = "pull_request" ]; then
            files=$(git -c core.quotepath=false diff --name-only --no-renames "$BASE_SHA...HEAD")
            # Skip a workspace only if EVERY changed file belongs to the other one,
            # so a shared or unknown file runs both.
            grep -qv '^web/' <<< "$files" || backend=false
            grep -qvE '^(app|tests)/' <<< "$files" || web=false
          fi
          echo "backend=$backend" >> "$GITHUB_OUTPUT"
          echo "web=$web" >> "$GITHUB_OUTPUT"

  test-python:
    needs: changes
    if: ${{ !cancelled() }}   # run even when `changes` failed
    uses: s3ntin3l8/.github/.github/workflows/ci-python.yml@main
    with:
      run-tests: ${{ needs.changes.result != 'success' || needs.changes.outputs.backend != 'false' }}
    secrets: inherit

  test-node:
    needs: changes
    if: ${{ !cancelled() }}
    uses: s3ntin3l8/.github/.github/workflows/ci-node.yml@main
    with:
      working-directory: 'web'
      cache-dependency-path: 'web/package-lock.json'
      run-tests: ${{ needs.changes.result != 'success' || needs.changes.outputs.web != 'false' }}
    secrets: inherit
```

Rules:

- **A push to the default branch always runs everything.**
- **Shared files count for every workspace that uses them** (a schema, a lockfile, the CI files). If you list paths per workspace instead of excluding the other one, add the shared paths to each list.
- **A failed `changes` job must not lead to skipped tests that look green.** Keep `if: ${{ !cancelled() }}` on the callers and the `needs.changes.result != 'success' ||` part of `run-tests`, so a failure or a missing output runs the tests.
- A skipped run uploads no coverage for that workspace, so a Codecov status or report on that commit covers only what ran.

### [CI-Mobile](.github/workflows/ci-mobile.yml)
Native Android and iOS companion application CI with `gomobile` support. Runs JDK 21, `setup-gradle@v6`, Android SDK/NDK, Go module & build caching, Xcode `DerivedData` caching, and simulator-only iOS testing on PRs with full multi-slice builds on `main` merges.
- **Caller permissions:** none beyond the default `contents: read`.
- **Inputs:** `java-version` (default `'21'`), `android-ndk-version` (default `'25.1.8937393'`), `android-sdk-packages` (`sdkmanager` packages without the NDK; default covers platforms 35 and 37), `go-mod-dir` (default `'core'`), `xcode-version`, `ios-runner` (default `'macos-15'`; `xcode-version` must exist on that image), `ios-destination`, `ios-scheme`, `ios-project`, `ios-slices` (default `'auto'`: all slices on `main`, sim-only on PRs), `upload-aar` (default `false`), `run-android` / `run-ios` (default `true`; `false` skips that job, which still satisfies a required status check). `run-android: false` makes `upload-aar` a no-op, so keep it `true` in a caller whose downstream job downloads the AAR. With both `false` nothing is verified and the run still passes.
- **Expects:** `./scripts/build-mobile.sh` and native `android`/`ios` module layout.

### [CI-Tauri](.github/workflows/ci-tauri.yml)
`cargo fmt --check`, `cargo clippy`, `cargo test`, optional coverage via `cargo-llvm-cov` + Codecov, `cargo audit`, plus a separate 3-OS build-verification matrix (Tauri, unlike Go, cannot cross-compile a GUI app from one host — WebView2/WKWebView/webkit2gtk are genuinely per-platform).
- **Caller permissions:** none beyond the default `contents: read`.
- **Secrets:** `CODECOV_TOKEN` (optional) — pass via `secrets: inherit`.
- **No CodeQL scan here.** CodeQL supports Rust, but this workflow does not run it; call [CodeQL](#codeql) with `languages: rust` for semantic analysis. `cargo audit` (RustSec advisory scanning, built into `lint-and-test`) checks dependencies only and is not a substitute. It runs with `cargo-audit`'s own default severity policy (fails only on advisories classified `Vulnerability`, not `Warning`/unmaintained/unsound) rather than `--deny warnings` — a real Tauri v2 Linux build prints several Warning-level findings out of the box, deep in Tauri's own webkit2gtk bindings and outside a caller's control. GitHub's Dependabot alerts don't draw that same distinction, so a green `cargo audit` here doesn't mean zero Dependabot alerts.
- **Inputs:** `rust-version` (default `''` = latest stable), `working-directory` (default `src-tauri` — where `Cargo.toml` lives), `frontend-build` (default `true` — npm-builds a frontend before compiling Rust; required whenever `tauri::generate_context!()` embeds a real `frontendDist`, since that macro reads it at compile time), `node-version` (default `22`), `build-script` (default `build`), `clippy-args` (default `-- -D warnings`), **`coverage`** (default `false` — generates coverage via `cargo-llvm-cov` and uploads to Codecov; kept as its own switch, separate from the threshold below, since re-running the suite under instrumentation is a real extra cost unlike Go's free `-coverprofile`), `coverage-fail-under` (default `0` = report-only, no gate; only enforced when `coverage: true`), `matrix-os` (default `'["ubuntu-latest","windows-latest","macos-latest"]'` — narrow this if a caller only targets a subset of platforms), **`run-lint-and-test`** / **`run-build`** (both default `true` — set one `false` to skip that job; a skipped job still satisfies a required check. Call the workflow twice, once per runner class, e.g. a second call with `run-lint-and-test: false` and `matrix-os: '["macos-15"]'`, so slow-to-assign macOS runners don't hold up the Linux/Windows results; the first call must then also drop the macOS entry from its own `matrix-os`, or macOS is built twice. Setting both flags `false` is a green run that verifies nothing, and it also drops `cargo audit`, the workflow's only vulnerability gate).
- **Lockfile is enforced.** `clippy`, `test`, `cargo-llvm-cov` and the release build run with `--locked`, so a `Cargo.lock` that is out of sync with the manifests fails CI instead of being silently re-resolved. Callers must commit an up-to-date lockfile.
- **Expects:** a Tauri v2 project with `Cargo.toml` under `working-directory` and (unless `frontend-build: false`) a `package-lock.json` at the repo root (uses `npm ci`).
- **The `build` job is a compile-verification matrix, not a release-artifact build** — no bundling, no installers. That belongs in each caller's own hand-rolled release job (see `build-helper-exe`/`build-helper-pkg` in `mullion-session-manager`'s `release-please.yml` for the established shape), same split `ci-node`/`ci-go` already draw between PR-gate CI and release-time artifact building.

### [Docker-Publish](.github/workflows/docker-publish.yml)
Multi-arch builds (amd64/arm64), GHCR push, and Cosign signing.
- **What is built:** the commit that triggered the caller (`github.sha`), or `release-tag`, so a `sha-<commit>` tag holds that commit. A push run that finishes after a newer one leaves `edge` on the newer image.
- **Signing:** keyless cosign v3 (pinned to `v3.1.3`); the signature is stored as an OCI referrer of the image digest. Verify with `cosign verify <image>@<digest> --certificate-identity 'https://github.com/s3ntin3l8/.github/.github/workflows/docker-publish.yml@refs/heads/main' --certificate-oidc-issuer https://token.actions.githubusercontent.com`. Images signed before the move to v3 (#153) carry a `.sig` tag instead, which v3 still verifies. There is one signature per digest; a transient fault of GitHub's OIDC token endpoint, or a Rekor log-entry conflict, is retried (4 attempts), any other signing error fails at once.
- **Caller permissions (required):** `contents: read`, `packages: write`, `id-token: write`.
- **Secrets:** `REGISTRY_USERNAME`/`REGISTRY_TOKEN` (optional; falls back to `GITHUB_TOKEN`) — pass via `secrets: inherit`. `DOCKERHUB_USERNAME`/`DOCKERHUB_TOKEN` (optional) authenticate base-image pulls from Docker Hub; without them pulls are anonymous and may hit the rate limit (429). Use a read-only ("Public Repo Read-only") access token.
- **Inputs:** `image-name` (required), `push-edge`, `push-release`, `release-tag` (a component-prefixed release-please tag such as `app-v1.2.3` works: the prefix is stripped before the semver image tags are derived), `platforms`, `dockerfile`, `build-args`, `audit-command`, `cache-mode`, `release-channel` (default `stable`; `beta` publishes the prerelease tag and a moving `beta` tag instead of `latest`).
- **Layer cache (`cache-mode`, default `min`):** what a build stores in the Actions cache (`type=gha`, one scope per image and architecture). `min` keeps only the layers of the final image; `max` also keeps every intermediate stage, so a multi-stage build reuses more but takes much more of the repository's 10 GB cache allowance; `off` neither reads nor writes the cache. With `min`, a multi-stage build may re-run its earlier stages that `max` would have restored; set `cache-mode: max` for the previous behaviour. Entries already written by `max` age out, or are removed by [Actions-Cache-Prune](#actions-cache-prune).
- **Built commit:** the build always receives `COMMIT_SHA=<the commit it checked out>` (the tag's commit for a release build). Use that for a build stamp instead of `${{ github.sha }}`, which is the commit that triggered the *caller* and differs on a manual dispatch or a rebuild of an older tag. `COMMIT_DATE=<that commit's committer date, ISO 8601>` is passed the same way, for a build-date stamp (`github.event.head_commit.timestamp` is the trigger's, and null on a manual dispatch). Declare `ARG COMMIT_SHA` / `ARG COMMIT_DATE` where you consume them and map them to your app's own name inside the Dockerfile (e.g. `ENV APP_GIT_SHA=$COMMIT_SHA`); never pass `${{ github.sha }}` (or any SHA) as a `build-args` entry. The image's `org.opencontainers.image.revision` label is set to the same commit.
- **Audit gate (`audit-command`, optional):** a command that must pass before the release tags exist. The merge job assembles the manifest under a throwaway `audit-<run>-<attempt>` tag, runs the command (`bash -e -o pipefail`, 10-minute limit) from the checked-out source root with the candidate `<registry>/<image>@sha256:...` appended as its last argument (also `$IMAGE_REF`), then signs **that digest** and promotes it to the release tags, failing unless every tag resolves to it. A failing command creates no release tag and no signature, but the `audit-*` candidate tag has already been pushed and stays pullable (`docker-publish` never removes candidate tags; `ghcr-cleanup` prunes them once they are older than its `audit-retention`, 7 days by default, so run that on the package). `image-audit/` is kept as the `release-image-audit-<image-slug>` artifact (90 days) when present. Empty (the default) keeps the plain flow (create tags, then sign). The command is code from the repository being built, but it runs with more than a Dockerfile build gets: the job's registry login and `id-token: write`. Only pass a command you would trust with those. Example: `audit-command: python -m scripts.audit_release_image --output image-audit`.
- **Build-arg check:** each `build-args` key is checked against `dockerfile`. The build **fails** when the final stage references `$X` without its own `ARG X` (the value would be silently empty) and **warns** when `X` appears nowhere in the Dockerfile. An arg consumed only in a builder stage (baked into a bundle) is fine.

### [Verify-Release-Assets](.github/workflows/verify-release-assets.yml)
Fails the run and opens an issue when a release lacks expected files, and closes the issue once a later run finds them all.
- **Caller permissions (required):** `contents: read`, `issues: write`.
- **Inputs:** `tag`, `expected-assets` (newline list of file names or bash globs), `recovery-hint` (optional Markdown for the issue), `runner`.
- Call it after the publish job with `if: ${{ !cancelled() && ... }}`, so a failed or skipped upload is still checked.

### [Re-run-Unacquired-Jobs](.github/workflows/rerun-unacquired-jobs.yml)
Re-runs the failed jobs of a finished run when its only problem is that GitHub had no hosted runner free (mostly macOS): the job is cancelled without starting, annotated "The job was not acquired by Runner of type hosted even after multiple attempts". It waits for the new attempt and decides again, until the run succeeds or it gives up.
- **Caller permissions (required):** `actions: write` (to re-run), `checks: read` (to read the annotation).
- **Inputs:**
  - `run-id` (required): the run to look at.
  - `max-attempts` (default `6`): compared with the run's `run_attempt`, so manual re-runs count too.
  - `ignore-jobs` (default empty): newline list of bash globs of job names that fail only as a consequence, such as a check for missing release files. A job inside a reusable workflow is named `caller job / job`.
  - `skip-superseded` (default `false`): leave the run alone once a newer run of the same workflow, branch and event exists. Set it for CI on a branch such as `main`: a re-run of an older commit joins the same concurrency group and can push out the newer run waiting there. Leave it off for releases, where every run has its own files to publish.
  - `runner` (default `ubuntu-latest`).
- **Left alone (the job succeeds and logs why):** a job that really failed, a run a person cancelled, or a cancelled job without that annotation, even one matching `ignore-jobs`. Matrix legs cancelled by `fail-fast` count as cancelled, so set `fail-fast: false` on a matrix you want re-run.
- **Gives up with an error** naming `gh run rerun <run id> --failed` at `max-attempts`, shortly before its 350-minute timeout, or when the API keeps failing.

```yaml
name: Re-run unacquired jobs

on:
  workflow_run:
    workflows: ['Release Please']   # the `name:` of the workflow to watch
    types: [completed]

jobs:
  rerun:
    if: ${{ github.event.workflow_run.conclusion != 'success' }}
    permissions:
      actions: write
      checks: read
    uses: s3ntin3l8/.github/.github/workflows/rerun-unacquired-jobs.yml@main
    with:
      run-id: ${{ github.event.workflow_run.id }}
      ignore-jobs: |
        verify-assets*
```

### [CodeQL](.github/workflows/codeql.yml)
Advanced semantic security scanning. Code scanning is free on public repos; private repos need GitHub Advanced Security.
- **Caller permissions (required):** `actions: read`, `contents: read`, `security-events: write`.
- **Inputs:** `languages` — comma-separated (`"python, javascript-typescript"`), a JSON array, or the legacy pre-quoted form. `queries` — query suites, default `security-extended,security-and-quality`. `config-file` — path to a [CodeQL configuration file](https://docs.github.com/en/code-security/reference/code-scanning/workflow-configuration-options#custom-configuration-files) in your repository (default empty, no file).
- **Leaving files out (`config-file`):** `paths-ignore` can only be set in a configuration file. It shortens the analysis, but **alerts in the ignored files are no longer reported** (existing ones are closed by the next analysis of the default branch). It works for languages analyzed without a build (JavaScript/TypeScript, Python, Ruby, Actions, Rust), not for those this workflow autobuilds (Go, C/C++, C#, Java/Kotlin, Swift). The `queries` input, which has a default, replaces any `queries` list in the file; to use the file's list instead, also pass `queries: ''`. The file's `paths-ignore` applies either way. For example, to skip tests:

```yaml
# .github/codeql/codeql-config.yml
paths-ignore:
  - '**/*.test.ts'
  - '**/*.spec.ts'
  - '**/__tests__'
  - 'tests'
```

```yaml
jobs:
  codeql:
    permissions:
      actions: read
      contents: read
      security-events: write
    uses: s3ntin3l8/.github/.github/workflows/codeql.yml@main
    with:
      languages: javascript-typescript
      config-file: ./.github/codeql/codeql-config.yml
```

- **Concurrency:** built in, no caller change needed. A new push to a pull request cancels the running analysis of the same pull request (per `languages` value); push and scheduled runs are never cancelled. A caller that adds its own `concurrency` block must not use the same group name (`codeql-<repo>-<languages>-<pr number or run id>`), or the called run would cancel its own caller.

### [Release-Please](.github/workflows/release-please.yml)
Automated versioning and changelogs.
- **Caller permissions (required):** `contents: write`, `pull-requests: write`.
- **Expects:** `release-please-config.json` and `.release-please-manifest.json` in the repo root.
- **Manual runs:** give the caller `workflow_dispatch:` (Mullion's Run button needs it). The job only runs on the repo's default branch (a dispatch from another ref is a no-op), and runs are serialized per repository, so a manual run waits behind a push-triggered one instead of racing it (one run can wait; a newer pending run replaces an older one).
- **Optional secrets `RELEASE_APP_ID` / `RELEASE_APP_PRIVATE_KEY`** (opt-in, pass via `secrets: inherit`): a dedicated GitHub App (Contents, Pull requests, Workflows: read & write) that creates the GitHub Release + tag. Without it, `GITHUB_TOKEN` can only tag the default branch's HEAD, so one failed release-PR-merge run wedges every later run on a 403 until an operator runs `gh release create` by hand. With it, the release runs as the App while the release PR is still opened by `github-actions[bot]` (so Hermes auto-review and PR CI are unaffected). Note an App-created release fires `on: release` / `on: push: tags`, which a `GITHUB_TOKEN` one does not. No change to the caller `permissions:` above.

### [File-Length](.github/workflows/file-length.yml)
A per-file code-line ceiling with a ratchet baseline ([s3ntin3l8/filelength](https://github.com/s3ntin3l8/filelength)): every file stays at or under the limit (default 1200 code lines), files already over it are recorded in a baseline and may only shrink, and on a pull request `-base` also refuses a baseline entry that was added or raised against the base branch.
- **Caller permissions (required):** `contents: read`.
- **Inputs:** `strict` (default `false`; passes `-strict` on pull requests so a missing base ref or a base without a baseline fails instead of passing quietly; needs `version` >= `v0.3.0` and stays off for the PR that first adopts the guard). `version` (default `v0.4.0`; the filelength release to run: the binary is downloaded from that release and checked against its `checksums.txt`). Pin it in the caller and bump it on purpose. `runner` (default `ubuntu-latest`; a self-hosted label only in private repos, Linux amd64 with `gh`).
- **Expects:** a baseline file in the repo (create it once with `filelength -init`), plus an optional `.filelength.json` for the limit, baseline path and excludes. Run it from a `pull_request` and a `push` to the default branch.
- **Local hook:** `repo: https://github.com/s3ntin3l8/filelength`, `rev: v0.4.0`, `hooks: [{id: filelength}]` (pre-commit builds the tool; no Go setup needed).

```yaml
jobs:
  file-length:
    permissions:
      contents: read
    uses: s3ntin3l8/.github/.github/workflows/file-length.yml@main
    with:
      version: v0.4.0
```

### [Cleanup-GHCR](.github/workflows/ghcr-cleanup.yml)
Prunes a GHCR package on a schedule: dangling untagged versions, `sha-*` build tags beyond the newest N, old `audit-<run>-<attempt>` candidate tags (left behind by `docker-publish`'s `audit-command` flow; a promoted image only loses the tag, a superseded or failed-audit image goes with it).
- **Caller permissions (required):** `packages: write`.
- **Inputs:** `package-name` (required), `package-type`, `dry-run` (default `false`: log what would be deleted), `keep-n-sha-tagged` (default `10`), `audit-retention` (default `7 days`), `min-versions-to-keep` (accepted, ignored).

### [Actions-Cache-Prune](.github/workflows/actions-cache-prune.yml)
Keeps a repository under the 10 GB Actions-cache limit, past which GitHub evicts least-recently-used entries, the ones you wanted included. It deletes caches of **closed pull requests**, caches **not accessed for `max-age-days`**, and, for the prefixes you list, all but the most recently used few. It logs each deletion with its reason, and the cache usage before and after (GitHub refreshes that figure every few minutes, so the "after" value lags; the summary line also gives the bytes freed).
- **Caller permissions (required):** `actions: write`, `pull-requests: read`.
- **Inputs:** `max-age-days` (default `7`; `0` turns the age rule off. GitHub itself removes entries unused for 7 days, so use a smaller value to make this rule bite), `prune-prefixes` (newline list of key prefixes, default none), `keep` (default `3`), `dry-run` (default `false`: log what would be deleted), `runner`.
- **`prune-prefixes`:** a prefix is matched literally against the start of the key. `keep` counts per prefix **and ref**, so entries of an open pull request never push out the default branch's, and "newest" means last accessed, not created. Use narrow prefixes (`setup-go-`, not `setup-`, which would rank Go, Python and Node setup caches together; `visual-kit-base-`, not `visual-kit-`, which could delete the `visual-kit-tip-*` record that [visual-check](#visual-check)'s drift check reads). Do not list `buildkit-blob` with a small `keep`: those are the individual layers of the Docker build cache, and keeping three of them discards the cache.

Adopt it with one caller, `.github/workflows/actions-cache-prune.yml`, that sweeps weekly and when a pull request closes:

```yaml
name: Actions cache prune
on:
  schedule:
    - cron: '17 3 * * 1'
  pull_request:
    types: [closed]
  workflow_dispatch:
    inputs:
      dry-run:
        type: boolean
        default: true

jobs:
  prune:
    # A fork's or Dependabot's closed-PR run may get a read-only token; the weekly run covers it.
    if: github.event_name != 'pull_request' || (github.event.pull_request.head.repo.full_name == github.repository && github.actor != 'dependabot[bot]')
    permissions:
      actions: write
      pull-requests: read
    uses: s3ntin3l8/.github/.github/workflows/actions-cache-prune.yml@main
    with:
      prune-prefixes: |
        visual-kit-base-
      keep: 3
      dry-run: ${{ inputs.dry-run || false }}
```

Run it once by hand with `dry-run` ticked when adopting it.

### [Dependency Review](.github/workflows/dependency-review.yml)
Checks for vulnerable dependencies and license policy violations in PRs.
- **Caller permissions:** `contents: read`.
- **Inputs:** none.

### [Visual-Check](.github/workflows/visual-check.yml)
Renders a repo's touched routes on the merge base and on the PR in the pinned [visual-kit](https://github.com/s3ntin3l8/visual-kit) image, diffs them (pixels, axe, console errors, overflow, unnamed controls), uploads the report and keeps one sticky PR comment up to date (one run per PR at a time, a newer push cancels the older run). Advisory: it reports, it does not gate. The repo provides `make visual-check` (see visual-kit's `CONTRACT.md`).
- **Progress:** the sticky comment says a check is running (for which commit, since when, with the run link) before anything slow starts; an earlier report stays below that line, marked as the previous push's, until the new one replaces it.
- **Caller permissions:** `contents: read`, `pull-requests: write` (without them the run fails at startup with zero jobs); with `pages: true` the calling job also needs `contents: write`, `pages: write` and `id-token: write` (see **Report pages**). A caller that never runs on `pull_request` cannot avoid the write scope either: permissions are validated for the whole called workflow, even for steps that are skipped.
- **Inputs:** `target` (default `visual-check`), `routes` (default empty = every scene tagged `check`), `report-path` (default `visual/.out/check/report`), `python-version` / `node-version` (default empty = not installed; `actions/setup-python` / `actions/setup-node` run before the setup hook), `blocking` (default `false`: advisory, the job never turns the caller's check red; `true` lets a failure fail it), `health-gate` (default `false`; see below), `repeat` (default `1`; see **Determinism self-check**), `base-cache` (default `true`; see below), `narrow-prs` (default `false`) and `smoke-routes` (default empty; see **Narrowed PR checks**), `timeout-minutes` (default `30`), `retention-days` (default `14`).
- **What a pull request is compared against:** its **fork point**, `git merge-base <PR head> origin/<base>`. The job checks out the PR's head, not GitHub's merge commit, whose merge base is always the base branch's tip and therefore often not rendered yet (that commit's own `push` run is still going). The fork point is older, so its render is normally cached, and it does not move when the base branch does. (Once the base branch is merged into the PR, the merge base is the last base commit merged in, which may not be rendered yet.) The comment names it. Commits that reached the base branch after it are not part of the PR's diff; `drift-check` judges them on the default branch after the merge. The run also uses the head's own copy of the Makefile, the demo, `visual/` and `.github/visual-setup.sh`, so a branch older than a change to those rebases to pick it up.
- **Health gate:** with `health-gate: true` (needs visual-kit 0.3.0+) the run passes `HEALTH_GATE=1` to the target and a second job, `health`, reads `summary.json`'s verdict and goes red when the PR adds a console error or a serious/critical axe node. It shows as `<caller job> / health`, needs no extra token permission and is never required from here; pixel results stay advisory. A missing report (the pull request's own app does not start, say; the error points to the `visual-check` job) or a kit without the verdict fails it, since a gate that passes without data is worse than none. A report without a comparison (below) passes with "Not compared: the merge base does not start, so no finding can count as new".
- **A merge base that does not start:** a visual-kit with this mode renders the working tree alone, exits 0 and writes `base.available: false` to `summary.json`, so a pull request that repairs a broken default branch can pass. The sticky comment says there was no comparison, shows the report, leaves out the comparison with `visual-expect` and records no changed scene, so the drift check after the merge does not take any scene as shown. What `health` and `drift` do with such a report is described under **Health gate** and **Drift check**. A report without the `base` field (an older visual-kit) had a comparison.
- **Determinism self-check:** `repeat: <n>` (a whole number from 1 to 99, needs visual-kit 0.4.0+) passes `REPEAT=<n>` to the target above 1, which captures the head `n` times. When two captures of the same tree differ, the check step fails (also next to a health verdict; `blocking` decides as usual whether your check turns red), the job summary lists up to 20 differing files under **Not deterministic**, and their reports are uploaded as the artifact `visual-check-determinism`. It costs `n - 1` extra captures of the head, so `timeout-minutes` may have to go up. With `narrow-prs` only the narrowed scenes are repeated. For pull requests only, pass `repeat: ${{ github.event_name == 'pull_request' && 2 || 1 }}`. On a `drift-check` push, captures that disagree mean the commit's render is not filed (and if the parent's render was not cached either, the `drift` job goes red). The sticky comment does not mention it.
- **Removed:** the `baselines-hint` input (and the `/update-baselines` workflow, `visual-baselines.yml`) are gone, since no repo commits visual-kit baselines any more (#201). A caller that still passes `baselines-hint` fails at startup with "Invalid input, baselines-hint is not defined in the referenced workflow": drop the line, and delete a caller of `visual-baselines.yml`.
- **Base cache:** with `base-cache: true` the merge base's render is kept in the Actions cache, keyed on the merge-base commit (the one visual-kit renders: `git merge-base HEAD origin/<base>`) and the blob ids of what the base is rendered with from the PR's checkout (`visual/scenes.json`, `hooks.mjs`, `host-hooks.sh`, `Dockerfile`, and `scenes.json`'s `baseHarness` and `cacheKeyFiles`); visual-kit's own key (image, config, hooks, harness) is checked on top, so a stale entry is never reused. A pull request then renders only its own side, which halves the run. A pull request that changes a `cacheKeyFiles` path (a lockfile) has two keys: the base's **own**, which counts those paths with their content in the base commit (so it finds the render a push run filed for that commit; a path that `baseHarness` also covers still counts with the PR's content), and the **working-tree** key, which counts them with the PR's. Both are restored. After the check the base is saved under the own key only when visual-kit reports that it rendered it with its own dependencies (`base-deps` in the parent folder of `report-path` says `own`, see `baseDepsSetup` in its `CONTRACT.md`), else under the working-tree key, which is what an older visual-kit or a repository without `baseDepsSetup` gets. Without such a change both keys are the same. Nothing is saved after a failed check, an exact hit, a narrowed check (by `narrow-prs` or the `routes` input), a drift run that restored the parent only, or a merge base that does not start or renders no shot (every shot is `new`). To have the base ready before the first PR needs it, also call the workflow on `push` to the default branch, **without a `paths:` filter** (the cache is per commit, and a PR's merge base can be any `main` commit) and without `cancel-in-progress` for pushes. The workflow's own concurrency puts all pushes to one branch in one group: a running check always finishes, the others wait, and one that a newer commit has overtaken by the time its turn comes ends green without rendering (the `newest` job says so in the run's summary), so merges in a row do not each take a full render and none shows as `cancelled` (up to GitHub's limit of 100 waiting runs, past which it cancels new ones). A re-run gets a group of its own and always renders. A PR whose base commit was skipped renders it itself. "Overtaken" means that the commit is no longer the branch's tip, whether or not the newer one started a run, which is one more reason against a `paths:` filter: with one, the newest commit that matches could be skipped for one that does not. A push run posts no comment. Only the base is cached, never a PR's own render (it changes with every push). A PR whose base has no cached render yet renders it and caches it for its own later pushes (except a narrowed check, see below); caches written by a pull request are only readable by that pull request.
- **Narrowed PR checks:** with `narrow-prs: true` a pull request renders only the scenes its `<!-- visual-expect: ... -->` names (read exactly as for the comment: the first marker in the PR body, else the first one in the issues the PR closes) plus `smoke-routes`, comma-separated scene names or paths of the pages that should always be rendered, plus the scenes whose source files it changes according to the optional `visual/covers.json` (below). It passes them as `ROUTES` to the target, marker scenes first. When one of those scenes is `serial: true`, every `serial` check scene before it in `scenes.json` is rendered too: visual-kit runs serial scenes one at a time in file order, and a later one may read what an earlier one wrote. **Every scene is rendered** instead when:
  - there is no marker, it names nothing, or an issue the PR closes could not be read;
  - a name in it is not a scene the check renders (`visual/scenes.json`: the `check` tag, not `stills: false`), so a typo or a new, mistyped scene never renders less;
  - the PR changes the render harness (`visual/scenes.json`, `hooks.mjs`, `host-hooks.sh`, `Dockerfile`, or a `baseHarness` / `cacheKeyFiles` path), with the one exception of added and edited scenes below;
  - `visual/covers.json` is there but is not a JSON object of scene names with lists of strings;
  - `none` is expected, `smoke-routes` selects no scene and `visual/covers.json` adds none (`none` otherwise renders those alone);
  - the PR comes from a fork (the drift check does not judge those), or the fork point cannot be compared.

  **Added scenes** and edited ones: when `visual/scenes.json` is the only harness path the PR changes, and all it does to the check scenes is add or edit some, the check stays narrowed and those scenes are rendered too, whether or not the marker names them (there still has to be a marker). It is judged on the parsed JSON, so formatting does not matter. An edited scene has the same name, is a check scene before and after, and has the same `serial` value; any other key may differ. A new or edited `serial` scene also brings the existing check scenes after it that it could change: with `workers` above 1 the `serial` ones, otherwise every one (with one worker scenes render in file order). A scene that is not a check scene, before and after, may be added, edited, moved or removed without changing the selection. Every scene is rendered when a check scene was removed, renamed or reordered, a scene became or stopped being a check scene or changed its `serial` value, a top-level key changed, a name is used twice, or either file is missing or unreadable. visual-kit renders both sides with the PR's `scenes.json`, so a new or edited scene is compared with its render on the fork point's app: `same` when the two look alike, `new` when the fork point cannot render it (and `changed` scenes the marker does not name are listed as not expected, as usual). Such a PR misses the default branch's cached base, whose key includes `scenes.json`, so it renders the base itself, for its routes only.

  A `smoke-routes` entry that matches no check scene is ignored with a warning. An explicit `routes` input turns narrowing off, and pushes always render everything. The log and the job summary say what was decided and why, and the sticky comment says the check was narrowed and lists the scenes rendered. **Use it with `drift-check: true`** and a `push` caller: that is what catches a change to a scene the PR did not render (after the merge, and only when it can judge it: see `drift-on-miss`). Without `drift-check` the comment says the other scenes are not checked. The health gate, the Pages gallery and `shots.html` likewise cover only what was rendered. The marker is read when the check starts, so push again after editing it. With visual-kit 0.8.0+ a narrowed check takes its base from a cached full render of the fork point (`reusing the cached base`); it only restores the Actions cache and saves nothing, so on a miss it captures the base for its routes on each push. A full render ran every scene while the narrowed head runs only some, so a scene that reads what another one wrote without being marked `serial` can show a change that is not the PR's (mark it `serial`, visual-kit's `CONTRACT.md`).
- **Source files of a scene (`visual/covers.json`):** optional, used by `narrow-prs` only. It maps a check scene's name to path patterns, relative to the repository root:

  ```json
  {
    "settings-task-master": ["frontend/src/settings/sections/TaskMasterSection.tsx"],
    "project-allowed-hosts": ["frontend/src/CreateProjectModal*.tsx"]
  }
  ```

  A scene is rendered too when a file the PR changes since its fork point matches one of its patterns. git does the matching (`:(glob)` pathspecs): `*` stays within one directory, `**/` and `/**` span directories, and a deleted or renamed file counts with its old path. A scene added this way is not an expected one: if it changes and the marker does not name it, the comment lists it under **changed but not expected**. The narrowed line of the comment says when scenes were added for changed files. An unknown scene name, or a pattern that is empty, absolute or contains `..`, is ignored with a warning. The file is not part of the render harness, so changing it neither renders every scene nor misses the base cache.
- **Visual expectations:** when the PR body, or else an issue the PR closes (the spec, which is where a Task Master worker's expectations come from: it cannot edit the PR body), holds `<!-- visual-expect: scene-a, scene-b -->` (scene names from `scenes.json`, or `none`), the comment adds what changed against it: changed as expected, **changed but not expected**, **expected but unchanged**, and expected names that are not a scene in this check. The body is read when the report is posted, so it can be written while the check runs. Without the marker the comment is as before. Reading the issues needs no extra permission in a public repository; in a private one the job's token cannot read them (no `issues` scope), and the comment says which it could not read instead of skipping silently. Names are matched against `^[A-Za-z0-9._/-]+$` and nothing else from the body is used.
- **Drift check:** with `drift-check: true` (off by default until the callers pin visual-kit 0.6.0+; needs `base-cache`) a push to the default branch is checked against the last rendered commit instead of itself: the newest one a drift run filed a render for (recorded in a small `visual-kit-tip-<run id>-<attempt>` cache entry), so a push whose run was skipped for a newer one is still covered. Without a usable record (none yet, or not an ancestor: a force push, a re-run of an older commit) it is the push's parent commit (`before`, so a multi-commit push is judged as a whole). The run restores that commit's cached render as the base, renders only the pushed commit, and saves that render (visual-kit's `CACHE_HEAD`) for the next push and for pull requests branching from it. "Parent" below means the commit compared with. A commit that changes what the render is keyed on (`visual/scenes.json`, `hooks.mjs`, `host-hooks.sh`, `Dockerfile`, a `baseHarness` path or a `cacheKeyFiles` file such as a lockfile) always judges drift, rendering both sides on a miss (a `Dockerfile` change is still only reported, see below). A change to the harness paths can never hit the parent's entry; one to `cacheKeyFiles` alone reuses the parent's render when it was filed and visual-kit renders a base with its own dependencies (`baseDepsSetup`). When the parent's render is missing for any other reason (its own run is still going, failed a scene, or was evicted), the push renders its own commit alone (`BASE=HEAD`, which visual-kit renders once), saves it, and **does not check drift**: the job summary and `summary.md` say so, and the `drift` job stays green with a "Drift not checked" warning (the health gate, if on, has nothing to compare with either). If that run could not file its own render either (a dirty tree, say), the next push could not compare with it, so the `drift` job goes red instead. A compared commit that does not start (`base.available: false`) is treated the same way: no verdict, a "Drift not checked: the compared commit does not start" warning when this commit's render was filed, a red `drift` job when it was not. Set the `drift-on-miss` input (default `false`) to `true` to render both sides and judge drift instead, at about twice the time. Every PR merged in the first-parent commits since the compared one is looked up. A changed scene is drift when none of them showed it in its own visual check (the sticky comment records the scenes each check saw change, `<!-- visual-kit:changed: ... -->`) or declared it in its `visual-expect`. Typical causes: two PRs that interact, merged without either being re-checked against the other, or a change that never went through a check (a direct push, a path outside the caller's filter). Drift comments on the newest of those PRs, listing the others (one comment, updated by later pushes), and turns a separate `drift` job (`<caller job> / drift`) red on that commit; so does a commit nobody could judge (no report). A PR from a fork, or one checked before checks recorded what they saw, anywhere in that range, is named in the job summary and the push is not judged. If GitHub fails to answer which PR a commit came from, the push gets no verdict and the `drift` job goes red. A commit that changes `visual/Dockerfile` (a renderer bump) is reported in the job summary, not judged. With visual-kit 0.7+ the drift comment also shows, per drifted scene (up to five), the element that changed and its text diff.
- **Report pages:** with `pages: true` a separate `publish` job puts each report on the repository's GitHub Pages site (`https://<owner>.github.io/<repo>/pr-<n>/`, and `main/` for the default branch's latest push) and adds a "Changed shots" table to the sticky comment: a link to the full report, a link to all shots, and small base / head / diff images of up to ten changed shots, each naming the element that changed (visual-kit 0.7+). Next to the report, each slot gets `shots.html`: every shot of the head render grouped by scene, so `main/shots.html` always shows how the app looks now. The site is one parentless commit that every publish rewrites, so it never grows a history. It drops the reports of pull requests closed more than 30 days ago (the action's `keep-closed-days`), and earlier, those closed longest ago first, while the site is larger than 900 MB (`max-site-mb`; GitHub Pages supports 1 GB); until then a merged PR's comment keeps working links and images. Images that no page links are dropped too: an unchanged shot's base image always, and its head image once the PR is closed, so a closed PR's `shots.html` lists only the shots its report links (`main/` and open PRs keep all). Open PRs' reports, `main/` and the report being published are never dropped for size; the publish job warns when the site still passes 1 GB. With the Pages source **GitHub Actions** the site is kept under `refs/visual-reports/site`, outside `refs/heads/*` and `refs/tags/*`, so a default `git clone` or `git fetch` never downloads report content, and a `deploy` job (environment `github-pages`) puts it on Pages. When several reports finish together, that job can end as `cancelled` on the pull request; set `pages-deploy: false` (default `true`) and add [Visual-Report-Deploy](#visual-report-deploy) to deploy outside the pull request's checks. With the source **Deploy from a branch** it is kept on the `visual-reports` branch as before, and every clone downloads it. Only static report files are published (HTML, PNG, JSON, Markdown, CSS, text; no symlinks). A fork's pull request is not published.
  - **Setup:** Settings → Pages → Source: **GitHub Actions**. In Settings → Environments → `github-pages`, let both the default branch and pull requests deploy (add the branch rules `main` and `refs/pull/*/merge`). Grant the calling job `contents: write`, `pages: write` and `id-token: write` next to `pull-requests: write`; the job that runs the PR's code keeps its read-only token. `id-token: write` is needed with either source: permissions are validated for the whole called workflow, and without it the run is rejected at startup.
  - **Migrating from the `visual-reports` branch:** nothing changes until the Pages source does. Add the two environment rules, then switch the source (the last deployed site stays up), then re-run a publish. It seeds the new ref from the branch, so existing reports and their URLs carry over. Check that the site serves `main/` and a recent `pr-<n>/`, then delete the branch: `git push origin --delete visual-reports`. To go back before that, switch the source back; the branch still holds the site as it was at the switch, so reports published since are missing until their next publish.
- **Setup hook:** `.github/visual-setup.sh`, if the repo has one, installs what the demo needs before the check. There is no command-string input, same convention as `ci-go`'s `.github/ci-prebuild.sh`.
- **Expects:** Docker (present on `ubuntu-latest`) and a demo that boots in a clean checkout. The comment step is skipped for fork PRs (read-only token). Call it from a `pull_request` workflow: a run triggered by `issue_comment` checks out the default branch, so it would compare `main` with itself and report nothing changed.

```yaml
name: Visual check   # Visual-Report-Deploy's caller finds this workflow by its name
on:
  pull_request:
    types: [opened, synchronize, reopened, ready_for_review]
  push:
    branches: [main]   # renders each new base once (base cache); no paths filter here
concurrency:
  group: visual-${{ github.event.pull_request.number || github.sha }}
  cancel-in-progress: ${{ github.event_name == 'pull_request' }}
jobs:
  visual-check:
    if: ${{ github.event_name == 'push' || github.event.pull_request.draft == false }}
    permissions:
      contents: read
      pull-requests: write
      # with `pages: true` also: contents: write, pages: write, id-token: write
    uses: s3ntin3l8/.github/.github/workflows/visual-check.yml@main
```

### [Visual-Report-Deploy](.github/workflows/visual-report-deploy.yml)
Deploys the report site that Visual-Check's `publish` job keeps under `refs/visual-reports/site` to GitHub Pages, in a run of its own instead of the pull request's.

**Why:** only one deploy runs at a time, and GitHub keeps one more waiting: a newer one cancels it. No report is lost, because each deploy carries all of them, but in the default setup that `cancelled` job is a check of the pull request. GitHub then reports the pull request as `unstable`, and automation that merges only `clean` ones (Mullion's Task Master) holds it. A `workflow_run` run is not a check of the pull request, so nothing there waits for a deploy or is cancelled with it.
- **Setup:** add the caller below on the default branch and set `pages-deploy: false` on the Visual-Check caller. One without the other either deploys nothing or keeps the cancelled checks.
- **Caller permissions (required):** `contents: read`, `pages: write`, `id-token: write`. The `github-pages` environment must let the default branch deploy.
- **Inputs:** `state-ref` (default `refs/visual-reports/site`), `url` (default empty = the site's root; the URL shown on the deployment).
- **`concurrency` belongs in the caller,** exactly as below. A Visual-Check run that was skipped (a draft), cancelled (a newer push) or never approved to run (`action_required`, a release pull request), or one of a fork's pull request, has nothing new to deploy: it deploys nothing, and gets a group of its own so that it never replaces a waiting deploy. (In the rare case that it was cancelled after its publish, the next deploy carries the report.) A failed run deploys, because it can fail after its publish. So does a push run that a newer commit overtook: it ends as `success`, which looks the same from here, and puts the unchanged site online once more.
- A replaced run still shows as cancelled in the Actions list and on the default branch's commit. It needs no re-run.
- With no report published yet, it does nothing and succeeds.

```yaml
name: Visual report deploy

on:
  workflow_run:
    workflows: ['Visual check']   # the `name:` of the Visual-Check caller
    types: [completed]

concurrency:
  group: visual-report-pages${{ (contains(fromJSON('["skipped", "cancelled", "action_required"]'), github.event.workflow_run.conclusion) || github.event.workflow_run.head_repository.full_name != github.repository) && format('-skipped-{0}', github.run_id) || '' }}
  cancel-in-progress: false

permissions: {}

jobs:
  pages:
    if: ${{ !contains(fromJSON('["skipped", "cancelled", "action_required"]'), github.event.workflow_run.conclusion) && github.event.workflow_run.head_repository.full_name == github.repository }}
    permissions:
      contents: read
      pages: write
      id-token: write
    uses: s3ntin3l8/.github/.github/workflows/visual-report-deploy.yml@main
```

### [Visual-Refresh](.github/workflows/visual-refresh.yml)
Keeps a repo's committed screenshots (README, PWA manifest) fresh. Runs the repo's `make screenshots` (same `.github/visual-setup.sh` hook as Visual-Check), compares old and new PNGs with visual-kit's `compare` (from the image named in `visual/Dockerfile`) and **opens nothing unless at least one image changed by more than `max-diff-pixels`**: re-renders are not byte-identical, so a plain `git diff` would open a PR every week. Otherwise it force-pushes `bot/refresh-screenshots` and opens or updates one rolling PR with a table of what changed. The caller adds `schedule` and `workflow_dispatch`.

- **Caller permissions (required):** `contents: write`, `pull-requests: write`, `actions: write`.
- **Inputs:** `target` (default `screenshots`; several space-separated targets run in order into one rolling PR), `paths` (default `docs/screenshots frontend/public/screenshots`), `max-diff-pixels` (default `20`), `branch` (default `bot/refresh-screenshots`; must start with `bot/`), `title` (default `chore: refresh screenshots`), `dockerfile` (default `visual/Dockerfile`), `python-version` / `node-version`, `allow-json` (default `false`, see below), `json-paths` (default empty, see below), `command` (default `/refresh-screenshots`: the comment command as named in the refusal reply and the status comment), `timeout-minutes` (default `45`).
- **`footer`** (default empty): Markdown appended to the PR body on every run that opens or updates it, e.g. a reminder of the comment command below. The body is rewritten each refresh, so text added by hand is lost; this is how to keep it.
- **Freshness on the PR:** every completed run, including one that found nothing to change, writes one *Last refresh* / *Last checked* line at the end of the open rolling PR's body: when, from which default-branch commit, and the result. A PR opened days ago can still have been checked minutes ago, and a run that finds the default branch's images already current says the open PR is no longer needed. A failed refresh, or one dropped from the queue, adds a *Last attempt* line under it (cleared by the next completed run), so the PR shows both the last good check and that a later one did not finish. A run cancelled by hand as a whole cancels the `report` job too and records nothing. The line is maintained by the `report` job (the `visual-refresh-status` action), which never fails the run.
- **`status-label`** (default: the branch name without `bot/`): the name of this refresh in the `/refresh-screenshots` status comment, e.g. `Screenshots` / `PWA` when a caller chains two refreshes.
- **Why `actions: write`:** the branch and PR are made with `GITHUB_TOKEN`; GitHub then creates the PR's `pull_request` runs but holds them at `action_required` until a maintainer approves. The workflow approves them itself, only for the commit it just pushed and only on the `bot/` branch, so the required checks run without a click. No App, no secrets. If GitHub ever closes that path the fallback is a GitHub App.

- **Tolerance applies twice:** to decide whether to open a PR at all, and to skip a re-push when the branch already holds the same render. If a repo's scenes differ by more than `max-diff-pixels` between two renders of an unchanged tree, every scheduled run will push a new commit (and restart CI); fix the scene's determinism or raise the input.
- **Images only:** the workflow refuses (and fails) if the target changes anything under `paths` that is not a PNG (or a `*.json` with `allow-json`), and always checks out the default branch, whatever ref a maintainer dispatched from. `paths` defaults to Mullion's layout; other repos set their own.
- **`allow-json: true`** (for a target that writes JSON next to its PNGs, such as a metrics or manifest file): `*.json` files are accepted next to the PNGs. A JSON has no pixels to tolerate, so any change to one counts as a change and opens the PR; the PNGs keep the tolerance. Anything else is still refused.
- **`json-paths`** (with `allow-json`): the only folders (a subset of `paths`) where a changed `*.json` is accepted; empty accepts JSON anywhere under `paths`. A refresh whose `paths` span more than one folder gets one table per folder in the PR body. Several targets in one refresh (`target: screenshots other-target`) land in one rolling PR; a repo that runs two refreshes uses a separate `bot/` branch for each and chains the jobs with `needs:` (the concurrency group runs one refresh at a time per repo).

```yaml
name: Visual refresh
on:
  schedule:
    - cron: "17 5 * * 1"   # weekly
  workflow_dispatch:
permissions:
  contents: write
  pull-requests: write
  actions: write
jobs:
  refresh:
    uses: s3ntin3l8/.github/.github/workflows/visual-refresh.yml@main
    with:
      node-version: "26"
      paths: "docs/screenshots frontend/public/screenshots"
```

**Refresh on demand from a PR comment.** The trigger has to live in the caller: add `issue_comment: { types: [created] }` to `on:`, and give the job an `if:` that keeps the run to a `/refresh-screenshots` comment on a PR, since `issue_comment` runs for every comment in the repo. The `author_association` test in the example is only a noise filter (a read-only collaborator is a `COLLABORATOR` too); the workflow itself refuses a commenter without write access (it checks the collaborator permission API).

```yaml
on:
  schedule:
    - cron: "17 5 * * 1"
  workflow_dispatch:
  issue_comment:
    types: [created]
permissions:
  contents: write
  pull-requests: write
  actions: write
jobs:
  refresh:
    if: ${{ github.event_name != 'issue_comment' || (github.event.issue.pull_request && startsWith(github.event.comment.body, '/refresh-screenshots') && contains(fromJSON('["OWNER","MEMBER","COLLABORATOR"]'), github.event.comment.author_association)) }}
    uses: s3ntin3l8/.github/.github/workflows/visual-refresh.yml@main
    with:
      footer: "Out of date? Comment `/refresh-screenshots` on this pull request to regenerate it now (repository writers only)."
```

`issue_comment` runs from the default branch, so the trigger only takes effect once merged. The on-demand run shares the `refresh` job's `concurrency` group (`visual-refresh-<repo>`, one refresh at a time), so a comment made while the scheduled refresh runs queues behind it.

Feedback on the command, from the `ack` and `report` jobs (outside that group, so they never wait for another refresh): the comment gets 👀 at once, and each refresh posts one status comment on the PR (one per `status-label`, so refreshes that start together never race over a shared comment) saying whether it has started or is queued behind another refresh, and when the rolling PR was last rendered or checked; when the refresh ends, that comment says what happened (updated, already up to date, failed, or cancelled before it finished) and the command gets 🚀, 👍 or 😕. Both jobs need only the permissions the caller already grants (`pull-requests: write`, `actions: read`) and never fail the run. A commenter without write access gets a reply on the PR and the run fails. A second job in the same workflow that `needs: refresh` with `!cancelled()` needs the same `if:`.

### [Claude-Code](.github/workflows/claude-code.yml)
On-demand `@claude` assistant for issues and PRs (review + implement), shared so the gate and prompt cannot drift between repos.
- **Caller permissions (required):** `contents: read`, `pull-requests: write`, `issues: read`, `id-token: write`, `actions: read`.
- **Secrets:** `CLAUDE_CODE_OAUTH_TOKEN` (required).
- **Gate:** a `gate` job first applies the trusted-commenter check (`MEMBER`/`OWNER`/`COLLABORATOR`), then requires the comment to *address* the bot: a line starting with `@claude`. A comment that only mentions it mid-sentence is skipped with a notice, so a human's status report cannot start a second, unintended review run (pocket-portfolio-tracker#567). Input `mention-match` (default `line-start`; `anywhere` restores the old substring match).
- **Inputs:** `setup-node`, `node-version`, `build-tools`, `mention-match`.

### [Hermes-Review](.github/workflows/hermes-review.yml)
AI agent that acts on **`@s3ntin3l8-hermes` mentions** posted to a PR or issue by a human.
The runner container does **not** run Hermes; it forwards the request to the **Hermes API
server on `hermes-01`** (`192.168.2.6:8642/p/review-bot`, the `review-bot` profile) over the LAN. The
agent runs there — full tools, memory, skills — and **posts the review/comment back to
GitHub itself** using a GitHub App token it mints via `app-token.sh`. This keeps runner
containers lightweight (no hermes venv) while preserving the trigger-agnostic,
centralized-prompt, reusable design. See [`s3ntin3l8/.github` #18](https://github.com/s3ntin3l8/.github/pull/18).
- **ON-DEMAND ONLY.** This workflow does *not* auto-review PRs — automatic/bulk reviews
  are driven separately by a Hermes **cronjob** (see *Out-of-Actions bot identity* below).
- **PR mention** → diff review (uses [`hermes-review-prompt.md`](hermes-review-prompt.md)).
- **Issue mention** → triage; may open a *draft* PR that **Closes #N** and is presented
  for human approval (uses [`hermes-triage-prompt.md`](hermes-triage-prompt.md)).
- **Caller permissions (required):** `contents: read` only. Every `gh` call uses the Hermes App token (it requests its own `checks`/`issues`/`pull-requests` scopes); the caller's `GITHUB_TOKEN` is used only by `actions/checkout` of the shared prompt repo. Callers that still grant the four write scopes keep working; the extra scopes are unused and can be dropped.
- **Secrets:** `HERMES_APP_ID`, `HERMES_APP_PRIVATE_KEY` (used by the runner to resolve the PR/issue for routing), and `HERMES_API_KEY` (bearer key for the hermes-01 API server) — pass via `secrets: inherit`. To auto-review **dependabot** PRs (the default), mirror the same three secrets into the repo's **Settings → Secrets and variables → Dependabot**: a dependabot-authored `pull_request` run sees only those. Without them the run skips green with a notice rather than failing.
- **Auto-review skips:** bot authors `s3ntin3l8-hermes[bot]` (self) and `github-actions[bot]` (release-please), fork PRs, and `mullion/task-*` branches. `dependabot[bot]` is reviewed — a bump can change a runtime tool version without saying so (runway-ai-usage-tracker#627).
- **Variables:** `HERMES_MODEL` (optional model override).
- **Inputs:** `hermes-api-url` (default `http://192.168.2.6:8642/p/review-bot`), `hermes-api-model` (default `hermes-agent`), `mention-trigger` (default `hermes`), `mention-match` (default `line-start`), `hermes-react` (default `true`), `hermes-model`, `max-turns` (default `30`), `prompt-path` (default `hermes-review-prompt.md`), `issue-prompt-path` (default `hermes-triage-prompt.md`).
- **Addressing the bot (`mention-match`, default `line-start`):** an on-demand comment only starts a run if some line **starts with** `@<mention-trigger>` (after whitespace). A status report that merely names the bot ("Addressed the review from @s3ntin3l8-hermes in abc123") does not; neither does a mention in a quoted (`>`) line or a fenced code block, or a longer handle such as `@<slug>-foo`. Matching is case-insensitive. It filters on how the bot is named, never on whether the head was already reviewed, so a deliberate re-review is still just another `@<slug> Review` comment. `anywhere` restores the old substring match. Same rule as `claude-code.yml`.
- **👀 acknowledgement (`hermes-react`, default `true`, needs `hermes-use-runs: true`):** once a review has *actually been dispatched* — a **new** Hermes run was accepted — the workflow reacts 👀 to the comment that asked for it (issue/PR comment, review comment, or issue body) — or, for the auto-review on PR open, to the PR body itself, the same signal `@claude` gives. It never reacts on a skip, a replay of an existing run, an already-running review, a refusal (HTTP 409/429/401) or any failure, so an eyes reaction means "this request started a review"; no reaction on a request means it did not. The legacy fire-and-forget path cannot tell a dispatch from a silent no-op, so it never reacts. The reaction uses its own short-lived App token (Issues and Pull requests: write) and is best-effort: if the App lacks the permission or the call fails, a warning is logged and the review is unaffected. Set `hermes-react: false` to turn it off.
- **Opt-in Runs API dispatch (`hermes-use-runs`, default `false`):** the default is a fire-and-forget `POST /v1/chat/completions` that cannot tell a long healthy run from a silent failure, so the check is green once the POST is accepted. With `hermes-use-runs: true` the workflow uses `POST /v1/runs`, polls `GET /v1/runs/{id}` until the run is terminal, **fails the check if it ends `failed`/`cancelled`/`interrupted`** (or the API is lost/rejects the key), and writes the bot's reply to the job summary. A run still going after the 45-minute poll window (`HERMES_POLL_SECONDS`, default 2700, capped at 3000; the job timeout is 60 minutes) only warns and exits green — that is *not* a verdict on the review, which keeps running on hermes-01 — and its `Hermes review` marker check stays pending (not `neutral`) until the next round, or a status read, sees the run finished and closes it with the real outcome. The polling job holds its self-hosted runner for the length of the review, so give the repo a second runner before opting in (`count: 2` in `ansible/host_vars/gh-runner-01.yml`). Requires Hermes with the Runs API (check `GET /v1/capabilities` for `run_submission`/`run_status`).
- **One review in flight per pull request (`hermes-review-scope`, `hermes-review-ledger`):** the default (`delta` + `check-run`) keeps a pull request to a single review at a time, and makes each round small:
  - **Scope `delta`** — a follow-up round reviews only the commits since the last commit Hermes demonstrably reviewed (`<base>..<head>`), so a round is fast and focused on what changed. The first round of a PR is still a full review. The reviewer is told the exact commit to review, so a review cannot silently cover a newer head than the one requested. "Last reviewed commit" is read from the ledger (below), **not** from the review's `commit_id`: GitHub re-points an approval's `commit_id` at the PR's current head whenever the branch tip is rewritten (a force-push, "Update branch"), so it stops recording what was reviewed (s3ntin3l8/.github#129). The base is the commit of the newest ledger marker that ended `success` *and* has a landed Hermes review submitted *while that run ran* (between its start and the earlier of its close plus 60 s of clock slack and its start plus 90 minutes: a marker is closed with "now" by whoever sees the run finish, possibly hours late, so the close alone does not bound a silent run). The cap has a cost: a run that genuinely lasts longer than 90 minutes (the Runs path lets a review outlive the 45-minute poll window) no longer pairs its own review, so that round falls back to the `commit_id` rule or a whole-diff review instead of a delta — a later review is another run's, so it cannot pair an older marker whose run posted nothing (s3ntin3l8/.github#133). **The ledger is what makes this hold**, and it only exists with `hermes-use-runs: true` and `hermes-review-ledger: check-run` (the Runs API path writes the markers): on an `@mention`-only consumer (the default) there is none, and the rule is only the fallback below, which is a heuristic. The ledger is searched in the PR's **newest 50 commits** (plus the force-push heads above), so after a long history of pushes an old marker is out of reach and the round falls back. With no paired marker it falls back to the last review's `commit_id` only while that commit is not newer than the review, and otherwise reviews the whole diff. An explicit request is skipped ("nothing new to review") only when the head's **tree** equals the reviewed commit's tree, so an "Update branch" merge is reviewed, and a rewrite that changes nothing is skipped even when it dropped the reviewed commit from the PR: markers are also read from the heads the PR had **before its last 20 force-pushes** (GitHub's `HEAD_REF_FORCE_PUSHED_EVENT` timeline), so a no-op rebase or a recreated branch is not reviewed again (s3ntin3l8/.github#136). A rebase that changes content leaves a base that is no longer an ancestor of the head, and the reviewer falls back to the whole diff. The same history is searched when deciding whether a review is already in flight, so a run still working on a force-pushed-away head is stopped rather than queued behind. To force another round on unchanged content, dismiss the review: `gh api -X PUT repos/<owner>/<repo>/pulls/<n>/reviews/<review id>/dismissals -f message=...`.
  - **Scope `full`** — every round re-reviews the whole pull request (the old behaviour).
  - **A delta excludes the base branch** — after "Update branch" the `<base>..<head>` range also holds every commit that landed on the base branch meanwhile. The reviewer is told to review only the PR's own commits in it (`git log -p --remerge-diff <base>..<head> ^origin/<base-branch>`), which also surfaces what the author resolved in the merge commit, including a conflict finished by taking one side wholesale. The idempotency key is unchanged (it still names `<base>..<head>`). Mullion's relay does not name a range to its reviewer at all, so this affects the workflow path only.
  - **Ledger `check-run`** — the workflow writes a check run named `Hermes review` on the reviewed head whose `external_id` is the Hermes run id. A later request finds it: if the same head is still being reviewed it is **skipped** (no second review is queued), and if the head moved on the stale run is **stopped** and the new head is reviewed instead. **Ledger `off`** dispatches every request.
  - The `Idempotency-Key` of a dispatched run is the review range (`hermes-review:<repo>#<n>@<base>..<head>`, with the repo name **lower-cased** — as is the session id — so a mixed-case repo name still matches the key Mullion's relay builds), so a second `@mention` on an unchanged head replays the run that is already there instead of queueing a second review of the same diff. If that run failed, was cancelled or was interrupted (an exhausted provider quota, for example), or completed without its review landing, the next request starts a fresh run under a deeper key (`…#<dead run id>`) instead. A run whose status can't be read is still replayed, and after 10 such dead runs for one range the workflow gives up with `review NOT dispatched`. Mullion's own relay builds the same key for the same range, so a review asked for through `mullion review` and one asked for with an `@mention` are the same request.
  - **Stuck sessions (Runs API):** if Hermes' session authority refuses a turn (HTTP 409 `admission_conflict`), the round is retried in a fresh session (`hermes-review-<owner>-<repo>-<pr>-<n>`) and told plainly that it has no memory of earlier rounds. The workflow puts the earlier reviews and review comments in the message itself: only those by `OWNER`, `MEMBER` or `COLLABORATOR` authors and the review bot, size-bounded, and marked as incomplete when cut off or when a fetch fails. The session a round ran in is recorded in its in-flight marker (`session: <id>`), and the next round continues in it instead of starting from the stuck base id; only an id of exactly that shape for the same PR is honoured. **Pruned sessions:** Hermes' idle-session prune deletes a PR's session and fences its id for good, so a run naming it is refused with HTTP 409 `not_found` (`session_deleted` on a create). That is retried in a fresh session the same way, but with its own, larger budget (up to 8 pruned ids skipped, against 3 stuck sessions), because a pruned id never comes back; Mullion's relay does the same, so the two entry points agree. When every id is pruned the check **fails** with a message that says so. A 409 that no marker or run status can explain **fails** the check (`review NOT dispatched`) rather than going green — after waiting up to 30 s for the marker (`HERMES_MARKER_WAIT_TRIES`, default 6, every `HERMES_MARKER_WAIT_INTERVAL`, default 5 s), because the other entry point writes its marker just after it dispatches and the two can race within the same second — and a completed run whose review already landed (a Hermes review submitted at or after its marker started — the marker may not be closed yet, so there is no close time to bound by) is not re-dispatched. Mullion's relay (0.3.43 and later) uses the same base session id, range key and marker (s3ntin3l8/mullion-session-manager#1757); its marker needs a GitHub **App** token with `Checks: write` (a user/OAuth token is refused), otherwise this workflow cannot see the relay's run.
  - All of this is what stops reviews from piling up: without it, every mention of a PR became another queued turn in that PR's Hermes session, each round inheriting the previous rounds' transcript, until the queue tripped Hermes' concurrent-run cap (HTTP 429) — which used to be reported as a successful relay.
- **Runner requirement:** a `self-hosted` runner with `gh`, `curl`, and `python3` on PATH (no hermes install needed).
- **hermes-01 requirement:** the `review-bot` profile API must be running and reachable from the runner — served natively by the multiplexed gateway (`/p/review-bot` on port 8642) with `API_SERVER_KEY` configured (`HERMES_API_KEY`). Port 8643 is kept as a compatibility forwarder.
- **Expects:** a GitHub App installed on the calling repo with `Contents:Write` (open PRs), `Pull requests:Read&write`, `Checks:Read&write`, `Issues:Write` (triage). Triggering is **Actions-driven** (the *calling* repo defines `on: issue_comment` only — see the example). Do **not** subscribe to `pull_request_review_comment` / `pull_request_review`: a submitted review fires those events and review bodies routinely contain the `@<slug>` string, which re-triggers this workflow with no human summon (the Claude→Hermes cascade on s3ntin3l8/.github#527). `issue_comment` alone covers both PR-conversation and issue mentions.

> **`@<slug>` mention trigger:** comment `@s3ntin3l8-hermes` on a PR (or reply to a review
> comment) for a diff review, or on an issue for triage. The mention string is set via the
> `mention-trigger` input (defaults to `hermes`; set it to your App slug, e.g.
> `s3ntin3l8-hermes`). The bot is guarded against re-triggering itself.

> **Pinning:** callers track `@main` (see "Pinning policy" in [CLAUDE.md](CLAUDE.md)); the only SHA-pinned caller is this repo's own `hermes.yml`.

### Full caller example (on-demand, "@<slug>" mention on PRs or issues)
```yaml
name: Hermes (on-demand)
on:
  issue_comment:
    types: [created]
  # NOTE: do NOT add pull_request_review_comment here — a submitted review
  # fires that event, and review bodies can contain "@<slug>", re-triggering
  # this workflow with no human summon (see .github#527).

jobs:
  hermes:
    # Only fire for comment events from a human (the bot never re-triggers itself).
    # The actual "@<slug>" mention check is done inside the reusable workflow via the
    # `mention-trigger` input, so the slug lives in exactly one place.
    if: github.actor != 's3ntin3l8-hermes[bot]'
    permissions:
      contents: read   # every gh call in the callee uses the Hermes App token
    uses: s3ntin3l8/.github/.github/workflows/hermes-review.yml@main
    with:
      mention-trigger: s3ntin3l8-hermes   # your GitHub App slug
    secrets: inherit
```

### Full caller example (auto — review every new PR, no mention needed)
```yaml
name: Hermes (auto review)
on:
  pull_request:
    types: [opened, synchronize]
    # `opened` => review once when a PR is opened. Add `synchronize` to also
    # re-review on every push to the PR (the reusable workflow's "already reviewed"
    # guard skips repeats, so it effectively re-reviews only after you dismiss the
    # prior review). Add `if: github.event.pull_request.draft == false` to skip drafts.

jobs:
  hermes:
    # The bot never re-triggers itself (its own review/push won't restart this).
    if: github.actor != 's3ntin3l8-hermes[bot]'
    permissions:
      contents: read   # every gh call in the callee uses the Hermes App token
    uses: s3ntin3l8/.github/.github/workflows/hermes-review.yml@main
    with:
      mode: auto                      # <-- skips the mention check, reviews on trigger
      mention-trigger: s3ntin3l8-hermes
    secrets: inherit
```

### Out-of-Actions bot identity (open PRs / triage from any Hermes session)
The reusable workflow mints the App token *inside* Actions. To let your local
`review-bot` profile, gateway, or a **cronjob** act as the App *outside* a workflow,
use [`scripts/app-token.sh`](scripts/app-token.sh). It signs a JWT with the App's
private key and exchanges it for an installation token, so any `gh` / REST call is
attributed to `<slug>[bot]` — not your account. Each invocation mints a fresh token
(1-hour max lifetime), so scheduled runs sidestep expiry entirely. Configure it once
in the `review-bot` profile's `.env` (`HERMES_APP_ID`, `HERMES_APP_PRIVATE_KEY`,
`HERMES_INSTALLATION_ID`) and call `export GITHUB_TOKEN="$(~/.h....sh)"`.
**This is a required setup step — the App credentials are NOT in the profile by default;**
you must add `HERMES_APP_ID` + `HERMES_APP_PRIVATE_KEY` (and `HERMES_INSTALLATION_ID` if you
installed the App on more than one account/org) to `~/.hermes/profiles/review-bot/.env` on
`hermes-01`, plus copy `scripts/app-token.sh` to `~/.h....sh`.

### Minimal caller example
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
      working-directory: 'web'             # omit if package.json is at the repo root
      cache-dependency-path: 'web/package-lock.json'   # ditto
      typecheck-script: 'typecheck'        # opt into type checking
      test-script: 'test:coverage'         # opt into coverage + Codecov upload
      coverage-fail-under: '80'            # optional: fail below 80%
    secrets: inherit
  build-docker:
    needs: [test-python]
    permissions:                  # <-- required: ci-python needs none, docker-publish does
      contents: read
      packages: write
      id-token: write
    uses: s3ntin3l8/.github/.github/workflows/docker-publish.yml@main
    with:
      image-name: 'owner/repo'
    secrets: inherit
```

---

## 🛡️ Global Health Files
The following files are automatically applied to all public repositories in this account:
- [SECURITY.md](SECURITY.md) - Security disclosure policy.
- [.github/PULL_REQUEST_TEMPLATE.md](.github/PULL_REQUEST_TEMPLATE.md) - Default PR checklist.

## 🛠️ Blueprints

These are templates you can copy into your local projects to standardize your development environment.

### [Python Blueprints](blueprints/python/)
- [Makefile](blueprints/python/Makefile) - Standard Python dev environment setup.
- [pre-commit.yaml](blueprints/python/pre-commit.yaml) - Standard Python linting, testing, detect-secrets and file-length hooks.
- [pyproject.toml](blueprints/python/pyproject.toml) - Pre-tuned Ruff and Mypy configuration.
- [README.md.template](blueprints/python/README.md.template) - High-signal project README template.

### [Node Blueprints](blueprints/node/)
- [Makefile](blueprints/node/Makefile) - Standard Node.js dev environment setup (install, dev, test, lint, typecheck, build, clean).
- [pre-commit.yaml](blueprints/node/pre-commit.yaml) - Standard Node.js/TypeScript pre-commit hooks (detect-secrets, eslint, typecheck, vitest, file length).

### [Go Blueprints](blueprints/go/)
- [Makefile](blueprints/go/Makefile) - Standard Go dev environment setup (lint, test, build, fmt, vet, tidy, vulncheck, golangci-lint, check, clean).
- [pre-commit.yaml](blueprints/go/pre-commit.yaml) - Standard Go pre-commit hooks (gofmt, go vet, go mod tidy, go test, govulncheck, golangci-lint via local `go install`, detect-secrets, file length).

### [Tauri Blueprints](blueprints/tauri/)
- [Makefile](blueprints/tauri/Makefile) - Standard Tauri v2 dev environment setup (lint, fmt, test, build, dev, vulncheck, clean, wt).
- [pre-commit.yaml](blueprints/tauri/pre-commit.yaml) - Standard Tauri v2 pre-commit hooks (cargo fmt, clippy, lockfile check, test, audit, detect-secrets, file length). See [`tauri-app-template`](https://github.com/s3ntin3l8/tauri-app-template) for a full working example these are extracted from.

### [Mobile Blueprints](blueprints/mobile/)
- [Makefile](blueprints/mobile/Makefile) - Standard Mobile (Android/iOS/Go) dev environment setup (lint, test, android, android-test, ios-test, mobile-build, clean).
- [pre-commit.yaml](blueprints/mobile/pre-commit.yaml) - Standard Mobile pre-commit hooks (gofmt, go vet, go mod tidy, detect-secrets, file length). Generate initial baseline via `detect-secrets scan > .secrets.baseline`.

## 🛡️ Templates
- [dependabot.yml](dependabot.yml) - Recommended configuration for weekly dependency updates.

## License

Copyright (C) 2026 Björn Hansen

This program is free software: you can redistribute it and/or modify it under
the terms of the GNU Affero General Public License as published by the Free
Software Foundation, either version 3 of the License, or (at your option) any
later version. See [LICENSE](LICENSE).
