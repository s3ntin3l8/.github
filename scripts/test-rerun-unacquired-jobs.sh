#!/usr/bin/env bash
# Exercises rerun-unacquired-jobs.yml's step against a fake gh. It runs the workflow's own
# `run:` block, extracted from the YAML, because a reusable workflow cannot run standalone.
#
# Usage: scripts/test-rerun-unacquired-jobs.sh
# Needs PyYAML in the `python3` first on PATH (see test-hermes-review.sh) and jq.
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORKFLOW="$ROOT/.github/workflows/rerun-unacquired-jobs.yml"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0

mkdir -p "$TMP/bin"
python3 - "$WORKFLOW" "$TMP" <<'PY' || { echo "cannot extract the step (is PyYAML on python3's path?)"; exit 1; }
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1]))
open(f"{sys.argv[2]}/rerun.sh", "w").write(doc["jobs"]["rerun"]["steps"][0]["run"])
PY

# The fixtures in $FIX describe each attempt N: run-N (status and conclusion), jobs-N
# (one JSON job per line) and ann-<check run id> (the annotation message). A re-run
# request moves to the next attempt. `busy` holds how many reads still report the new
# attempt as in progress. FAKE_FAIL: a substring of the API paths that fail.
cat > "$TMP/bin/gh" <<'GH'
#!/usr/bin/env bash
echo "gh $*" >> "$CALL_LOG"
[ "$1" = api ] || { echo "fake gh: unexpected call: $*" >&2; exit 2; }
path=${!#}
if [ -n "${FAKE_FAIL:-}" ] && [[ $path == *"$FAKE_FAIL"* ]]; then echo "HTTP 502" >&2; exit 1; fi
n=$(cat "$FIX/attempt")
case "$path" in
  */rerun-failed-jobs) echo $((n + 1)) > "$FIX/attempt" ;;
  */actions/runs/42)
    read -r status conclusion < "$FIX/run-$n"
    busy=$(cat "$FIX/busy" 2>/dev/null || echo 0)
    if [ "$n" -gt 1 ] && [ "$busy" -gt 0 ]; then
      echo $((busy - 1)) > "$FIX/busy"; status=in_progress; conclusion=null
    fi
    jq -n --arg s "$status" --arg c "$conclusion" --argjson a "$n" \
      '{status: $s, conclusion: (if $c == "null" then null else $c end), run_attempt: $a,
        run_number: 7, workflow_id: 9, head_branch: "a/b", event: "push"}' ;;
  # A newer run shows up from the attempt in `newer-from` on.
  */actions/workflows/9/runs\?branch=a%2Fb\&event=push\&per_page=1)
    [[ $* != *--paginate* ]] || { echo "fake gh: would fetch every page" >&2; exit 2; }
    newest=7; if [ "$n" -ge "$(cat "$FIX/newer-from" 2>/dev/null || echo 99)" ]; then newest=8; fi
    jq -n --argjson r "$newest" '{workflow_runs: [{run_number: $r}]}' ;;
  */actions/runs/42/attempts/*/jobs*)
    a=${path#*/attempts/}; jq -s '{jobs: .}' "$FIX/jobs-${a%%/*}" ;;
  */check-runs/*/annotations*)
    id=${path#*/check-runs/}
    jq -n --arg m "$(cat "$FIX/ann-${id%%/*}" 2>/dev/null)" '[{message: $m}]' ;;
  *) echo "fake gh: unexpected call: $*" >&2; exit 2 ;;
esac
GH
printf '#!/usr/bin/env bash\nexit 0\n' > "$TMP/bin/sleep"
chmod +x "$TMP/bin/gh" "$TMP/bin/sleep"

UNACQUIRED="The job was not acquired by Runner of type hosted even after multiple attempts"
BY_PERSON="The run was canceled by @someone."

reset() { rm -rf "$TMP/fix"; mkdir -p "$TMP/fix"; echo 1 > "$TMP/fix/attempt"; NEXT_ID=100; }
attempt() { echo "$2 $3" > "$TMP/fix/run-$1"; : > "$TMP/fix/jobs-$1"; } # attempt <n> <status> <conclusion>
# job <attempt> <name> <conclusion> [runner] [annotation]; a job with a runner has steps.
job() {
  NEXT_ID=$((NEXT_ID + 1))
  jq -nc --arg n "$2" --arg c "$3" --arg r "${4:-}" --arg u "https://api/check-runs/$NEXT_ID" \
    '{name: $n, conclusion: $c, runner_name: $r, steps: (if $r == "" then [] else [{name: "x"}] end), check_run_url: $u}' \
    >> "$TMP/fix/jobs-$1"
  echo "${5:-}" > "$TMP/fix/ann-$NEXT_ID"
}
unacquired() { job "$1" "$2" cancelled "" "$UNACQUIRED"; }

# run_case; reads MAX, IGNORE, SKIP, DEADLINE and FAKE_FAIL, sets RC, CALLS, OUT and RERUNS.
run_case() {
  : > "$TMP/calls"
  FIX="$TMP/fix" CALL_LOG="$TMP/calls" FAKE_FAIL="${FAKE_FAIL:-}" REPO=o/r RUN_ID=42 \
    MAX_ATTEMPTS="${MAX:-6}" IGNORE_JOBS="${IGNORE:-}" SKIP_SUPERSEDED="${SKIP:-false}" DEADLINE_SECONDS="${DEADLINE:-20400}" \
    POLL_SECONDS=120 PATH="$TMP/bin:$PATH" \
    timeout 60 bash -e "$TMP/rerun.sh" > "$TMP/out" 2>&1
  RC=$?
  CALLS=$(cat "$TMP/calls")
  OUT=$(cat "$TMP/out")
  RERUNS=$(grep -c 'rerun-failed-jobs' "$TMP/calls")
}

check() { # check <label> <command...>
  local label=$1; shift
  if "$@"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL: $label"; cat "$TMP/out"; fi
}
has() { [[ $1 == *"$2"* ]]; }
left_alone() { # left_alone <label>
  check "$1: ends successfully" [ "$RC" -eq 0 ]
  check "$1: no re-run" [ "$RERUNS" -eq 0 ]
}

reset
attempt 1 completed failure; job 1 lint success r1; unacquired 1 "build (darwin/arm64)"; job 1 publish skipped
attempt 2 completed success
echo 2 > "$TMP/fix/busy"
run_case
check "one unacquired job: succeeds" [ "$RC" -eq 0 ]
check "one unacquired job: one re-run" [ "$RERUNS" -eq 1 ]
check "one unacquired job: waits out the running attempt" has "$OUT" "Attempt 2 succeeded"

reset
attempt 1 completed cancelled; unacquired 1 mac
attempt 2 completed failure; unacquired 2 mac
attempt 3 completed success
run_case
check "two rounds: succeeds" [ "$RC" -eq 0 ]
check "two rounds: two re-runs" [ "$RERUNS" -eq 2 ]

reset
attempt 1 completed failure; unacquired 1 mac; job 1 linux failure r1
run_case; left_alone "real failure"
check "real failure: names the job" has "$OUT" "job 'linux'"

reset
attempt 1 completed cancelled; job 1 mac cancelled "" "$BY_PERSON"; job 1 linux cancelled r1 "$BY_PERSON"
run_case; left_alone "cancelled by a person"

reset
attempt 1 completed cancelled; unacquired 1 mac; job 1 linux cancelled r1 "$BY_PERSON"
run_case; left_alone "cancelled by a person beside an unacquired job"

reset
attempt 1 completed failure; job 1 linux failure r1
IGNORE="linux" run_case; left_alone "only an ignored failure"

reset
attempt 1 completed failure; unacquired 1 mac; job 1 "release / Verify assets (v1)" failure r1
attempt 2 completed success
IGNORE=$'other\n  release / Verify*  \n' run_case
check "ignored job: succeeds" [ "$RC" -eq 0 ]
check "ignored job: one re-run" [ "$RERUNS" -eq 1 ]

reset
attempt 1 completed cancelled; unacquired 1 mac; job 1 verify cancelled "" "$BY_PERSON"
IGNORE="verify" run_case; left_alone "ignored job cancelled by a person"

reset
attempt 1 in_progress null
run_case; left_alone "run not completed"

reset
attempt 1 completed failure; unacquired 1 mac
attempt 2 completed failure; unacquired 2 mac
MAX=2 run_case
check "max-attempts: fails" [ "$RC" -eq 1 ]
check "max-attempts: stops re-running" [ "$RERUNS" -eq 1 ]
check "max-attempts: names the command" has "$OUT" "::error::Still no runner at attempt 2"
check "max-attempts: names the run" has "$OUT" "gh run rerun 42 --failed"

reset
attempt 1 completed failure; unacquired 1 mac
DEADLINE=60 run_case
check "out of time: fails" [ "$RC" -eq 1 ]
check "out of time: no re-run" [ "$RERUNS" -eq 0 ]
check "out of time: names the command" has "$OUT" "gh run rerun 42 --failed"

reset
attempt 1 completed failure; unacquired 1 mac
echo 1 > "$TMP/fix/newer-from"
SKIP=true run_case; left_alone "superseded"
check "superseded: says why" has "$OUT" "a newer run of this workflow exists"

reset
attempt 1 completed failure; unacquired 1 mac
attempt 2 completed failure; unacquired 2 mac
echo 2 > "$TMP/fix/newer-from"
SKIP=true run_case
check "superseded while waiting: succeeds" [ "$RC" -eq 0 ]
check "superseded while waiting: one re-run" [ "$RERUNS" -eq 1 ]

reset
attempt 1 completed failure; unacquired 1 mac
attempt 2 completed success
SKIP=true run_case
check "skip-superseded, still the newest: one re-run" [ "$RERUNS" -eq 1 ]

reset
attempt 1 completed failure; unacquired 1 mac
attempt 2 completed success
echo 1 > "$TMP/fix/newer-from"
run_case
check "newer run without skip-superseded: one re-run" [ "$RERUNS" -eq 1 ]
check "newer run without skip-superseded: not looked up" [ "$(grep -c '/workflows/' <<<"$CALLS")" -eq 0 ]

reset
attempt 1 completed failure; unacquired 1 mac
SKIP=true FAKE_FAIL=/workflows/ run_case
check "API error on the newer-run lookup: fails" [ "$RC" -eq 1 ]
check "API error on the newer-run lookup: no re-run" [ "$RERUNS" -eq 0 ]
check "API error on the newer-run lookup: retried" [ "$(grep -c /workflows/ <<<"$CALLS")" -ge 3 ]

for path in actions/runs/42 /jobs /annotations; do
  reset
  attempt 1 completed failure; unacquired 1 mac
  FAKE_FAIL="$path" run_case
  check "API error on $path: fails" [ "$RC" -eq 1 ]
  check "API error on $path: no re-run" [ "$RERUNS" -eq 0 ]
  check "API error on $path: retried" [ "$(grep -c -- "$path" <<<"$CALLS")" -ge 3 ]
done

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
