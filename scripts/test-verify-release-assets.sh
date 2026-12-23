#!/usr/bin/env bash
# Exercises verify-release-assets.yml's step against a fake gh. It runs the workflow's own
# `run:` block, extracted from the YAML, because a reusable workflow cannot run standalone.
#
# Usage: scripts/test-verify-release-assets.sh
# Needs PyYAML in the `python3` first on PATH (see test-hermes-review.sh) and jq.
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
WORKFLOW="$ROOT/.github/workflows/verify-release-assets.yml"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0

mkdir -p "$TMP/bin"
python3 - "$WORKFLOW" "$TMP" <<'PY' || { echo "cannot extract the step (is PyYAML on python3's path?)"; exit 1; }
import sys, yaml
doc = yaml.safe_load(open(sys.argv[1]))
open(f"{sys.argv[2]}/verify.sh", "w").write(doc["jobs"]["verify"]["steps"][0]["run"])
PY

# FAKE_ASSETS: space-separated asset names. FAKE_ISSUE: number of the open issue, if any.
# FAKE_VIEW_FAIL: the release lookup fails.
cat > "$TMP/bin/gh" <<'GH'
#!/usr/bin/env bash
echo "gh $*" >> "$CALL_LOG"
case "$1 $2" in
  "release view")
    [ -n "${FAKE_VIEW_FAIL:-}" ] && { echo "HTTP 502" >&2; exit 1; }
    for a in ${FAKE_ASSETS:-}; do echo "$a"; done ;;
  "issue list")
    if [ -n "${FAKE_ISSUE:-}" ]; then
      echo "[{\"number\":$FAKE_ISSUE,\"title\":\"fix(release): v1.0.0 is missing release assets\"}]"
    else echo '[]'; fi ;;
  "issue create"|"issue edit")
    while [ $# -gt 0 ]; do [ "$1" = --body-file ] && cat "$2" > "$BODY"; shift; done ;;
  "issue close") ;;
  *) echo "fake gh: unexpected call: $*" >&2; exit 2 ;;
esac
GH
chmod +x "$TMP/bin/gh"

# run_case <assets> <open issue> <expected> [view-fail]; sets RC, CALLS and BODY_TEXT.
run_case() {
  : > "$TMP/calls"; : > "$TMP/body"
  FAKE_ASSETS="$1" FAKE_ISSUE="$2" EXPECTED="$3" FAKE_VIEW_FAIL="${4:-}" \
    CALL_LOG="$TMP/calls" BODY="$TMP/body" TAG=v1.0.0 HINT="rebuild it" RUN_URL=u \
    GITHUB_STEP_SUMMARY="$TMP/summary" PATH="$TMP/bin:$PATH" \
    bash -e "$TMP/verify.sh" > "$TMP/out" 2>&1
  RC=$?
  CALLS=$(cat "$TMP/calls")
  BODY_TEXT=$(cat "$TMP/body")
}

check() { # check <label> <command...>
  local label=$1; shift
  if "$@"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL: $label"; cat "$TMP/out"; fi
}
has() { [[ $1 == *"$2"* ]]; }
lacks() { [[ $1 != *"$2"* ]]; }

LIST=$'app-v1-mac.dmg\n\napp-*-linux.tar.gz'

run_case "app-v1-mac.dmg app-v1-linux.tar.gz" "" "$LIST"
check "complete release passes" [ "$RC" -eq 0 ]
check "complete release writes no issue" lacks "$CALLS" "gh issue create"

run_case "app-v1-linux.tar.gz" "" "$LIST"
check "missing file fails" [ "$RC" -eq 1 ]
check "missing file opens an issue" has "$CALLS" "gh issue create"
# The login, not the search-only `app/<slug>` form, which matches nothing here.
check "lookup filters on the bot's login" has "$CALLS" "--author github-actions[bot]"
check "issue names the missing file" has "$BODY_TEXT" "app-v1-mac.dmg"
check "issue omits present files" lacks "$BODY_TEXT" "linux"
check "issue carries the hint" has "$BODY_TEXT" "rebuild it"

run_case "" 7 "$LIST"
check "empty release fails" [ "$RC" -eq 1 ]
check "open issue is edited, not duplicated" has "$CALLS" "gh issue edit 7"
check "no second issue" lacks "$CALLS" "gh issue create"

run_case "app-v1-mac.dmg app-v1-linux.tar.gz" 7 "$LIST"
check "completed release passes" [ "$RC" -eq 0 ]
check "completed release closes the issue" has "$CALLS" "gh issue close 7"

run_case "" "" "$LIST" yes
check "lookup error fails" [ "$RC" -ne 0 ]
check "lookup error touches no issue" lacks "$CALLS" "gh issue"

run_case "app-v1-mac.dmg" "" $'  \n'
check "empty expected list fails" [ "$RC" -eq 1 ]

echo "$PASS passed, $FAIL failed"
[ "$FAIL" -eq 0 ]
