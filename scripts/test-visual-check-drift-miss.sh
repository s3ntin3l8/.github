#!/usr/bin/env bash
# Exercises visual-check.yml's cache-key step, restore conditions, `check` step and the `drift` job's verdict around a
# parent cache miss, and the narrowing of a pull request's check (`narrow-prs`) from the routes step to the `make`
# call, against a fake make and a fake gh. The steps are extracted from the YAML: a parent cache miss only happens on a
# consumer's default branch, and no run here has a consumer's demo. Needs PyYAML and jq.
#
# Usage: scripts/test-visual-check-drift-miss.sh
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0

python3 - "$ROOT/.github/workflows/visual-check.yml" "$TMP" <<'PY' || exit 1
import sys, yaml
jobs = yaml.safe_load(open(sys.argv[1]))["jobs"]
steps = jobs["visual-check"]["steps"]
check = next(s for s in steps if s.get("id") == "check")
narrow = next(s for s in steps if s.get("id") == "narrow")
report = next(s for s in steps if s.get("name") == "Comment the summary on the PR")
key = next(s for s in steps if s.get("id") == "base-key")
open(sys.argv[2] + "/key.sh", "w").write(key["run"])
# The two restore steps' `if:`, evaluated for every drift case: exactly one may run. Both would let the post step of
# `base-save` save a head-only render under the parent's key.
import itertools, re
names = ("Restore the base render", "Restore the parent's render", "Restore the base render for a narrowed check")
restore = [next(s for s in steps if s.get("name") == n) for n in names]
def runs(expr, values):
    e = expr.strip().removeprefix("${{").removesuffix("}}")
    for name, value in values.items():
        e = e.replace(name, repr(value))
    e = re.sub(r"!(?!=)", " not ", e.replace("&&", " and ").replace("||", " or "))
    return bool(eval(e.strip()))
# A narrowed check is a pull request's, so never a drift run.
cases = [(d, m, c, "") for d, m, c in itertools.product(("0", "1"), (False, True), ("", "false", "true"))]
cases += [("0", m, "", "assets") for m in (False, True)]
for drift, on_miss, changed, routes in cases:
    got = tuple(runs(s["if"], {"env.DRIFT": drift, "inputs.drift-on-miss": on_miss, "inputs.base-cache": True,
                               "steps.base-key.outputs.harness-changed": changed, "steps.narrow.outputs.routes": routes}) for s in restore)
    want_parent = drift == "1" and not on_miss and changed != "true"
    want = (not want_parent and not routes, want_parent, bool(routes))
    if got != want:
        sys.exit(f"FAIL: restore conditions for DRIFT={drift} drift-on-miss={on_miss} harness-changed={changed!r} routes={routes!r}: {got}, want {want}")
# The working-tree key's restore runs only when the keys differ, and the base is saved only after a full restore.
named = {s.get("name"): s for s in steps}
tree = named["Restore the base render made with this checkout's dependencies"]
pick = named["Pick the key to save the base render under"]
base_save = named["Save the base render"]
for cache, own, other in itertools.product((False, True), ("a", "b"), ("a",)):
    got = runs(tree["if"], {"inputs.base-cache": cache, "steps.base-key.outputs.key": own, "steps.base-key.outputs.tree-key": other})
    if got != (cache and own != other):
        sys.exit(f"FAIL: the working-tree restore for base-cache={cache} keys {own}/{other}: {got}")
for cache, outcome, routes in itertools.product((False, True), ("success", "skipped"), ("", "smoke")):
    got = runs(pick["if"], {"inputs.base-cache": cache, "steps.base.outcome": outcome, "inputs.routes": routes})
    if got != (cache and outcome == "success" and not routes):
        sys.exit(f"FAIL: the save key is picked only after the full restore of an unnarrowed check ({cache}, {outcome}, {routes!r})")
for k in ("", "k"):
    if runs(base_save["if"], {"steps.base-save.outputs.key": k}) != bool(k):
        sys.exit("FAIL: nothing is saved without a key")
# No status function in either `if:`, so GitHub adds success(): a failed job saves no base.
if any(re.search(r"(always|failure|cancelled|success)\(", s["if"]) for s in (pick, base_save)):
    sys.exit("FAIL: the base is saved only when the job succeeded so far")
order = [steps.index(s) for s in (key, tree, *restore, check, pick, base_save)]
if order != sorted(order) or restore[0].get("id") != "base" or tree.get("id") != "base-tree" or pick.get("id") != "base-save":
    sys.exit("FAIL: restore, check, pick, save, in that order, under those ids")
if pick["env"] != {"OWN_KEY": "${{ steps.base-key.outputs.key }}", "OWN_HIT": "${{ steps.base.outputs.cache-hit }}",
                   "TREE_KEY": "${{ steps.base-key.outputs.tree-key }}", "TREE_HIT": "${{ steps.base-tree.outputs.cache-hit }}"}:
    sys.exit("FAIL: the pick step's inputs")
if tree["with"]["key"] != "${{ steps.base-key.outputs.tree-key }}" or base_save["with"]["key"] != "${{ steps.base-save.outputs.key }}":
    sys.exit("FAIL: the cache keys")
if any(not s["uses"].startswith("actions/cache/restore@") for s in [tree, *restore]) or not base_save["uses"].startswith("actions/cache/save@"):
    sys.exit("FAIL: the base uses restore-only and save-only cache actions")
open(sys.argv[2] + "/pick.sh", "w").write(pick["run"])
# All the cache steps of a render use visual-kit's own folder under the check step's XDG_CACHE_HOME, and nothing wider.
save = next(s for s in steps if s.get("name") == "Save this commit's render as a base")
want_path = "${{ runner.temp }}/visual-kit-cache/visual-kit"
if check["env"]["XDG_CACHE_HOME"] + "/visual-kit" != want_path:
    sys.exit("FAIL: the cache path must be visual-kit's folder under the check step's XDG_CACHE_HOME")
for s in restore + [tree, save, base_save]:
    if s["with"]["path"] != want_path:
        sys.exit(f"FAIL: {s['name']!r} caches {s['with']['path']!r}, want {want_path!r}")
# A narrowed run restores the full render's key and never saves under it.
if not restore[2]["uses"].startswith("actions/cache/restore@") or restore[2]["with"] != restore[1]["with"]:
    sys.exit("FAIL: the narrowed restore must be restore-only, on the same key and path")
# Narrowing is opt-in, for pull requests only, and an explicit `routes` wins.
for event, on, explicit in itertools.product(("pull_request", "push", "pull_request_target", "workflow_dispatch"), (False, True), ("", "a")):
    got = runs(narrow["if"], {"inputs.narrow-prs": on, "inputs.routes": explicit, "github.event_name": event})
    if got != (on and not explicit and event == "pull_request"):
        sys.exit(f"FAIL: the routes step for {event} narrow-prs={on} routes={explicit!r}: {got}")
inputs = yaml.safe_load(open(sys.argv[1]))[True]["workflow_call"]["inputs"]
if inputs["narrow-prs"]["default"] is not False or inputs["smoke-routes"]["default"] != "":
    sys.exit("FAIL: narrowing must be off by default")
wiring = {"check ROUTES": (check["env"]["ROUTES"], "${{ steps.narrow.outputs.routes || inputs.routes }}"),
          "comment reason": (report["with"]["narrowed"], "${{ steps.narrow.outputs.reason }}"),
          "smoke-routes": (narrow["with"]["smoke-routes"], "${{ inputs.smoke-routes }}"),
          "harness base": (narrow["with"]["base-sha"], "${{ steps.fork.outputs.sha }}")}
for what, (got, want) in wiring.items():
    if got != want:
        sys.exit(f"FAIL: {what} is {got!r}, want {want!r}")
if inputs["repeat"]["default"] != 1 or jobs["visual-check"]["env"]["REPEAT_INPUT"] != "${{ inputs.repeat }}":
    sys.exit("FAIL: repeat defaults to 1 and reaches the check step")
upload = {s["with"]["name"]: s for s in steps if s.get("uses", "").startswith("actions/upload-artifact@")}
if upload["visual-check-report"]["with"]["path"] != "${{ inputs.report-path }}":
    sys.exit("FAIL: the report artifact must keep report-path as its only path")
det = upload["visual-check-determinism"]
if det["if"] != "${{ !cancelled() && steps.check.outputs.nondeterministic == 'true' }}" or det["with"]["path"] != "${{ steps.check.outputs.determinism-path }}" or det["with"]["retention-days"] != "${{ inputs.retention-days }}":
    sys.exit("FAIL: the determinism artifact is uploaded only when a capture differed")
if not narrow["continue-on-error"] or narrow["with"]["mode"] != "routes":
    sys.exit("FAIL: a failed routes step must not fail the check")
# The harness paths of the routes step are the cache key's.
import pathlib
want = re.search(r"paths=\((visual/[^\n]*?) \"\$\{extra\[@\]\}\"\)", key["run"]).group(1)
routes_sh = (pathlib.Path(sys.argv[1]).parents[1] / "actions/visual-check-comment/routes.sh").read_text()
if f"paths=({want})" not in routes_sh:
    sys.exit(f"FAIL: routes.sh and the cache key disagree on the harness paths ({want})")
open(sys.argv[2] + "/check.sh", "w").write(check["run"])
# The last rendered commit: restored before the cache key step, recorded only after the render was filed and saved.
named = {s.get("name"): s for s in steps}
tip_restore = named["Restore the last rendered commit"]
tip_note = named["Note the rendered commit"]
tip_save = named["Record the last rendered commit"]
order = [steps.index(s) for s in (tip_restore, key, check, save,
                                  next(s for s in steps if s.get("id") == "drift"), tip_note, tip_save)]
if order != sorted(order):
    sys.exit("FAIL: the recorded commit is restored before the key step, and written after the save and drift steps")
tip_key = "visual-kit-tip-${{ github.run_id }}-${{ github.run_attempt }}"
if not tip_restore["uses"].startswith("actions/cache/restore@") or not tip_save["uses"].startswith("actions/cache/save@"):
    sys.exit("FAIL: the recorded commit uses restore-only and save-only cache actions")
if tip_restore["with"] != {**tip_save["with"], "restore-keys": "visual-kit-tip-"} or tip_save["with"]["key"] != tip_key:
    sys.exit("FAIL: restore and save of the recorded commit must share path and per-run key")
if key["env"]["TIP_FILE"] != tip_save["with"]["path"] + "/sha":
    sys.exit("FAIL: the key step must read the file the record step saves")
for drift, cached, saved in itertools.product(("0", "1"), ("", "true"), ("success", "skipped", "failure")):
    values = {"cancelled()": False, "env.DRIFT": drift, "steps.check.outputs.head-cached": cached}
    saves = runs(save["if"], values)
    outcome = saved if saves else "skipped"
    noted = runs(tip_note["if"], {**values, "steps.save.outcome": outcome})
    if noted != (drift == "1" and cached == "true" and saved == "success"):
        sys.exit(f"FAIL: noting the rendered commit for DRIFT={drift} head-cached={cached!r} save={outcome}: {noted}")
    if runs(tip_save["if"], {"cancelled()": False, "steps.tip.outcome": "success" if noted else "skipped"}) != noted:
        sys.exit("FAIL: the record step must follow the note step")
open(sys.argv[2] + "/tip.sh", "w").write(tip_note["run"])
group = yaml.safe_load(open(sys.argv[1]))["concurrency"]
def group_of(event, attempt=1, run_id=1):
    # GitHub's && and || return an operand, as Python's and/or do.
    def value(m):
        py = m.group(1).replace("&&", " and ").replace("||", " or ")
        for name, v in (("github.event_name", repr(event)), ("github.run_attempt", str(attempt)), ("github.run_id", str(run_id)),
                        ("github.event.pull_request.number", "0" if event == "push" else "7"),
                        ("github.event.issue.number", "0"), ("github.repository", "'o/r'"), ("github.ref", "'refs/heads/main'")):
            py = py.replace(name, v)
        return str(eval(py, {"format": lambda f, *a: f.format(*a)}))
    return re.sub(r"\$\{\{ (.*?) \}\}", value, group["group"])
pushed = "visual-check-o/r-refs/heads/main"
for got, want in ((group_of("push", run_id=1), pushed + "-push"), (group_of("push", run_id=2), pushed + "-push"),
                  (group_of("push", attempt=2, run_id=1), pushed + "-rerun-1"),
                  (group_of("workflow_dispatch"), "visual-check-o/r-7"),
                  (group_of("pull_request", attempt=2), "visual-check-o/r-7")):
    if got != want:
        sys.exit(f"FAIL: concurrency group {got!r}, want {want!r}: pushes share one, a re-run of one stays out of it")
if group["cancel-in-progress"] != "${{ github.event_name != 'push' }}":
    sys.exit("FAIL: a running push check is never cancelled, a pull request's is")
if group["queue"] != "${{ github.event_name == 'push' && 'max' || 'single' }}":
    sys.exit("FAIL: pushes wait their turn, and GitHub rejects `queue: max` where cancel-in-progress is true")
# A push that a newer one overtook renders nothing, and no job behind it runs or fails; an unknown answer renders.
newest = jobs["newest"]
for event, attempt, ref in itertools.product(("push", "pull_request"), (1, 2), ("refs/heads/main", "refs/tags/v1")):
    got = eval(newest["if"][4:-3].replace("&&", "and").replace("github.event_name", repr(event)).replace("github.run_attempt", str(attempt))
               .replace("github.ref", repr(ref)), {"startsWith": str.startswith})
    if got != (event == "push" and attempt == 1 and ref == "refs/heads/main"):
        sys.exit(f"FAIL: the newest job for {event} attempt {attempt} {ref}: {got}")
def job_runs(name, event, superseded, result, release=False):
    values = {"always()": True, "cancelled()": False, "needs.newest.outputs.superseded": superseded, "needs.visual-check.result": result,
              "inputs.pages": True, "inputs.drift-check": True, "inputs.base-cache": True, "inputs.health-gate": True,
              "github.event_name": event, "github.event.pull_request.user.login": "github-actions[bot]" if release else "me",
              "github.event.pull_request.head.repo.full_name": "o/r", "github.repository": "o/r",
              "github.head_ref": "release-please--main" if release else "fix"}
    e = " ".join(jobs[name]["if"].split()).removeprefix("${{").removesuffix("}}")
    e = re.sub(r"startsWith\((.*?), (.*?)\)", r"\1.startswith(\2)", e)
    return runs(e, values)
for event, superseded, release in (("push", "", False), ("push", "true", False), ("pull_request", "", False), ("pull_request", "", True)):
    want = superseded != "true" and not release
    if job_runs("visual-check", event, superseded, "", release) != want:
        sys.exit(f"FAIL: visual-check for {event} superseded={superseded!r} release={release}")
    for name in ("publish", "drift", "health"):
        got = job_runs(name, event, superseded, "success" if want else "skipped", release)
        if got != (want and (name != "drift" or event == "push")):
            sys.exit(f"FAIL: {name} for {event} superseded={superseded!r} release={release}: {got}")
for name in ("publish", "drift", "health"):
    if not job_runs(name, "push", "", "failure"):
        sys.exit(f"FAIL: {name} must still run after a failed check")
if jobs["visual-check"]["needs"] != "newest" or newest["outputs"]["superseded"] != "${{ steps.tip.outputs.superseded }}":
    sys.exit("FAIL: visual-check must read the newest job's answer")
open(sys.argv[2] + "/newest.sh", "w").write(newest["steps"][0]["run"])
verdict = next(s for s in jobs["drift"]["steps"] if s.get("name") == "Drift verdict")
open(sys.argv[2] + "/verdict.sh", "w").write(verdict["run"])
outputs = jobs["visual-check"]["outputs"]
for name, got, want in (("NO_BASE", outputs["drift-base-unavailable"], "${{ steps.drift.outputs.base-unavailable }}"),
                        ("FILED", outputs["drift-head-filed"], "${{ steps.check.outputs.head-cached }}"),
                        ("NO_BASE env", verdict["env"]["NO_BASE"], "${{ needs.visual-check.outputs.drift-base-unavailable }}"),
                        ("FILED env", verdict["env"]["FILED"], "${{ needs.visual-check.outputs.drift-head-filed }}")):
    if got != want:
        sys.exit(f"FAIL: {name} is {got!r}, want {want!r}")
action = yaml.safe_load((pathlib.Path(sys.argv[1]).parents[1] / "actions/visual-check-comment/action.yml").read_text())
if action["outputs"]["base-unavailable"]["value"] != "${{ steps.comment.outputs.base-unavailable }}":
    sys.exit("FAIL: the action must pass base-unavailable on")
health = jobs["health"]["steps"]
if health[0].get("continue-on-error") is not True:
    sys.exit("FAIL: a missing report must reach the health script's own error")
open(sys.argv[2] + "/health.sh", "w").write(health[1]["run"])
PY

# The fake make logs its arguments, writes a report and, unless NO_FILE is set, visual-kit's `cached-head` marker.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/make" <<'MAKE'
#!/usr/bin/env bash
echo "$* CACHE_HEAD=${CACHE_HEAD:-}" >> "$STATE/make"
mkdir -p visual/.out/check/report
echo '## Visual check' > visual/.out/check/report/summary.md
[ -z "${HEALTH_OK:-}" ] || echo "{\"health\":{\"ok\":$HEALTH_OK}}" > visual/.out/check/report/summary.json
if [ -n "${DETERMINISM:-}" ]; then
  mkdir -p visual/.out/check/determinism-2
  echo "$DETERMINISM" > visual/.out/check/determinism-2/summary.json
fi
[ -n "${NO_FILE:-}" ] || git rev-parse HEAD > visual/.out/check/cached-head
exit "${MAKE_RC:-0}"
MAKE
chmod +x "$TMP/bin/make"

git init -q "$TMP/repo"
git -C "$TMP/repo" -c user.name=t -c user.email=t@example.invalid commit -q --allow-empty -m one

# run <name> [VAR=value…]: the check step as the workflow runs it (bash -e).
run() {
  export STATE="$TMP/$1"; shift
  mkdir -p "$STATE"; : > "$STATE/out"; : > "$STATE/summary"
  rm -rf "$TMP/repo/visual"
  (cd "$TMP/repo" && env PATH="$TMP/bin:$PATH" DRIFT=1 PARENT_MISSED=0 PARENT=parentsha BASE_REF=main TARGET=visual-check \
    ROUTES= HEALTH_GATE=0 REPEAT_INPUT=1 REPORT_PATH=visual/.out/check/report RUNNER_TEMP="$STATE" GITHUB_OUTPUT="$STATE/out" \
    GITHUB_STEP_SUMMARY="$STATE/summary" "$@" bash --noprofile --norc -eo pipefail "$TMP/check.sh" > "$STATE/stdout" 2>&1)
  echo $? > "$STATE/rc"
}
check() {
  local name=$1; shift
  if "$@"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL: $name"; sed 's/^/    /' "$STATE/stdout" "$STATE/out" 2>/dev/null; fi
}
out() { grep -qx -- "$1" "$STATE/out"; }
noout() { ! grep -q -- "^$1=" "$STATE/out"; }
made() { grep -qx -- "visual-check $1" "$STATE/make"; }
noted() { grep -q -- "$1" "$TMP/repo/visual/.out/check/report/summary.md" && grep -q -- "$1" "$STATE/summary"; }

run miss PARENT_MISSED=1
check "miss: checks HEAD against itself and files it" made "BASE=HEAD CACHE_HEAD=1"
check "miss: head only" out "head-only=true"
check "miss: unchecked" out "drift-unchecked=true"
check "miss: the report and job summary say so" noted "Drift not checked: the parent's render was not cached"

run miss-failed PARENT_MISSED=1 MAKE_RC=2
check "miss, failed render: fails" grep -qx 2 "$STATE/rc"
check "miss, failed render: no verdict" noout drift-unchecked

run miss-unfiled PARENT_MISSED=1 NO_FILE=1
check "miss, nothing filed: not the recoverable kind" noout drift-unchecked
check "miss, nothing filed: says why" noted "did not file its own render"

run hit
check "hit: compares with the parent" made "BASE=parentsha CACHE_HEAD=1"
check "hit: judged as before" noout head-only
check "hit: no note" bash -c "! grep -q 'Drift not checked' '$STATE/summary'"

run pr DRIFT=0 PARENT=
check "no drift: compares with the base branch" made "BASE=origin/main CACHE_HEAD="

# verdict <name> [VAR=value…]: the drift job's step.
verdict() {
  export STATE="$TMP/verdict-$1"; shift
  mkdir -p "$STATE"
  env UNCHECKED= NO_BASE= FILED= JUDGED= DRIFT= SCENES= GITHUB_STEP_SUMMARY="$STATE/summary" "$@" bash -eo pipefail "$TMP/verdict.sh" > "$STATE/stdout" 2>&1
  echo $? > "$STATE/rc"
}
verdict unchecked UNCHECKED=true
check "verdict: an expected miss passes" grep -qx 0 "$STATE/rc"
check "verdict: with a warning, never 'no drift'" grep -q "::warning::Drift not checked" "$STATE/stdout"
verdict none
check "verdict: nothing judged fails" grep -qx 1 "$STATE/rc"
verdict clean JUDGED=true DRIFT=false
check "verdict: no drift passes" grep -qx 0 "$STATE/rc"
verdict drifted JUDGED=true DRIFT=true SCENES=a
check "verdict: drift fails" grep -qx 1 "$STATE/rc"

verdict nobase-filed NO_BASE=true FILED=true
check "verdict: a compared commit that does not start passes" grep -qx 0 "$STATE/rc"
check "verdict: with its warning" grep -q "::warning::Drift not checked: the compared commit does not start" "$STATE/stdout"
verdict nobase-unfiled NO_BASE=true
check "verdict: does not start and nothing filed fails" grep -qx 1 "$STATE/rc"
check "verdict: with an error" grep -q "::error::" "$STATE/stdout"

# health <name> <summary.json or -> [VAR=value…]: the health job's script on that report.
health() {
  export STATE="$TMP/health-$1"
  mkdir -p "$STATE/report"
  if [ "$2" != - ]; then echo "$2" > "$STATE/report/summary.json"; fi
  shift 2
  (cd "$STATE" && env HEAD_ONLY= GITHUB_STEP_SUMMARY="$STATE/summary" "$@" bash --noprofile --norc -eo pipefail "$TMP/health.sh" > "$STATE/stdout" 2>&1)
  echo $? > "$STATE/rc"
}
said() { grep -qF -- "$1" "$STATE/stdout"; }
health nobase '{"base":{"available":false},"health":{"ok":true}}'
check "health, no base: passes" grep -qx 0 "$STATE/rc"
check "health, no base: says not compared" said "Not compared: the merge base does not start, so no finding can count as new"
check "health, no base: never claims no new errors" bash -c "! grep -q 'No new console errors' '$STATE/stdout'"
for base in '' '"base":{"available":true},'; do
  health compared "{$base\"health\":{\"ok\":true}}"
  check "health, compared ($base): passes as before" grep -qx 0 "$STATE/rc"
  check "health, compared ($base): the same line" said "No new console errors or serious/critical axe nodes."
done
health noreport -
check "health, no report: fails" grep -qx 1 "$STATE/rc"
check "health, no report: points to the visual-check job" said "(see the visual-check job)"

# The cache-key step: is this commit's harness the parent's?
K="$TMP/keys"
git init -q "$K"
g() { git -C "$K" -c user.name=t -c user.email=t@example.invalid "$@"; }
commit() { mkdir -p "$K/$(dirname "$1")"; printf '%s\n' "$2" > "$K/$1"; g add -A; g commit -q -m "$1"; }
commit visual/scenes.json '{"baseHarness":["scripts/demo"],"cacheKeyFiles":["package-lock.json"]}'
commit package-lock.json one
commit scripts/demo/seed.sh one
commit app.js one
# key <name> [VAR=value…]: the step on the repo's current HEAD.
key() {
  export STATE="$TMP/key-$1"; shift
  mkdir -p "$STATE"; : > "$STATE/out"
  g update-ref refs/remotes/origin/main HEAD
  (cd "$K" && env DRIFT=1 BEFORE= BASE_REF=main TIP_FILE="$STATE/tip" GITHUB_OUTPUT="$STATE/out" RUNNER_TEMP="$STATE" "$@" \
    bash --noprofile --norc -eo pipefail "$TMP/key.sh" > "$STATE/stdout" 2>&1)
  echo $? > "$STATE/rc"
}
keys_ok() {
  grep -qx 0 "$STATE/rc" && grep -qEx "key=visual-kit-base-[0-9a-f]{40}-[0-9a-f]{16}" "$STATE/out" &&
    grep -qEx "tree-key=visual-kit-base-[0-9a-f]{40}-[0-9a-f]{16}" "$STATE/out" &&
    grep -qEx "head-key=visual-kit-base-[0-9a-f]{40}-[0-9a-f]{16}" "$STATE/out"
}
commit app.js two
key app
check "key: an unrelated change keeps the harness" out "harness-changed=false"
check "key: the keys keep their format" keys_ok
commit package-lock.json two
key lockfile
check "key: a cacheKeyFiles change" out "harness-changed=true"
commit scripts/demo/seed.sh two
key harness
check "key: a change inside a baseHarness folder" out "harness-changed=true"
# visual/covers.json only picks a narrowed check's scenes: not part of the harness, even below a listed directory.
commit visual/scenes.json '{"baseHarness":["scripts/demo","visual"],"cacheKeyFiles":["package-lock.json"]}'
key dir
plain_key=$(sed -n 's/^key=visual-kit-base-[0-9a-f]*-//p' "$STATE/out")
commit visual/covers.json '{"a":["app.js"]}'
key covers
check "key: covers.json is no harness change" out "harness-changed=false"
check "key: nor part of the cache key" grep -qx "key=visual-kit-base-[0-9a-f]*-$plain_key" "$STATE/out"
commit visual/scenes.json '{"baseHarness":["scripts/demo"],"cacheKeyFiles":["package-lock.json"],"x":1}'
key scenes
check "key: a scenes.json change" out "harness-changed=true"
before=$(g rev-parse HEAD)
commit package-lock.json three
commit app.js three
key tip
check "key: compared with the parent" out "harness-changed=false"
key push BEFORE="$before"
check "key: a multi-commit push is compared with where it started" out "harness-changed=true"
key pr DRIFT=0
check "key: no drift, nothing to compare" noout harness-changed

# The last rendered commit. A, B, C merged in a row: B's run was dropped, so C is compared with A, not with B.
based_on() { keys_ok && grep -qx -- "base=$1" "$STATE/out" && grep -q -- "^key=visual-kit-base-$1-" "$STATE/out"; }
g reset -q --hard HEAD
a=$(g rev-parse HEAD)
commit package-lock.json four
b=$(g rev-parse HEAD)
commit app.js four
printf '%s\n' "$a" > "$TMP/tip"
key recorded BEFORE="$b" TIP_FILE="$TMP/tip"
check "key: compared with the recorded commit" based_on "$a"
check "key: harness-changed follows from it" out "harness-changed=true"
key unrecorded BEFORE="$b"
check "key: no recorded commit falls back to before" based_on "$b"
check "key: and so does harness-changed" out "harness-changed=false"
side=$(g commit-tree -p "$a" -m side "$a^{tree}")
for bad in "$side" 0123456789012345678901234567890123456789 "$(g rev-parse HEAD)" 'HEAD~2' "$a; touch $TMP/pwned" ''; do
  printf '%s\n' "$bad" > "$TMP/tip"
  key unusable BEFORE="$b" TIP_FILE="$TMP/tip"
  check "key: a recorded '$bad' falls back to before" based_on "$b"
done
check "key: the recorded value is never run" test ! -e "$TMP/pwned"
# A re-run of an older commit: the recorded one is newer, so not an ancestor.
tip=$(g rev-parse HEAD)
g checkout -q "$b"
printf '%s\n' "$tip" > "$TMP/tip"
key rerun BEFORE="$a" TIP_FILE="$TMP/tip"
check "key: a re-run of an older commit falls back to before" based_on "$a"
# What the note step writes is what the key step reads.
(cd "$K" && RUNNER_TEMP="$TMP/noted" bash -eo pipefail "$TMP/tip.sh")
check "tip: the rendered commit is written" grep -qx "$b" "$TMP/noted/visual-kit-tip/sha"

# ── The base's own key and the working-tree key ──────────────────────────────
K="$TMP/own-keys"
git init -q "$K"
commit visual/scenes.json '{"baseHarness":["scripts/demo"],"cacheKeyFiles":["package-lock.json","new.lock","scripts/demo/deps.txt","deps"]}'
commit package-lock.json one
commit scripts/demo/deps.txt one
commit deps/a.txt one
commit app.js one
main=$(g rev-parse HEAD)
val() { sed -n "s/^$1=//p" "$STATE/out"; }
# The key step as it was before this change, on the checkout: the merge base plus this checkout's blobs.
old_key() {
  printf 'visual-kit-base-%s-%s' "$main" "$(g ls-files -s -- visual/scenes.json visual/hooks.mjs visual/host-hooks.sh visual/Dockerfile \
    scripts/demo package-lock.json new.lock scripts/demo/deps.txt deps ':(exclude)visual/covers.json' | sha256sum | cut -c1-16)"
}
# The `head-key` of a push run on the merge base.
key base-push BEFORE=
pushed_key=$(val head-key)
# pull <name>: the key step on a pull request whose commits follow `main`.
pull() {
  export STATE="$TMP/key-$1"
  mkdir -p "$STATE"; : > "$STATE/out"
  g update-ref refs/remotes/origin/main "$main"
  (cd "$K" && env DRIFT=0 BEFORE= BASE_REF=main TIP_FILE="$STATE/tip" GITHUB_OUTPUT="$STATE/out" RUNNER_TEMP="$STATE" \
    bash --noprofile --norc -eo pipefail "$TMP/key.sh" > "$STATE/stdout" 2>&1)
  echo $? > "$STATE/rc"
}
branch() { g reset -q --hard "$main"; }
own_is_base() { keys_ok && [ "$(val key)" = "$pushed_key" ] && [ "$(val tree-key)" = "$(old_key)" ] && [ "$(val key)" != "$(val tree-key)" ]; }

branch; commit app.js two; pull same
check "own key: no listed path changed, both keys as before" test "$(val key) $(val tree-key)" = "$(old_key) $(old_key)"
check "own key: which is the base's head-key" test "$(val key)" = "$pushed_key"
branch; commit package-lock.json two; pull lock
check "own key: a lockfile change finds the base's push render" own_is_base
check "own key: the checkout is left alone" test -z "$(g status --porcelain)"
branch; commit deps/a.txt two; commit deps/b.txt one; pull dir
check "own key: a cacheKeyFiles folder" own_is_base
branch; g rm -q package-lock.json; g commit -q -m rm; pull gone
check "own key: a cacheKeyFiles path only in the base" own_is_base
branch; commit new.lock one; pull added
check "own key: a cacheKeyFiles path only in the pull request" own_is_base
for path in visual/scenes.json scripts/demo/seed.sh scripts/demo/deps.txt; do
  branch; commit package-lock.json two
  if [ "$path" = visual/scenes.json ]; then commit "$path" "$(jq -c '.x = 1' "$K/$path")"; else commit "$path" two; fi
  pull "harness-${path##*/}"
  check "own key: a $path change is not the base's render" test "$(val key)" != "$pushed_key"
done
branch; commit scripts/demo/deps.txt two; pull covered
check "own key: a cacheKeyFiles path under baseHarness counts with the pull request's content" test "$(val key)" = "$(val tree-key)"

# The key the base is saved under.
# pick <name> <base-deps or -> [VAR=value…]
pick() {
  export STATE="$TMP/pick-$1"
  mkdir -p "$STATE/visual/.out/check/report"; : > "$STATE/out"
  if [ "$2" != - ]; then printf '%s\n' "$2" > "$STATE/visual/.out/check/base-deps"; fi
  shift 2
  (cd "$STATE" && env OWN_KEY=own-k OWN_HIT=false TREE_KEY=tree-k TREE_HIT=false REPORT_PATH=visual/.out/check/report \
    GITHUB_OUTPUT="$STATE/out" "$@" bash --noprofile --norc -eo pipefail "$TMP/pick.sh" > "$STATE/stdout" 2>&1)
  echo $? > "$STATE/rc"
}
saved() { grep -qx 0 "$STATE/rc" && [ "$(cat "$STATE/out")" = "${1:+key=$1}" ]; }
pick own own
check "save: own dependencies" saved own-k
pick tree working-tree
check "save: the pull request's dependencies" saved tree-k
pick missing -
check "save: an older visual-kit writes no file" saved tree-k
pick other owned
check "save: anything else is working-tree" saved tree-k
pick own-hit own OWN_HIT=true
check "save: own, restored by an exact hit" saved
pick tree-hit working-tree TREE_HIT=true
check "save: working-tree, restored by an exact hit" saved
pick own-other-hit own TREE_HIT=true
check "save: own, though the other key hit" saved own-k
pick tree-other-hit - OWN_HIT=true
check "save: working-tree, though the own key hit" saved tree-k
pick one - TREE_KEY=own-k TREE_HIT=
check "save: one key" saved own-k
pick one-hit - TREE_KEY=own-k OWN_HIT=true TREE_HIT=
check "save: one key, exact hit" saved
mkdir -p "$TMP/pick-nobase/visual/.out/check/report"
echo '{"base":{"available":false}}' > "$TMP/pick-nobase/visual/.out/check/report/summary.json"
pick nobase -
check "save: nothing for a merge base that does not start" saved
# summary <name> <json>: a report in place before the pick step.
summary() { mkdir -p "$TMP/pick-$1/visual/.out/check/report"; echo "$2" > "$TMP/pick-$1/visual/.out/check/report/summary.json"; }
summary noshots '{"base":{"available":true},"total":2,"new":2}'
pick noshots -
check "save: nothing for a base that rendered no shot" saved
summary somenew '{"base":{"available":true},"total":2,"new":1}'
pick somenew -
check "save: a base with some shots" saved tree-k
# A leftover `base-deps` of an earlier run does not count.
mkdir -p "$TMP/repo/visual/.out/check"
export STATE="$TMP/leftover-deps"; mkdir -p "$STATE"; : > "$STATE/out"; : > "$STATE/summary"
echo own > "$TMP/repo/visual/.out/check/base-deps"
(cd "$TMP/repo" && env PATH="$TMP/bin:$PATH" DRIFT=0 PARENT= BASE_REF=main TARGET=visual-check ROUTES= HEALTH_GATE=0 REPEAT_INPUT=1 \
  REPORT_PATH=visual/.out/check/report RUNNER_TEMP="$STATE" GITHUB_OUTPUT="$STATE/out" GITHUB_STEP_SUMMARY="$STATE/summary" \
  bash --noprofile --norc -eo pipefail "$TMP/check.sh" > "$STATE/stdout" 2>&1)
echo $? > "$STATE/rc"
check "leftover base-deps: deleted before the run" bash -c "grep -qx 0 '$STATE/rc' && test ! -e '$TMP/repo/visual/.out/check/base-deps'"

# ── narrow-prs: the routes step (comment.sh MODE=routes), then the check step with what it wrote ────────────
cat > "$TMP/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$*" in
  "pr view "*"--json body"*) cat "$STATE/pr_body" 2>/dev/null || exit 1 ;;
  "pr view "*"--json closingIssuesReferences"*) [ -e "$STATE/closes-denied" ] && exit 1; cat "$STATE/closes" 2>/dev/null; true ;;
  "issue view "*) cat "$STATE/issue-$3" 2>/dev/null || exit 1 ;;
  *) echo "UNEXPECTED gh $*" >&2; exit 1 ;;
esac
GH
chmod +x "$TMP/bin/gh"
N="$TMP/narrow"
git init -q "$N"
n() { git -C "$N" -c user.name=t -c user.email=t@example.invalid "$@"; }
put() { mkdir -p "$N/$(dirname "$1")"; printf '%s\n' "$2" > "$N/$1"; n add -A; n commit -q -m "$1"; }
SCENES='{"baseHarness":["scripts/demo"],"cacheKeyFiles":["package-lock.json"],"scenes":[
  {"name":"assets-grid","path":"/assets?view=grid","tags":["check"]},
  {"name":"assets","path":"/assets"},
  {"name":"asset-detail","path":"/assets/7","tags":["check","audit"]},
  {"name":"settings","path":"/settings"},
  {"name":"landing","path":"/","tags":["presentation"]},
  {"name":"loop-only","path":"/loop","stills":false}]}'
put visual/scenes.json "$SCENES"
put package-lock.json one
put scripts/demo/seed.sh one
put app.js one
FORK_POINT=$(n rev-parse HEAD)
put app.js two
APP=$(n rev-parse HEAD)

# setup <name>: a fresh state whose PR closes #123, which expects assets-grid.
setup() {
  export STATE="$TMP/narrow-$1"
  rm -rf "$STATE"; mkdir -p "$STATE"
  n reset -q --hard "$APP"
  echo 'Closes #123' > "$STATE/pr_body"
  echo 123 > "$STATE/closes"
  echo 'Spec. <!-- visual-expect: assets-grid -->' > "$STATE/issue-123"
}
# narrow [VAR=value…]: the routes step, then the check step with its `routes` output, as the workflow chains them.
narrow() {
  : > "$STATE/out"; : > "$STATE/summary"; : > "$STATE/make"; rm -rf "$N/visual/.out"
  (cd "$N" && env PATH="$TMP/bin:$PATH" MODE=routes REPO=o/r PR=7 PR_BODY= BASE_SHA="$FORK_POINT" FORK=false \
    SMOKE_ROUTES=assets,asset-detail GITHUB_OUTPUT="$STATE/out" GITHUB_STEP_SUMMARY="$STATE/summary" "$@" \
    bash "$ROOT/.github/actions/visual-check-comment/comment.sh" > "$STATE/stdout" 2>&1)
  local rc=$? routes
  routes=$(sed -n 's/^routes=//p' "$STATE/out")
  [ "$rc" = 0 ] && (cd "$N" && env PATH="$TMP/bin:$PATH" DRIFT=0 PARENT_MISSED=0 PARENT= BASE_REF=main TARGET=visual-check \
    ROUTES="$routes" HEALTH_GATE=0 REPEAT_INPUT=1 REPORT_PATH=visual/.out/check/report RUNNER_TEMP="$STATE" GITHUB_OUTPUT="$STATE/check-out" \
    GITHUB_STEP_SUMMARY="$STATE/check-summary" bash --noprofile --norc -eo pipefail "$TMP/check.sh" >> "$STATE/stdout" 2>&1)
  echo $? > "$STATE/rc"
}
narrowed() { grep -qx 0 "$STATE/rc" && made "BASE=origin/main ROUTES=$1 CACHE_HEAD="; }
# everything <reason>: make got no ROUTES, and the log says why.
everything() { grep -qx 0 "$STATE/rc" && made "BASE=origin/main CACHE_HEAD=" && grep -qF -- "Rendering all scenes: $1" "$STATE/stdout" && ! grep -q '^reason=' "$STATE/out"; }

setup issue; narrow
check "narrow: the closing issue's scenes, then the smoke set" narrowed assets-grid,assets,asset-detail
check "narrow: logs the decision" grep -qF "Narrowed to 3 scene(s) from the visual-expect of #123 + smoke" "$STATE/stdout"
check "narrow: and in the job summary" grep -q "Narrowed to 3" "$STATE/summary"
check "narrow: hands the reason to the comment" out "reason=the visual-expect of #123 + smoke"

setup body; printf '<!-- visual-expect: settings -->\nthen\n<!-- visual-expect: assets-grid -->\n' > "$STATE/pr_body"; narrow SMOKE_ROUTES=
check "narrow: the PR body beats the issue, and only its first marker line counts" narrowed settings

# `marker` is the report's (grep -m1): every marker on the first matching line, so routes and comment read the same.
setup oneline; echo '<!-- visual-expect: settings --> then <!-- visual-expect: assets-grid -->' > "$STATE/pr_body"; narrow SMOKE_ROUTES=
check "narrow: two markers on one line, as the report reads them" narrowed settings,assets-grid

setup event-body; rm "$STATE/pr_body"; narrow PR_BODY='<!-- visual-expect: settings -->' SMOKE_ROUTES=
check "narrow: the event's body when the live one cannot be read" narrowed settings

setup dedup; echo '<!-- visual-expect: asset-detail, assets-grid,asset-detail -->' > "$STATE/pr_body"; narrow SMOKE_ROUTES=' asset-detail , settings '
check "narrow: marker order, no duplicates" narrowed asset-detail,assets-grid,settings

setup none; echo '<!-- visual-expect: none -->' > "$STATE/pr_body"; narrow
check "narrow: none renders the smoke set" narrowed assets,asset-detail

setup none-nosmoke; echo '<!-- visual-expect: none -->' > "$STATE/pr_body"; narrow SMOKE_ROUTES=
check "narrow: none without a smoke set renders everything" everything "the visual-expect of the PR expects no change"

setup path; narrow SMOKE_ROUTES=/assets/
check "narrow: a smoke path" narrowed assets-grid,/assets/
check "narrow: a path counts the scenes below it" grep -qF "Narrowed to 3 scene(s)" "$STATE/stdout"

setup badsmoke; narrow SMOKE_ROUTES='assets,landing,"; rm -rf x'
check "narrow: a smoke entry matching no check scene is dropped" narrowed assets-grid,assets
check "narrow: with a warning" grep -qF "::warning::smoke-routes entry 'landing'" "$STATE/stdout"

setup nomarker; echo 'No marker here.' > "$STATE/issue-123"; narrow
check "narrow: no marker" everything "no visual-expect marker"

setup empty; echo '<!-- visual-expect: -->' > "$STATE/pr_body"; narrow
check "narrow: an empty marker" everything "the visual-expect of the PR names no scene"

for name in typo landing loop-only '/assets' 'a$(id)'; do
  setup unknown; echo "<!-- visual-expect: assets, $name -->" > "$STATE/pr_body"; narrow
  check "narrow: '$name' is not a check scene" everything '`'
done
check "narrow: an unsafe word is printed harmless" bash -c "! grep -qF '\$(' '$STATE/stdout'"

setup unreadable; rm "$STATE/issue-123"; narrow
check "narrow: an unreadable issue" everything "could not read #123"
setup denied; touch "$STATE/closes-denied"; narrow
check "narrow: unreadable closing issues" everything "could not read the issues this PR closes"

setup fork; narrow FORK=true
check "narrow: a fork" everything "the pull request comes from a fork"
setup nofork; narrow BASE_SHA=
check "narrow: no fork point" everything "the fork point is unknown"
setup badfork; narrow BASE_SHA=0123456789012345678901234567890123456789
check "narrow: a diff that fails" everything "the harness could not be compared"

for path in visual/hooks.mjs visual/host-hooks.sh visual/Dockerfile package-lock.json scripts/demo/seed.sh; do
  setup harness; put "$path" changed; narrow
  check "narrow: the PR changes $path" everything "the pull request changes the render harness"
done
setup scenes; put visual/scenes.json "${SCENES/settings\"/prefs\"}"; narrow
check "narrow: the PR renames a scene in visual/scenes.json" everything "a check scene was removed or renamed in visual/scenes.json"

# A selected serial scene brings the serial check scenes before it. On a fork point of its own, so that the new
# scenes.json is not the pull request's harness change.
SERIAL='{"scenes":[
  {"name":"first","path":"/cases/1","serial":true},
  {"name":"plain","path":"/plain"},
  {"name":"audit-only","path":"/a","serial":true,"tags":["audit"]},
  {"name":"loop-only","path":"/l","serial":true,"stills":false},
  {"name":"second","path":"/cases/2","serial":true},
  {"name":"third","path":"/cases/3","serial":true},
  {"name":"later","path":"/cases/4","serial":true},
  {"name":"last-plain","path":"/z","serial":false}]}'
n reset -q --hard "$APP"
put visual/scenes.json "$SERIAL"
FORK_POINT=$(n rev-parse HEAD)
put app.js three
APP=$(n rev-parse HEAD)
# expect <name> <marker> [VAR=value…]
expect() { setup "serial-$1"; echo "<!-- visual-expect: $2 -->" > "$STATE/pr_body"; shift 2; narrow SMOKE_ROUTES= "$@"; }

expect named third
check "serial: the earlier serial check scenes render too, not the later one" narrowed third,first,second
check "serial: the log names them" grep -qF "Narrowed to 3 scene(s) from the visual-expect of the PR + 2 earlier serial scene(s) (first, second): ROUTES=third,first,second" "$STATE/stdout"
check "serial: and the job summary" grep -qF "2 earlier serial scene(s) (first, second)" "$STATE/summary"
check "serial: the comment is told" out "reason=the visual-expect of the PR + earlier serial scenes"

expect none plain,last-plain
check "serial: non-serial scenes are unchanged" narrowed plain,last-plain
check "serial: same log line" grep -qx "visual-check-comment: Narrowed to 2 scene(s) from the visual-expect of the PR: ROUTES=plain,last-plain" "$STATE/stdout"
check "serial: same reason" out "reason=the visual-expect of the PR"

expect first first
check "serial: the first serial scene brings none" narrowed first

expect two later,second
check "serial: up to the last selected one" narrowed later,second,first,third

expect smoke third SMOKE_ROUTES=first
check "serial: a predecessor in the smoke set is not added twice" narrowed third,first,second
check "serial: nor counted twice" grep -qF "Narrowed to 3 scene(s) from the visual-expect of the PR + smoke + 1 earlier serial scene(s) (second)" "$STATE/stdout"

expect smoke-path none SMOKE_ROUTES=/cases/3
check "serial: a scene selected by a smoke path brings them too" narrowed /cases/3,first,second

n reset -q --hard "$APP"
put visual/scenes.json '{"scenes":[{"name":"a,b","path":"/a","serial":true},{"name":"c","path":"/c","serial":true}]}'
FORK_POINT=$(n rev-parse HEAD)
APP=$FORK_POINT
expect unsafe c
check "serial: an earlier scene that ROUTES cannot name" everything 'the earlier serial scene `a?b` cannot be named in ROUTES'

# narrow-prs off, or an explicit `routes`: the step is skipped (conditions above), so its output is empty.
setup off
: > "$STATE/out"
(cd "$N" && env PATH="$TMP/bin:$PATH" DRIFT=0 PARENT= BASE_REF=main TARGET=visual-check ROUTES=settings HEALTH_GATE=0 REPEAT_INPUT=1 \
  REPORT_PATH=visual/.out/check/report RUNNER_TEMP="$STATE" GITHUB_OUTPUT="$STATE/out" GITHUB_STEP_SUMMARY="$STATE/summary" \
  bash --noprofile --norc -eo pipefail "$TMP/check.sh" > "$STATE/stdout" 2>&1)
check "narrow off: an explicit routes input reaches make as before" made "BASE=origin/main ROUTES=settings CACHE_HEAD="

# ── repeat: the determinism self-check ───────────────────────────────────────
rep() { run "$1" DRIFT=0 PARENT= REPEAT_INPUT="${2}" "${@:3}"; }
rc_is() { grep -qx "$1" "$STATE/rc"; }
CHANGED='{"entries":[{"file":"a.desktop.light.png","result":"changed"},{"file":"b.desktop.light.png","result":"same"}]}'
SAME='{"entries":[{"file":"a.desktop.light.png","result":"same"}]}'

rep repeat-one 1
check "repeat 1: make's arguments are unchanged" made "BASE=origin/main CACHE_HEAD="
rep repeat-two 2
check "repeat 2: REPEAT reaches make" made "BASE=origin/main REPEAT=2 CACHE_HEAD="
rep repeat-all 2 ROUTES=settings HEALTH_GATE=1
check "repeat 2: next to ROUTES and HEALTH_GATE" made "BASE=origin/main ROUTES=settings HEALTH_GATE=1 REPEAT=2 CACHE_HEAD="

rep unstable 2 MAKE_RC=2 DETERMINISM="$CHANGED"
check "unstable: fails" rc_is 2
check "unstable: the summary names the file" grep -qF -- '- `a.desktop.light.png`: changed' "$STATE/summary"
check "unstable: and not the identical one" bash -c "! grep -q 'b.desktop' '$STATE/summary'"
check "unstable: heading" grep -qx "## Not deterministic" "$STATE/summary"
check "unstable: annotation" grep -q "^::error::Not deterministic" "$STATE/stdout"
check "unstable: asks for the upload" out "nondeterministic=true"
check "unstable: of the determinism folders" out 'determinism-path=visual/.out/check/determinism-\*'
rep unstable-rc0 2 DETERMINISM="$CHANGED"
check "unstable: fails even when make exits 0" rc_is 1
rep unstable-health 2 MAKE_RC=2 HEALTH_GATE=1 HEALTH_OK=false DETERMINISM="$CHANGED"
check "unstable + health verdict: still fails" rc_is 2
rep stable-health 2 MAKE_RC=2 HEALTH_GATE=1 HEALTH_OK=false DETERMINISM="$SAME"
check "stable + health verdict: the health job's" rc_is 0
check "stable: no upload" noout nondeterministic
check "stable: no section" bash -c "! grep -q 'Not deterministic' '$STATE/summary'"

many=$(jq -cn '{entries: [range(23) | {file: "s\(. + 100).png", result: "changed"}]}')
rep many 2 MAKE_RC=2 DETERMINISM="$many"
check "many: 20 files" test "$(grep -c '^- `' "$STATE/summary")" = 20
check "many: and the number left out" grep -qx -- "- and 3 more" "$STATE/summary"
rep hostile 2 MAKE_RC=2 DETERMINISM='{"entries":[{"file":"`<img>\n::error::x [a](b)","result":"changed"}]}'
check "hostile: the name is inert" grep -qFx -- '- `??img????error??x??a??b?`: changed' "$STATE/summary"
check "hostile: no command in the log" bash -c "! grep -q '^::error::x' '$STATE/stdout'"

for bad in 0 1.5 100; do
  rep "bad-$bad" "$bad"
  check "repeat $bad: fails" rc_is 1
  check "repeat $bad: before make" test ! -e "$STATE/make"
  check "repeat $bad: names the input" grep -qF '::error::The `repeat` input' "$STATE/stdout"
done

# A leftover from an earlier run does not count.
export STATE="$TMP/leftover"; mkdir -p "$STATE" "$TMP/repo/visual/.out/check/determinism-3"
echo "$CHANGED" > "$TMP/repo/visual/.out/check/determinism-3/summary.json"
: > "$STATE/out"; : > "$STATE/summary"
(cd "$TMP/repo" && env PATH="$TMP/bin:$PATH" DRIFT=0 PARENT= BASE_REF=main TARGET=visual-check ROUTES= HEALTH_GATE=0 REPEAT_INPUT=2 \
  REPORT_PATH=visual/.out/check/report RUNNER_TEMP="$STATE" GITHUB_OUTPUT="$STATE/out" GITHUB_STEP_SUMMARY="$STATE/summary" \
  bash --noprofile --norc -eo pipefail "$TMP/check.sh" > "$STATE/stdout" 2>&1)
echo $? > "$STATE/rc"
check "leftover: deleted before the run" bash -c "grep -qx 0 '$STATE/rc' && test ! -e '$TMP/repo/visual/.out/check/determinism-3'"

# The `newest` job: only a readable, different tip skips the check.
newest() { # newest <gh stdout> <gh exit code>
  mkdir -p "$TMP/newest"
  printf '#!/usr/bin/env bash\necho "$*" > "%s"\nprintf "%%s\\n" "%s"\nexit %s\n' "$TMP/newest/args" "$1" "$2" > "$TMP/newest/gh"
  chmod +x "$TMP/newest/gh"
  : > "$TMP/newest/out"
  : > "$TMP/newest/summary"
  PATH="$TMP/newest:$PATH" GITHUB_REPOSITORY=o/r GITHUB_REF=refs/heads/rel/1 GITHUB_REF_NAME=rel/1 GITHUB_SHA="$OWN" \
    GITHUB_OUTPUT="$TMP/newest/out" GITHUB_STEP_SUMMARY="$TMP/newest/summary" bash --noprofile --norc -eo pipefail "$TMP/newest.sh" > "$TMP/newest/stdout" 2>&1
}
renders() { [ ! -s "$TMP/newest/out" ] && [ ! -s "$TMP/newest/summary" ]; }
OWN=$(printf 'a%.0s' {1..40})
check "newest: the tip itself is checked" newest "$OWN" 0
check "newest: without an answer to skip" renders
check "newest: it reads the pushed branch" grep -qF "repos/o/r/git/ref/heads/rel/1 " "$TMP/newest/args"
check "newest: an older commit ends green" newest "$(printf 'b%.0s' {1..40})" 0
check "newest: and is skipped" grep -qx "superseded=true" "$TMP/newest/out"
check "newest: naming the newer commit" grep -qF 'Skipped: `bbbbbbb` is newer on `rel/1`' "$TMP/newest/summary"
check "newest: a failed lookup does not fail the run" newest '{"message":"Not Found"}' 1
check "newest: and checks the commit" renders
check "newest: an unreadable answer does not fail the run" newest null 0
check "newest: and checks the commit too" renders

echo "visual-check-drift-miss: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
