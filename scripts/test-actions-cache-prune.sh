#!/usr/bin/env bash
# Exercises actions-cache-prune.yml's selection and deletion against a fake gh.
#
# Like test-docker-publish-merge.sh it runs the workflow's own `run:` block, extracted from the
# YAML, because a reusable workflow cannot run standalone and a wrong selection deletes caches in
# every consumer. The fixture (scripts/fixtures/gh-cache-list.json) is a subset of a real
# `gh cache list --json id,key,ref,sizeInBytes,lastAccessedAt,createdAt`; the clock is fixed so
# that the 7-day cutoff (2026-12-13T06:00Z) splits it.
#
# Usage: scripts/test-actions-cache-prune.sh
# Needs PyYAML in the `python3` first on PATH (see test-hermes-review.sh) and jq.
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORKFLOW="$ROOT/.github/workflows/actions-cache-prune.yml"
FIXTURE="$ROOT/scripts/fixtures/gh-cache-list.json"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0

# ── extract the step and the input defaults ────────────────────────────────
mkdir -p "$TMP/bin"
python3 - "$WORKFLOW" "$TMP" <<'PY' || { echo "cannot extract the step (is PyYAML on python3's path?)"; exit 1; }
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1]))
open(f"{sys.argv[2]}/prune.sh", "w").write(doc["jobs"]["prune"]["steps"][0]["run"])
on = doc.get("on", doc.get(True))  # PyYAML reads the key `on` as a boolean
with open(f"{sys.argv[2]}/defaults", "w") as f:
    for name, spec in on["workflow_call"]["inputs"].items():
        value = spec["default"]
        value = str(value).lower() if isinstance(value, bool) else value
        f.write(f"{name}={value}\n")
PY

# ── the fake gh ────────────────────────────────────────────────────────────
# Pull requests 1051, 1074 and 1080 are closed, 1062 cannot be read, the rest are open.
# FAKE_DELETE_FAIL="<id>:<404|500|rate>" makes that one deletion fail.
cat > "$TMP/bin/gh" <<'GH'
#!/usr/bin/env bash
echo "gh $*" >> "$CALL_LOG"
case "$*" in
  "cache list -R o/r -L 100000 --json id,key,ref,sizeInBytes,lastAccessedAt,createdAt")
    [ -n "${FAKE_LIST_FAIL:-}" ] && { echo "boom" >&2; exit 1; }
    cat "$FIXTURE" ;;
  "api repos/o/r/actions/cache/usage --jq "*) echo "40 caches, 123 bytes" ;;
  "api repos/o/r/pulls/"*" --jq .state")
    n=${2##*/}
    case "$n" in
      1051|1074|1080) echo closed ;;
      1062) echo "gh: Server Error (HTTP 502)" >&2; exit 1 ;;
      *) echo open ;;
    esac ;;
  "api -X DELETE repos/o/r/actions/caches/"*)
    id=${4##*/}
    case "${FAKE_DELETE_FAIL:-}" in
      "$id:404") echo "gh: Not Found (HTTP 404)" >&2; exit 1 ;;
      "$id:500") echo "gh: Server Error (HTTP 500)" >&2; exit 1 ;;
      "$id:rate") echo "gh: API rate limit exceeded (HTTP 403)" >&2; exit 1 ;;
    esac ;;
  *) echo "fake gh: unexpected call: $*" >&2; exit 2 ;;
esac
GH
chmod +x "$TMP"/bin/gh

# ── helpers ────────────────────────────────────────────────────────────────
# run_case [input=value ...]: run the step with the workflow's input defaults plus the overrides.
run_case() {
  CASE=$(mktemp -d "$TMP/case.XXXX")
  local -A in=()
  local kv
  while IFS= read -r kv; do in[${kv%%=*}]=${kv#*=}; done < "$TMP/defaults"
  for kv in "$@"; do in[${kv%%=*}]=${kv#*=}; done
  : > "$CASE/calls"; : > "$CASE/summary"
  env PATH="$TMP/bin:$PATH" CALL_LOG="$CASE/calls" FIXTURE="$FIXTURE" GITHUB_STEP_SUMMARY="$CASE/summary" \
    REPO=o/r GH_TOKEN=x PRUNE_NOW="$(date -u -d 2026-12-20T06:00:00Z +%s)" \
    MAX_AGE_DAYS="${in[max-age-days]}" PRUNE_PREFIXES="${in[prune-prefixes]}" KEEP="${in[keep]}" \
    DRY_RUN="${in[dry-run]}" FAKE_DELETE_FAIL="${FAKE_DELETE_FAIL:-}" FAKE_LIST_FAIL="${FAKE_LIST_FAIL:-}" \
    bash -e "$TMP/prune.sh" > "$CASE/out" 2>&1
  RC=$?
}
check() { # check <description> <condition-exit-code>
  if [ "$2" -eq 0 ]; then PASS=$((PASS + 1)); echo "  ok   $1"
  else FAIL=$((FAIL + 1)); echo "  FAIL $1"; echo "       --- calls:"; sed 's/^/       /' "$CASE/calls"; echo "       --- out:"; sed 's/^/       /' "$CASE/out"; fi
}
deleted() { sed -n 's|^gh api -X DELETE repos/o/r/actions/caches/||p' "$CASE/calls" | sort -n | xargs; }
listed() { sed -n 's/^would delete \([0-9]*\)  .*/\1/p' "$CASE/out" | sort -n | xargs; }
sorted() { printf '%s\n' "$@" | sort -n | xargs; }
reason() { grep -Eq "^(would delete|delete) $1  $2  " "$CASE/out"; }

# Pull requests that are closed: 1051 (also stale), 1074, 1080.
CLOSED="12029974316 12047627964 12047968844"
# Last accessed before 2026-12-13T06:00Z, whatever their ref.
STALE="12029471232 12029950873 12029952661 12030341872 12030342051 12030344600 12030353332 12030461541
  12031029229 12031308838 12031419304 12031421838 12031992359 12032104362 12032571883 12033479926
  12033481767 12033493966 12034674113"
# shellcheck disable=SC2086 # word splitting builds the id lists
DEFAULT_SET=$(sorted $CLOSED $STALE)

echo "a) dry run with the default inputs: lists closed-PR and stale caches, deletes nothing"
run_case dry-run=true
check "succeeds" $RC
[ "$(listed)" = "$DEFAULT_SET" ]; check "lists exactly the closed-PR and stale ids" $?
[ -z "$(deleted)" ]; check "no delete call" $?
reason 12029974316 closed-pr; check "a closed PR wins over stale as the reason" $?
reason 12031308838 stale; check "an open PR's old cache is stale, not closed" $?
grep -q 'cannot read pull request #1062' "$CASE/out"; check "an unreadable PR is reported" $?
grep -q '^Usage before: 40 caches, 123 bytes (listed: 40 caches' "$CASE/out" && grep -q '^Usage after: 40 caches' "$CASE/out"
check "logs usage before and after" $?
[ "$(grep -c '/pulls/' "$CASE/calls")" = 9 ]; check "each pull request is looked up once" $?
grep -q 'would delete 22 caches' "$CASE/summary"; check "writes a step summary" $?

echo "b) the same inputs for real delete exactly that set, by id"
run_case
check "succeeds" $RC
[ "$(deleted)" = "$DEFAULT_SET" ]; check "deletes exactly the selected ids" $?
grep -q '^deleted 22 caches' "$CASE/out"; check "reports the count" $?

echo "c) max-age-days 0 leaves only the closed-PR rule; open and unreadable PRs are kept"
run_case max-age-days=0
# shellcheck disable=SC2086
[ "$(deleted)" = "$(sorted $CLOSED)" ]; check "only closed-PR caches" $?

echo "d) prune-prefixes keeps the newest N by last access, ranking each ref on its own"
run_case max-age-days=0 keep=2 prune-prefixes=$'\n  visual-kit-base- \n\n'
check "succeeds" $RC
# The default branch keeps 12048467080 and 12047671535. The latter was created before
# 12047673874 but used after it. Open PRs' entries are newer than most of main's and stay.
# shellcheck disable=SC2086
want=$(sorted $CLOSED 12029950873 12029952661 12030461541 12031029229 12031419304 12031421838 \
  12032104362 12032571883 12033479926 12033481767 12034674113 12045775941 12045777824 12046408404 \
  12046751291 12047673874)
[ "$(deleted)" = "$want" ]; check "deletes all but two on main, nothing on open PRs" $?
reason 12047673874 'over-keep:visual-kit-base-'; check "names the prefix as the reason" $?

echo "e) prefixes are literal key prefixes; keep 0 empties one"
run_case max-age-days=0 keep=0 prune-prefixes=$'buildkit.blob\ngo-\nsetup-go-'
# shellcheck disable=SC2086
[ "$(deleted)" = "$(sorted $CLOSED 11956674885)" ]; check "only setup-go- matches" $?

echo "e2) a prefix that matches nothing, or fewer entries than keep, deletes nothing extra"
run_case max-age-days=0 keep=100 prune-prefixes=$'visual-kit-base-\nno-such-prefix-'
# shellcheck disable=SC2086
[ $RC -eq 0 ] && [ "$(deleted)" = "$(sorted $CLOSED)" ]; check "only closed-PR caches" $?

echo "e3) an entry whose last access is unknown is neither stale nor over keep"
REAL_FIXTURE=$FIXTURE
FIXTURE="$TMP/unknown.json"
jq 'map(if .id == 11956674885 then .lastAccessedAt = null
        elif .id == 12029950873 then .lastAccessedAt = "0001-01-01T00:00:00Z"
        elif .id == 12029952661 then .lastAccessedAt = "not a time"
        elif .id == 12029974316 then .lastAccessedAt = null
        else . end)' "$REAL_FIXTURE" > "$FIXTURE"
run_case keep=0 prune-prefixes=$'setup-go-\nvisual-kit-base-'
check "succeeds" $RC
! grep -Eq '/caches/(11956674885|12029950873|12029952661)$' "$CASE/calls"; check "keeps them" $?
grep -q '/caches/12029974316$' "$CASE/calls"; check "a closed PR's entry still goes" $?
grep -q '/caches/12030461541$' "$CASE/calls"; check "the others are still pruned" $?
FIXTURE=$REAL_FIXTURE

echo "f) a cache that is already gone is not a failure"
FAKE_DELETE_FAIL=12029974316:404 run_case max-age-days=0
check "succeeds" $RC
grep -q '^already gone: 12029974316 ' "$CASE/out" && grep -q '^deleted 2 caches' "$CASE/out"; check "and is not counted" $?

echo "g) any other delete error fails the run after trying the rest"
FAKE_DELETE_FAIL=12029974316:500 run_case max-age-days=0
[ $RC -ne 0 ]; check "fails" $?
# shellcheck disable=SC2086
[ "$(deleted)" = "$(sorted $CLOSED)" ]; check "the other deletions still ran" $?

echo "h) a rate limit stops the loop"
FAKE_DELETE_FAIL=12029974316:rate run_case max-age-days=0
[ $RC -ne 0 ]; check "fails" $?
[ "$(deleted)" = 12029974316 ]; check "no further delete call" $?

echo "i) a failed listing or a bad input deletes nothing"
FAKE_LIST_FAIL=1 run_case
[ $RC -ne 0 ] && [ -z "$(deleted)" ]; check "listing failure fails the run" $?
for bad in max-age-days=-1 max-age-days=1.5 keep=-1; do
  run_case "$bad"
  [ $RC -ne 0 ] && [ ! -s "$CASE/calls" ]; check "rejects $bad before calling gh" $?
done

echo
echo "passed: $PASS, failed: $FAIL"
[ "$FAIL" -eq 0 ]
