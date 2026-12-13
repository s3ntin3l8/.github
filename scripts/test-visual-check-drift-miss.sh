#!/usr/bin/env bash
# Exercises visual-check.yml's cache-key step, restore conditions, `check` step and the `drift` job's verdict around a
# parent cache miss, against a fake make. The steps are extracted from the YAML; that path only runs on a consumer's
# default branch. Needs PyYAML and jq.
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
key = next(s for s in steps if s.get("id") == "base-key")
open(sys.argv[2] + "/key.sh", "w").write(key["run"])
# The two restore steps' `if:`, evaluated for every drift case: exactly one may run. Both would let the post step of
# `actions/cache` file a head-only render under the parent's key.
import itertools, re
restore = [next(s for s in steps if s.get("name") == n)["if"] for n in ("Restore the base render", "Restore the parent's render")]
def runs(expr, drift, on_miss, changed):
    e = expr.strip().removeprefix("${{").removesuffix("}}")
    for name, value in (("env.DRIFT", repr(drift)), ("inputs.drift-on-miss", str(on_miss)), ("inputs.base-cache", "True"),
                        ("steps.base-key.outputs.harness-changed", repr(changed))):
        e = e.replace(name, value)
    e = re.sub(r"!(?!=)", " not ", e.replace("&&", " and ").replace("||", " or "))
    return bool(eval(e.strip()))
for drift, on_miss, changed in itertools.product(("0", "1"), (False, True), ("", "false", "true")):
    base, parent = (runs(x, drift, on_miss, changed) for x in restore)
    want_parent = drift == "1" and not on_miss and changed != "true"
    if (base, parent) != (not want_parent, want_parent):
        sys.exit(f"FAIL: restore conditions for DRIFT={drift} drift-on-miss={on_miss} harness-changed={changed!r}: base={base} parent={parent}")
open(sys.argv[2] + "/check.sh", "w").write(check["run"])
verdict = next(s for s in jobs["drift"]["steps"] if s.get("name") == "Drift verdict")
open(sys.argv[2] + "/verdict.sh", "w").write(verdict["run"])
PY

# The fake make logs its arguments, writes a report and, unless NO_FILE is set, visual-kit's `cached-head` marker.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/make" <<'MAKE'
#!/usr/bin/env bash
echo "$* CACHE_HEAD=${CACHE_HEAD:-}" >> "$STATE/make"
mkdir -p visual/.out/check/report
echo '## Visual check' > visual/.out/check/report/summary.md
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
    ROUTES= HEALTH_GATE=0 REPORT_PATH=visual/.out/check/report RUNNER_TEMP="$STATE" GITHUB_OUTPUT="$STATE/out" \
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
  env UNCHECKED= JUDGED= DRIFT= SCENES= GITHUB_STEP_SUMMARY="$STATE/summary" "$@" bash -eo pipefail "$TMP/verdict.sh" > "$STATE/stdout" 2>&1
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
  (cd "$K" && env DRIFT=1 BEFORE= BASE_REF=main GITHUB_OUTPUT="$STATE/out" "$@" \
    bash --noprofile --norc -eo pipefail "$TMP/key.sh" > "$STATE/stdout" 2>&1)
  echo $? > "$STATE/rc"
}
keys_ok() {
  grep -qx 0 "$STATE/rc" && grep -qEx "key=visual-kit-base-[0-9a-f]{40}-[0-9a-f]{16}" "$STATE/out" &&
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

echo "visual-check-drift-miss: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
