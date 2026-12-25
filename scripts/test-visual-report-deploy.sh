#!/usr/bin/env bash
# Exercises visual-report-deploy.yml: its "Fetch the site" step, extracted from the YAML, against a local bare
# repository, and the wiring that keeps a dropped deploy off a pull request. Needs PyYAML.
#
# Usage: scripts/test-visual-report-deploy.sh
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0
ok() { if [ "$2" = "$3" ]; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL: $1: expected '$3', got '$2'"; fi; }
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1

python3 - "$ROOT" "$TMP" <<'PY' || exit 1
import re, sys, yaml
root, tmp = sys.argv[1:]
load = lambda f: yaml.safe_load(open(f"{root}/.github/workflows/{f}"))
deploy, check = load("visual-report-deploy.yml"), load("visual-check.yml")
job = deploy["jobs"]["deploy"]
steps = job["steps"]
open(f"{tmp}/fetch.sh", "w").write(next(s for s in steps if s.get("id") == "site")["run"])
# `on` parses as True.
inputs = lambda w: w[True]["workflow_call"]["inputs"]
# The called workflow must not set the group its callers use: it would cancel its own caller.
assert "concurrency" not in deploy and "concurrency" not in job
# Nothing is uploaded or deployed when there is no site.
for s in steps:
    if s.get("name") in ("Upload it", "Deploy it"):
        assert "steps.site.outputs.found == 'true'" in s["if"], s["name"]
# Consumers that change nothing keep deploying from visual-check; `false` turns that job off.
assert inputs(check)["pages-deploy"]["default"] is True
caller = check["jobs"]["deploy"]
assert "inputs.pages-deploy &&" in caller["if"]
assert set(caller["with"]) <= set(inputs(deploy))
assert caller["permissions"] == job["permissions"]
# The documented caller: same group as visual-check's own deploy job, and it grants what the job needs.
readme = open(f"{root}/README.md").read()
blocks = re.findall(r"```yaml\n(.*?)```", readme, re.S)
example = yaml.safe_load(next(b for b in blocks if "visual-report-deploy.yml@main" in b))
assert example["concurrency"]["group"].startswith(caller["concurrency"]["group"] + "${{")
assert example["jobs"]["pages"]["permissions"] == job["permissions"]
# It finds the visual check by its `name:`, so the two documented callers have to agree.
visual = yaml.safe_load(next(b for b in blocks if "visual-check.yml@main" in b))
assert example[True]["workflow_run"]["workflows"] == [visual["name"]]
# A run that published nothing (skipped, cancelled, not approved, or a fork's) neither deploys nor shares the group of the waiting deploys.
run = "github.event.workflow_run."
nothing = "contains(fromJSON('[\"skipped\", \"cancelled\", \"action_required\"]'), " + run + "conclusion)"
assert example["jobs"]["pages"]["if"] == "${{ !" + nothing + " && " + run + "head_repository.full_name == github.repository }}"
assert "(" + nothing + " || " + run + "head_repository.full_name != github.repository) && format(" in example["concurrency"]["group"]
PY
PASS=$((PASS + 1))

REF=refs/visual-reports/site
git init -q --bare "$TMP/remote.git"

# Fakes on PATH: no waiting between attempts, a three-minute limit that takes one second, and a git whose first $STALL
# calls of the subcommand $STALL_ON hang the way a stalled connection does.
mkdir "$TMP/bin"
REAL_GIT=$(command -v git) REAL_SLEEP=$(command -v sleep) REAL_TIMEOUT=$(command -v timeout)
export REAL_GIT REAL_SLEEP REAL_TIMEOUT CALLS="$TMP/calls" STALL=0 STALL_ON=""
printf '#!/bin/sh\nexit 0\n' > "$TMP/bin/sleep"
cat > "$TMP/bin/timeout" <<'SH'
#!/bin/sh
[ "$1 $2 $3" = "-k 10 180" ] || { echo "unexpected limit: $1 $2 $3"; exit 99; }
shift 3
exec "$REAL_TIMEOUT" -k 1 1 "$@"
SH
cat > "$TMP/bin/git" <<'SH'
#!/bin/sh
for a in "$@"; do
  if [ "$a" = "$STALL_ON" ]; then
    echo x >> "$CALLS"
    # A killed git leaves its lock behind.
    [ "$(wc -l < "$CALLS")" -gt "$STALL" ] || { touch state/.git/shallow.lock; exec "$REAL_SLEEP" 30; }
  fi
done
exec "$REAL_GIT" "$@"
SH
chmod +x "$TMP/bin/"*

# run <remote>: the step in a fresh directory; sets rc, out (the log) and found.
run() {
  : > "$CALLS"
  rm -rf "$TMP/work"; mkdir "$TMP/work"; : > "$TMP/output"
  out=$(cd "$TMP/work" && PATH="$TMP/bin:$PATH" GITHUB_OUTPUT="$TMP/output" GH_TOKEN=token REMOTE="$1" STATE_REF="$REF" bash "$TMP/fetch.sh" 2>&1); rc=$?
  found=$(sed -n 's/^found=//p' "$TMP/output")
}
# publish <slot>: rewrites the ref as one parentless commit, the way publish.sh does.
publish() {
  git init -q "$TMP/site" 2>/dev/null
  mkdir -p "$TMP/site/$1"; echo "$1" > "$TMP/site/$1/index.html"; touch "$TMP/site/.nojekyll"
  git -C "$TMP/site" add -A
  local tree commit
  tree=$(git -C "$TMP/site" write-tree)
  commit=$(git -C "$TMP/site" -c user.name=t -c user.email=t@example.com commit-tree -m "$1" "$tree")
  git -C "$TMP/site" push -q --force "$TMP/remote.git" "$commit:$REF"
}

run "$TMP/remote.git"
ok "no report yet: succeeds" "$rc" 0
ok "no report yet: nothing to deploy" "$found" false
ok "no report yet: says so" "$(grep -c '^::notice::.*no report to deploy' <<<"$out")" 1

run "$TMP/missing.git"
ok "an unreadable remote fails" "$rc" 1
ok "an unreadable remote is not 'no report'" "$found" ""
ok "an unreadable remote is tried three times" "$(grep -c 'attempt . failed' <<<"$out")" 3

publish pr-1; publish pr-2
run "$TMP/remote.git"
ok "a site: succeeds" "$rc" 0
ok "a site: deploys" "$found" true
ok "one deploy carries every published report" "$(cat "$TMP/work/site/pr-1/index.html" "$TMP/work/site/pr-2/index.html" 2>&1 | xargs)" "pr-1 pr-2"
ok "keeps .nojekyll" "$([ -f "$TMP/work/site/.nojekyll" ] && echo yes)" yes

for on in ls-remote fetch; do
  STALL_ON=$on STALL=2 run "$TMP/remote.git"
  ok "$on stalls twice: succeeds" "$rc" 0
  ok "$on stalls twice: deploys the site" "$found $(cat "$TMP/work/site/pr-2/index.html" 2>&1)" "true pr-2"
  ok "$on stalls twice: says so" "$(grep -c "^git $on: attempt . failed (exit code 124" <<<"$out")" 2
  STALL_ON=$on STALL=3 run "$TMP/remote.git"
  ok "$on keeps stalling: fails" "$([ "$rc" != 0 ] && echo yes)" yes
  ok "$on keeps stalling: deploys nothing" "$found" ""
done

echo "visual-report-deploy: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
