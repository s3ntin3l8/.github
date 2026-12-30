#!/usr/bin/env bash
# Exercises .github/actions/visual-check-comment/comment.sh (visual-check.yml's sticky PR comment) against a fake gh.
#
# Usage: scripts/test-visual-check-comment.sh
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="$ROOT/.github/actions/visual-check-comment/comment.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0

# ── the fake gh ────────────────────────────────────────────────────────────
# State lives in $STATE: comments/<id>.<author> (one file per comment), pr_body (the live PR body), and a log of
# every write.
mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'GH'
#!/usr/bin/env bash
args=("$@")
joined="${args[*]}"
log() { echo "$*" >> "$STATE/log"; }
[ -e "$STATE/broken" ] && { echo boom >&2; exit 1; }
val() {
  local i
  for ((i = 0; i < ${#args[@]}; i++)); do
    [ "${args[$i]}" = -f ] && case "${args[$((i + 1))]}" in "$1="*) printf '%s' "${args[$((i + 1))]#"$1"=}"; return ;; esac
  done
}
case "$joined" in
  "api repos/"*"/issues/"*"/comments --paginate"*)
    for f in "$STATE"/comments/*; do
      [ -e "$f" ] || continue
      name=$(basename "$f"); id=${name%%.*}; author=${name#*.}
      mark="<!-- visual-kit:check -->"; case "$joined" in *"visual-kit:drift"*) mark="<!-- visual-kit:drift -->" ;; esac
      # $STATE/on-<id>: the PR a comment is on; without it, any.
      issue=$(printf '%s' "$joined" | sed -n 's|.*/issues/\([0-9]*\)/comments .*|\1|p')
      [ ! -e "$STATE/on-$id" ] || [ "$(cat "$STATE/on-$id")" = "$issue" ] || continue
      [ "$author" = "github-actions[bot]" ] && head -n1 "$f" | grep -q -F -- "$mark" && echo "$id"
    done ;;
  "api repos/"*"/issues/comments/"*" --jq .body")
    [ -e "$STATE/read-denied" ] && exit 1
    id=$(printf '%s' "$joined" | sed -n 's|.*/issues/comments/\([0-9]*\) .*|\1|p'); cat "$STATE"/comments/"$id".* ;;
  "api -X PATCH "*"/issues/comments/"*)
    id=$(printf '%s' "$joined" | sed -n 's|.*/issues/comments/\([0-9]*\).*|\1|p')
    f=$(ls "$STATE"/comments/"$id".*); val body > "$f"; log "edit $id" ;;
  "api repos/"*"/issues/"*"/comments -f body="*)
    id=$((500 + $(find "$STATE/comments" -type f | wc -l)))
    val body > "$STATE/comments/$id.github-actions[bot]"; log "create $id"
    printf '%s' "$joined" | sed -n 's|^api repos/[^ ]*/issues/\([0-9]*\)/comments .*|\1|p' | head -n1 > "$STATE/on-$id" ;;
  "api repos/"*"/commits/"*"/pulls"*)
    # $STATE/commit_pr-<sha> per commit, else commit_pr for every one.
    sha=$(printf '%s' "$joined" | sed -n 's|.*/commits/\([0-9a-f]*\)/pulls.*|\1|p')
    [ ! -e "$STATE/lookup-fails-$sha" ] || { echo 'HTTP 502' >&2; exit 1; }
    cat "$STATE/commit_pr-$sha" 2>/dev/null || cat "$STATE/commit_pr" 2>/dev/null || true ;;  # real gh succeeds on an empty list
  "pr view "*"--json isCrossRepository"*) cat "$STATE/fork-$3" 2>/dev/null || cat "$STATE/fork" 2>/dev/null || echo false ;;
  "pr view "*"--json body"*) cat "$STATE/pr_body-$3" 2>/dev/null || cat "$STATE/pr_body" 2>/dev/null || exit 1 ;;
  "pr view "*"--json closingIssuesReferences"*) [ -e "$STATE/closes-denied" ] && exit 1; cat "$STATE/closes" 2>/dev/null ;;
  "issue view "*"--json body"*)
    n=$(printf '%s' "$joined" | sed -n 's/^issue view \([0-9]*\) .*/\1/p'); cat "$STATE/issue-$n" 2>/dev/null || exit 1 ;;
  *) log "UNEXPECTED gh $joined"; exit 1 ;;
esac
GH
chmod +x "$TMP/bin/gh"
export PATH="$TMP/bin:$PATH"

fresh() {
  export STATE="$TMP/state-$1"
  rm -rf "$STATE"; mkdir -p "$STATE/comments" "$STATE/report"
  : > "$STATE/log"
  printf '## Visual check\n\n4 shots compared.\n' > "$STATE/report/summary.md"
  echo '{"entries": []}' > "$STATE/report/summary.json"
}

run() {
  env REPO=o/r PR=7 RUN_URL=https://x/runs/9 HEAD_SHA=abcdef1234567 NOW="10:00 UTC" REPORT_PATH="$STATE/report" "$@" \
    bash "$SCRIPT" > "$STATE/stdout" 2>&1
  echo $? > "$STATE/rc"
}

# The bot's sticky comment (the only one the tests create through the script).
bot() { cat "$STATE"/comments/*.github-actions*; }

check() {
  local name=$1; shift
  if "$@"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL: $name"; echo "--- comment:"; bot 2>/dev/null | sed 's/^/    /'; fi
}
has() { bot | grep -q -F -- "$1"; }
hasnt() { ! bot | grep -q -F -- "$1"; }
count() { [ "$(bot | grep -c -F -- "$1")" = "$2" ]; }
summary_json() { printf '%s\n' "$1" > "$STATE/report/summary.json"; }

# ── start ──────────────────────────────────────────────────────────────────
fresh start-new
run MODE=start
check "start: creates the comment" has "<!-- visual-kit:check -->"
check "start: says it is rendering which commit" has "⏳ **Rendering** \`abcdef1\` (started 10:00 UTC, [run](https://x/runs/9))"
check "start: exits 0" grep -qx 0 "$STATE/rc"

fresh start-existing
printf '<!-- visual-kit:check -->\n## Visual check\n\nOld report.\n' > "$STATE/comments/301.github-actions[bot]"
run MODE=start
check "start: keeps the previous report" has "Old report."
check "start: marks it as the previous push's" has "_The report below is for the previous push._"
check "start: edits, never adds" grep -q "edit 301" "$STATE/log"
run MODE=start
check "start twice: one rendering line" count "⏳ **Rendering**" 1
check "start twice: one marker" count "<!-- visual-kit:check -->" 1
check "start twice: one previous-push note" count "previous push" 1
check "start twice: the report is still there" has "Old report."

fresh start-twice-no-report
run MODE=start
run MODE=start HEAD_SHA=bbbbbbb1234567
check "two starts, no report: the newest commit" has "\`bbbbbbb\`"
check "two starts, no report: no previous-push note" hasnt "previous push"
check "two starts, no report: one rendering line" count "⏳ **Rendering**" 1

fresh start-quoted
# A collaborator quoting the marker is never edited; the bot makes its own comment.
printf '<!-- visual-kit:check -->\nquoted by a human\n' > "$STATE/comments/302.alice"
run MODE=start
check "start: a human's comment with the marker is left alone" grep -qx "quoted by a human" "$STATE/comments/302.alice"

fresh start-broken
touch "$STATE/broken"
run MODE=start
check "start: a gh failure never fails the step" grep -qx 0 "$STATE/rc"

# ── report ─────────────────────────────────────────────────────────────────
fresh report-replaces
# shellcheck disable=SC2016 # literal backticks
printf '<!-- visual-kit:check -->\n<!-- visual-kit:running -->\n> ⏳ **Rendering** `x`\n> _The report below is for the previous push._\n\nOld report.\n' > "$STATE/comments/303.github-actions[bot]"
run MODE=report
check "report: replaces the rendering line" hasnt "⏳"
check "report: drops the previous report" hasnt "Old report."
check "report: the new summary" has "4 shots compared."
check "report: links the run" has "[Full report (before / after / diff)](https://x/runs/9)"

fresh report-missing
rm "$STATE/report/summary.md" "$STATE/report/summary.json"
run MODE=report
check "no report: says so" has "The check produced no report; see the run log."

fresh report-fork-point
run MODE=report BASE_SHA=0123456789abcdef0123456789abcdef01234567
check "report: names the fork point it was compared against" has "_Compared against the fork point \`0123456\`: newer commits on the base branch are not part of this diff._"

fresh report-no-fork-point
run MODE=report BASE_SHA=
check "report, no fork point: no line" hasnt "fork point"

fresh report-bad-fork-point
run MODE=report BASE_SHA='$(x)'
check "report, not a commit id: no line" hasnt "fork point"

# No baselines hint any more: a report that still carries visual-kit's baseline fields (a repo with committed
# baselines on an older kit) adds no block, whatever the environment says.
fresh no-baselines-hint
summary_json '{"entries":[{"file":"a.desktop.dark.png","scene":"a","result":"changed","baseline":true,"baselineResult":"changed"}]}'
run MODE=report BASELINES_HINT=true
check "no baselines hint: a moved baselined shot adds no block" hasnt "Committed baselines"
check "no baselines hint: no /update-baselines" hasnt "/update-baselines"

# Visual expectations.
ENTRIES='{"entries":[
  {"file":"cards.desktop.dark.png","scene":"cards","result":"changed"},
  {"file":"cards.phone.dark.png","scene":"cards","result":"same"},
  {"file":"menu.desktop.dark.png","result":"changed"},
  {"file":"settings.desktop.dark.png","scene":"settings","result":"same"},
  {"file":"jobs.desktop.dark.png","scene":"jobs","result":"new"}]}'

fresh expect-split
summary_json "$ENTRIES"
printf 'Intro\r\n<!-- visual-expect: cards, settings, typo-scene -->\r\nmore\n' > "$STATE/pr_body"
run MODE=report
check "expect: expected changes" has "- ✅ Changed as expected: \`cards\`"
check "expect: unexpected changes (old-style file names too)" has "- ⚠️ **Changed, not expected:** \`jobs\`, \`menu\`."
check "expect: expected but unchanged" has "- ⚠️ **Expected, but unchanged:** \`settings\`."
check "expect: expected but not rendered" has "- ⚠️ **Expected, but not rendered:** \`typo-scene\`."

fresh expect-none
summary_json '{"entries":[{"file":"a.desktop.dark.png","scene":"a","result":"same"}]}'
printf '<!-- visual-expect: none -->\n' > "$STATE/pr_body"
run MODE=report
check "expect none, nothing changed" has "- ✅ Nothing changed, as expected."
check "expect none: says so" has "No visual change is expected."

fresh expect-absent
summary_json "$ENTRIES"
printf 'No marker here.\n' > "$STATE/pr_body"
run MODE=report
check "no marker: no section" hasnt "visual expectations"

fresh expect-hostile
summary_json "$ENTRIES"
# shellcheck disable=SC2016 # literal
printf '<!-- visual-expect: cards, $(touch %s/pwned), `x` -->\n' "$STATE" > "$STATE/pr_body"
run MODE=report
check "hostile names: never run" bash -c "[ ! -e '$STATE/pwned' ]"
check "hostile names: dropped" hasnt "pwned"
check "hostile names: valid ones kept" has "Changed as expected: \`cards\`"

fresh expect-env-fallback
summary_json "$ENTRIES"
# No live body (gh pr view fails): the event's body is used.
run MODE=report PR_BODY='<!-- visual-expect: jobs -->'
check "fallback body: used" has "Changed as expected: \`jobs\`"

fresh expect-from-issue
summary_json "$ENTRIES"
printf 'Closes #12\n' > "$STATE/pr_body"
printf '11\n12\n' > "$STATE/closes"
printf 'No marker in this one.\n' > "$STATE/issue-11"
printf '## Visual expectations\n<!-- visual-expect: cards -->\n' > "$STATE/issue-12"
run MODE=report
check "issue: the spec's expectations are used" has "### Against the visual expectations of #12"
check "issue: and applied" has "Changed as expected: \`cards\`"
# The PR body wins over the issue.
printf '<!-- visual-expect: jobs -->\nCloses #12\n' > "$STATE/pr_body"
run MODE=report
check "PR body wins over the issue" has "### Against the visual expectations of the PR"

fresh expect-issue-unreadable
summary_json "$ENTRIES"
printf 'Closes #12\n' > "$STATE/pr_body"
printf '12\n' > "$STATE/closes"
run MODE=report
check "unreadable issue: said, not silent" has "could not read #12"
touch "$STATE/closes-denied"
run MODE=report
check "unreadable closing refs: said" has "could not read the issues this PR closes"

fresh expect-one-unreadable
summary_json "$ENTRIES"
printf 'Closes #11 and #12\n' > "$STATE/pr_body"
printf '11\n12\n' > "$STATE/closes"
printf '<!-- visual-expect: cards -->\n' > "$STATE/issue-12"
run MODE=report
check "one issue unreadable, another read: compared" has "Changed as expected: \`cards\`"
check "one issue unreadable, another read: still said" has "could not read #11"

fresh start-read-fails
printf '<!-- visual-kit:check -->\n## Visual check\n\nKeep me.\n' > "$STATE/comments/304.github-actions[bot]"
touch "$STATE/read-denied"
run MODE=start
check "start, comment unreadable: left as it is" has "Keep me."
check "start, comment unreadable: not rewritten" hasnt "Rendering"


# ── report: the record of what the check saw ───────────────────────────────
fresh record
summary_json "$ENTRIES"
run MODE=report
check "record: lists the changed scenes" has "<!-- visual-kit:changed: cards, jobs, menu -->"
fresh record-none
summary_json '{"entries":[{"file":"a.desktop.dark.png","scene":"a","result":"same"}]}'
run MODE=report
check "record: none" has "<!-- visual-kit:changed: none -->"

# ── drift ──────────────────────────────────────────────────────────────────
# The merged PR's sticky comment, as its last check left it.
merged_pr() { echo 7 > "$STATE/commit_pr"; printf '<!-- visual-kit:check -->\n## Visual check\n<!-- visual-kit:changed: %s -->\n' "$1" > "$STATE/comments/310.github-actions[bot]"; }
drift() { : > "$STATE/out"; : > "$STATE/summary"; run MODE=drift PR= COMMIT_SHA=c0ffee1234567 PARENT_SHA=deadbeef DOCKERFILE= GITHUB_OUTPUT="$STATE/out" GITHUB_STEP_SUMMARY="$STATE/summary" "$@"; }
out() { grep -qx -- "$1" "$STATE/out"; }
posted() { grep -q "create" "$STATE/log"; }
said() { grep -q -F -- "$1" "$STATE/summary"; }

# A parent commit with a scene list, in a throwaway repository: the drift step reads it with `git show`.
PARENT_REPO="$TMP/parent-repo"
git init -q "$PARENT_REPO"
mkdir -p "$PARENT_REPO/visual"
printf '{"scenes":[{"name":"jobs"},{"name":"menu"},{"name":"cards"}]}\n' > "$PARENT_REPO/visual/scenes.json"
git -C "$PARENT_REPO" add -A
git -C "$PARENT_REPO" -c user.name=t -c user.email=t@t commit -q -m parent
PARENT=$(git -C "$PARENT_REPO" rev-parse HEAD)
drift_parent() { (cd "$PARENT_REPO" && drift PARENT_SHA="$PARENT"); }

fresh drift-nothing
summary_json '{"entries":[{"file":"a.desktop.dark.png","scene":"a","result":"same"}]}'
drift
check "drift: nothing changed, no drift" out "drift=false"
check "drift: nothing changed is a verdict" out "judged=true"
check "drift: nothing changed, no comment" bash -c "! grep -q create '$STATE/log'"

fresh drift-shown
summary_json "$ENTRIES"
merged_pr "cards, jobs, menu"
drift
check "drift: everything the PR's check showed is not drift" out "drift=false"
check "drift: and nothing is posted" bash -c "! grep -q create '$STATE/log'"

fresh drift-interaction
summary_json "$ENTRIES"
merged_pr "cards"
drift
check "drift: a scene the PR never showed is drift" out "drift=true"
check "drift: names the scenes" out "scenes=jobs,menu"
check "drift: comments on the merged PR" posted
check "drift: the comment names them" bash -c "grep -l 'Visual drift' '$STATE'/comments/* | xargs grep -q -F '\`jobs\`, \`menu\`'"
check "drift: the job summary too" said "Visual drift"

# The parent's capture of a scene failed: visual-kit reports it `new`, but the parent's scene list had it.
fresh drift-base-failed
summary_json '{"entries":[{"file":"jobs.desktop.dark.png","scene":"jobs","result":"new"},{"file":"jobs.phone.dark.png","scene":"jobs","result":"new"},{"file":"cards.desktop.dark.png","scene":"cards","result":"same"}]}'
merged_pr "cards"
printf '<!-- visual-expect: none -->\n' > "$STATE/pr_body"
drift_parent
check "drift base-failed: a new entry of a scene the parent had is not drift" out "drift=false"
check "drift base-failed: and it is a verdict" out "judged=true"
check "drift base-failed: nothing is posted" bash -c "! grep -q create '$STATE/log'"
check "drift base-failed: the scene is named as not judged" said "not judged (base capture failed): \`jobs\`"
check "drift base-failed: and the summary does not claim the scenes compared equal" bash -c "! grep -q 'No scene changed' '$STATE/summary'"

# An empty parent must not read this commit's own list (git show of \":path\" reads the index).
fresh drift-empty-parent
summary_json '{"entries":[{"file":"jobs.desktop.dark.png","scene":"jobs","result":"new"}]}'
merged_pr "cards"
printf '<!-- visual-expect: none -->\n' > "$STATE/pr_body"
(cd "$PARENT_REPO" && drift PARENT_SHA=)
check "drift: an empty parent sets nothing aside" out "drift=true"

# A scene the commit adds is absent from the parent's list: still drift unless declared.
fresh drift-new-scene
summary_json '{"entries":[{"file":"fresh.desktop.dark.png","scene":"fresh","result":"new"}]}'
merged_pr "cards"
printf '<!-- visual-expect: none -->\n' > "$STATE/pr_body"
drift_parent
check "drift new scene: one the parent lacked and the PR did not declare is drift" out "drift=true"
check "drift new scene: names it" out "scenes=fresh"
check "drift new scene: and nothing is called base-failed" bash -c "! grep -q 'base capture failed' '$STATE/summary'"

fresh drift-new-scene-declared
summary_json '{"entries":[{"file":"fresh.desktop.dark.png","scene":"fresh","result":"new"}]}'
merged_pr "cards"
printf '<!-- visual-expect: fresh -->\n' > "$STATE/pr_body"
drift_parent
check "drift new scene: a declared one is not drift" out "drift=false"

# Both at once: the failed scene is set aside, the real change still counts.
fresh drift-base-failed-and-changed
summary_json '{"entries":[{"file":"jobs.desktop.dark.png","scene":"jobs","result":"new"},{"file":"menu.desktop.dark.png","scene":"menu","result":"changed"},{"file":"fresh.desktop.dark.png","scene":"fresh","result":"new"}]}'
merged_pr "cards"
printf '<!-- visual-expect: none -->\n' > "$STATE/pr_body"
drift_parent
check "drift mixed: only the changed and the genuinely new scene are drift" out "scenes=fresh,menu"
check "drift mixed: the base-failed one is still named" said "not judged (base capture failed): \`jobs\`"

# A scene that changed against a render that exists is drift whatever the parent's list says.
fresh drift-changed-in-parent
summary_json '{"entries":[{"file":"jobs.desktop.dark.png","scene":"jobs","result":"changed"}]}'
merged_pr "cards"
printf '<!-- visual-expect: none -->\n' > "$STATE/pr_body"
drift_parent
check "drift: a changed scene is drift even when the parent had it" out "drift=true"

# No readable parent list (a missing file or commit) changes nothing: `new` counts as before.
fresh drift-no-parent-list
summary_json '{"entries":[{"file":"jobs.desktop.dark.png","scene":"jobs","result":"new"}]}'
merged_pr "cards"
printf '<!-- visual-expect: none -->\n' > "$STATE/pr_body"
drift
check "drift: with no readable parent scene list a new scene is still drift" out "drift=true"

fresh drift-detail
summary_json '{"entries":[
  {"file":"jobs.desktop.dark.png","scene":"jobs","result":"changed","element":{"label":"listitem \"Case 1\" (li.case) | <b>@x</b>"},"text":{"lines":["- 4 running","+ 2 running ```oops"],"more":0}},
  {"file":"menu.desktop.dark.png","scene":"menu","result":"changed"},
  {"file":"cards.desktop.dark.png","scene":"cards","result":"changed"}]}'
merged_pr "cards"
drift
dc() { grep -l 'Visual drift' "$STATE"/comments/* | xargs cat; }
dc > "$STATE/drift-comment"
dhas() { grep -q -F -- "$1" "$STATE/drift-comment"; }
dline() { grep -q -x -F -- "$1" "$STATE/drift-comment"; }
fences() { [ $(( $(grep -c '^```' "$1") % 2 )) = 0 ]; }
check "drift detail: a section" dhas "#### What changed"
# shellcheck disable=SC2016 # literal backticks
check "drift detail: the scene, shot and element (inert)" dhas '**`jobs`** (`jobs.desktop.dark.png`), in `listitem "Case 1" (li.case)  bx/b`'
check "drift detail: the text diff in a block" dline "- 4 running"
check "drift detail: no backtick can close the block" dline "+ 2 running '''oops"
check "drift detail: balanced blocks" fences "$STATE/drift-comment"
check "drift detail: a scene without data gets no entry" bash -c "! grep -q -F '**\`menu\`**' '$STATE/drift-comment'"
check "drift detail: in the job summary too" said "#### What changed"

fresh drift-declared
summary_json "$ENTRIES"
merged_pr "cards"
printf '<!-- visual-expect: jobs, menu -->\n' > "$STATE/pr_body"
drift
check "drift: what the PR declared is not drift" out "drift=false"

fresh drift-no-check
summary_json "$ENTRIES"
echo 7 > "$STATE/commit_pr"
drift
check "drift: a same-repo PR no check ran on, with no marker, declared nothing" out "drift=true"
check "drift: and the comment says so" bash -c "grep -l 'Visual drift' '$STATE'/comments/* | xargs grep -q 'no visual check ran on it'"

fresh drift-legacy
summary_json "$ENTRIES"
echo 7 > "$STATE/commit_pr"
printf '<!-- visual-kit:check -->\n## Visual check\nAn older report, no record.\n' > "$STATE/comments/311.github-actions[bot]"
drift
check "drift: a PR checked before the record existed is not judged as drift" out "drift=false"
check "drift: but judged" out "judged=true"
check "drift: and the summary says why" said "predates the record"

fresh drift-unreadable
summary_json "$ENTRIES"
merged_pr "cards"
touch "$STATE/read-denied"
drift
check "drift: an unreadable PR comment gives no verdict" bash -c "! grep -q judged '$STATE/out'"
check "drift: and says it could not read it" said "could not be read"

fresh drift-fork
summary_json "$ENTRIES"
echo 7 > "$STATE/commit_pr"; echo true > "$STATE/fork"
drift
check "drift: a fork PR (no record possible) is not judged as drift" out "drift=false"
check "drift: and says so" said "came from a fork"

fresh drift-twice
summary_json "$ENTRIES"
merged_pr "cards"
drift
drift
check "drift: a second drifting push updates the one drift comment" bash -c "[ \$(grep -l 'Visual drift' '$STATE'/comments/* | wc -l) = 1 ] && grep -q '^edit ' '$STATE/log'"

fresh drift-no-pr
summary_json "$ENTRIES"
drift
check "drift: a commit from no PR is drift" out "drift=true"
check "drift: with no PR to comment on" bash -c "! grep -q create '$STATE/log'"
check "drift: but in the job summary" said "came from no merged pull request"

fresh drift-renderer
summary_json "$ENTRIES"
repo="$STATE/repo"; mkdir -p "$repo/visual"; git -C "$repo" init -q
echo 'FROM kit:1' > "$repo/visual/Dockerfile"; git -C "$repo" add -A; git -C "$repo" -c user.name=t -c user.email=t@t commit -qm one
p1=$(git -C "$repo" rev-parse HEAD)
echo 'FROM kit:2' > "$repo/visual/Dockerfile"; git -C "$repo" -c user.name=t -c user.email=t@t commit -qam two
p2=$(git -C "$repo" rev-parse HEAD)
(cd "$repo" && drift COMMIT_SHA="$p2" PARENT_SHA="$p1" DOCKERFILE=visual/Dockerfile)
check "drift: a renderer bump is reported, not judged" out "drift=false"
check "drift: and says so" said "changes the renderer"

fresh drift-no-report
rm "$STATE/report/summary.json"
drift
check "drift: no report, not judged" bash -c "! grep -q judged '$STATE/out'"
check "drift: and says it could not judge" said "could not be judged"

# A push whose parent's run was dropped: every PR merged since the compared commit counts. A (rendered), then PR 5
# (dropped), then PR 7.
RANGE_REPO="$TMP/range-repo"
git init -q "$RANGE_REPO"
rg() { git -C "$RANGE_REPO" -c user.name=t -c user.email=t@t "$@"; }
for n in a b c; do rg commit -q --allow-empty -m "$n"; done
RC=$(rg rev-parse HEAD); RB=$(rg rev-parse HEAD~1); RA=$(rg rev-parse HEAD~2)
range_drift() { (cd "$RANGE_REPO" && drift PARENT_SHA="$RA" COMMIT_SHA="$RC"); }
# range <name>: the changed scene is `jobs`; #7's check saw `cards`, #5's saw nothing.
range() {
  fresh "range-$1"
  summary_json '{"entries":[{"file":"jobs.desktop.dark.png","scene":"jobs","result":"changed"}]}'
  echo 5 > "$STATE/commit_pr-$RB"; echo 7 > "$STATE/commit_pr-$RC"
  for pr in "5 none 312" "7 cards 310"; do
    read -r number seen id <<<"$pr"
    printf '<!-- visual-kit:check -->\n## Visual check\n<!-- visual-kit:changed: %s -->\n' "$seen" > "$STATE/comments/$id.github-actions[bot]"
    echo "$number" > "$STATE/on-$id"
    echo "No marker." > "$STATE/pr_body-$number"
  done
}
drift_on() { local f; f=$(grep -l 'Visual drift' "$STATE"/comments/*) && f=$(basename "$f"); [ "$(cat "$STATE/on-${f%%.*}")" = "$1" ]; }
drift_says() { grep -h -F -- "$1" "$STATE"/comments/* >/dev/null; }

range declared
echo '<!-- visual-expect: jobs -->' > "$STATE/pr_body-5"
range_drift
check "drift range: a scene the dropped PR declared is not drift" out "drift=false"
check "drift range: and the summary names both" said "shown or declared by #7, #5. No drift."

range shown
printf '<!-- visual-kit:check -->\n<!-- visual-kit:changed: jobs -->\n' > "$STATE/comments/312.github-actions[bot]"
range_drift
check "drift range: a scene the dropped PR's check showed is not drift" out "drift=false"

range neither
range_drift
check "drift range: a scene neither PR showed or declared is drift" out "drift=true"
check "drift range: the comment is on the newest PR" drift_on 7
check "drift range: and names the other" drift_says "this one and #5 (compared with #7's visual check and #5's visual check)"
check "drift range: in the job summary too" said "this one and #5"

range fork
rm "$STATE/comments/312.github-actions[bot]"; echo true > "$STATE/fork-5"
range_drift
check "drift range: a fork PR in the range is not judged" out "drift=false"
check "drift range: and is named" said "(#5) came from a fork"

range legacy
printf '<!-- visual-kit:check -->\nNo record.\n' > "$STATE/comments/312.github-actions[bot]"
range_drift
check "drift range: a PR without a record leaves the range unjudged" out "drift=false"
check "drift range: and is named" said "(#5): its visual check predates the record"
check "drift range: nothing is posted" bash -c "! grep -q create '$STATE/log'"

range unreadable
rm "$STATE/comments/310.github-actions[bot]"; echo true > "$STATE/fork-7"; touch "$STATE/read-denied"
range_drift
check "drift range: an unreadable comment behind a fork still gives no verdict" bash -c "! grep -q judged '$STATE/out'"
check "drift range: and names its PR" said "(#5): its visual check comment could not be read"

range lookup-failed
touch "$STATE/lookup-fails-$RB"
range_drift
check "drift range: a failed PR lookup gives no verdict" bash -c "! grep -q -E 'judged|drift=' '$STATE/out'"
check "drift range: and names the commit" said "the pull request of commit \`${RB:0:7}\` could not be looked up"
check "drift range: and posts nothing" bash -c "! grep -q create '$STATE/log'"

range one-pr
echo 7 > "$STATE/commit_pr-$RB"
range_drift
check "drift range: two commits of one PR read as one PR" drift_says "which this PR did not show or declare (compared with its visual check)"

range no-pr
rm "$STATE/commit_pr-$RB" "$STATE/commit_pr-$RC"
range_drift
check "drift range: commits from no PR" said "The commits after \`${RA:0:7}\` up to \`${RC:0:7}\`"

# ── a report without a comparison (the merge base does not start) ─────────────
NOBASE='{"base":{"available":false,"reason":"@octocat [x](https://evil.example)","log":"<script>"},"health":{"ok":true},"entries":[
  {"file":"cards.desktop.dark.png","scene":"cards","result":"new"},{"file":"jobs.desktop.dark.png","scene":"jobs","result":"new"}]}'
fresh nobase-report
summary_json "$NOBASE"
echo '<!-- visual-expect: cards, settings -->' > "$STATE/pr_body"
run MODE=report BASE_SHA=0123456789abcdef0123456789abcdef01234567
check "no base: says there was no comparison" has "**No comparison:** the merge base does not start"
check "no base: at the top, under the marker" bash -c "sed -n 2p '$STATE'/comments/*.github-actions* | grep -q 'No comparison'"
check "no base: shows the report" has "4 shots compared."
check "no base: nothing against the expectations" hasnt "visual expectations"
check "no base: nothing is called unexpected" hasnt "not expected"
check "no base: no fork point it was not compared against" hasnt "fork point \`"
check "no base: records no scene" has "<!-- visual-kit:changed: none -->"
check "no base: nothing of the base's reason or log" bash -c "! grep -q -E 'octocat|evil|<script>' '$STATE'/comments/*"

# `base.available: true` reads as a report without the field.
fresh base-absent
summary_json "$ENTRIES"
echo '<!-- visual-expect: cards -->' > "$STATE/pr_body"
run MODE=report BASE_SHA=0123456789abcdef0123456789abcdef01234567
absent=$(bot)
fresh base-available
summary_json "$(jq -c '. + {base: {available: true}}' <<<"$ENTRIES")"
echo '<!-- visual-expect: cards -->' > "$STATE/pr_body"
run MODE=report BASE_SHA=0123456789abcdef0123456789abcdef01234567
check "base available: the same comment as without the field" test "$(bot)" = "$absent"
check "base available: compared and recorded" has "<!-- visual-kit:changed: cards, jobs, menu -->"

fresh nobase-drift
summary_json "$NOBASE"
merged_pr "none"
drift
check "drift, no base: says so" out "base-unavailable=true"
check "drift, no base: no verdict" bash -c "! grep -q -E '^(judged|drift)=' '$STATE/out'"
check "drift, no base: the summary says why" said "Drift not checked: the compared commit does not start"
check "drift, no base: nothing is posted" bash -c "! grep -q create '$STATE/log'"

fresh base-available-drift
summary_json '{"base":{"available":true},"entries":[{"file":"a.desktop.dark.png","scene":"a","result":"same"}]}'
drift
check "drift, base available: judged as before" out "drift=false"
check "drift, base available: no extra output" bash -c "! grep -q base-unavailable '$STATE/out'"

# ── gallery ────────────────────────────────────────────────────────────────
GURL=https://o.github.io/r/pr-7/
sticky_report() { printf '<!-- visual-kit:check -->\n## Visual check\n\nTable.\n\n[Full report (before / after / diff)](https://x/runs/9) is the `visual-check-report` artifact of this run.\n<!-- visual-kit:changed: cards -->\n' > "$STATE/comments/320.github-actions[bot]"; }
fresh gallery
summary_json "$ENTRIES"
sticky_report
run MODE=gallery PAGES_URL=$GURL RUN_ID=5
check "gallery: links the published report and all shots" has "### Changed shots ([browse the full report]($GURL) · [all shots](${GURL}shots.html))"
check "gallery: a changed shot shows base, head and diff" has "<img src=\"${GURL}diff/cards.desktop.dark.png?v=5\" width=\"220\">"
check "gallery: a new shot has no base" bash -c "grep -F 'jobs.desktop.dark.png\` (new) | — |' '$STATE/comments/320.github-actions[bot]' >/dev/null"
check "gallery: above the report's closing line" bash -c "awk '/visual-kit:gallery -->/{g=NR} /^\[Full report/{f=NR} END{exit !(g && f && g < f)}' '$STATE/comments/320.github-actions[bot]'"
check "gallery: the record line survives" has "<!-- visual-kit:changed: cards -->"
run MODE=gallery PAGES_URL=$GURL RUN_ID=6
check "gallery twice: one gallery" count "<!-- visual-kit:gallery -->" 1
check "gallery twice: the newer images" has "?v=6"
check "gallery twice: not the older" hasnt "?v=5"

fresh gallery-max
summary_json "$ENTRIES"
sticky_report
run MODE=gallery PAGES_URL=$GURL GALLERY_MAX=1
check "gallery: at most GALLERY_MAX rows" has "_and 2 more in the report._"

fresh gallery-hostile
summary_json '{"entries":[{"file":"a\"><script>.png","result":"changed"},{"file":"ok.desktop.dark.png","result":"changed"}]}'
sticky_report
run MODE=gallery PAGES_URL=$GURL
check "gallery: a file name outside the pattern is skipped" hasnt "<script>"
check "gallery: the others are kept" has "ok.desktop.dark.png"

fresh gallery-hostile-result
summary_json '{"entries":[{"file":"a.desktop.dark.png","result":"changed) | [x](https://evil.example) | y"},{"file":"ok.desktop.dark.png","result":"changed"}]}'
sticky_report
run MODE=gallery PAGES_URL=$GURL
check "gallery: a result outside the known ones is skipped" hasnt "evil.example"
check "gallery: the valid row stays" has "ok.desktop.dark.png"

fresh gallery-bad-url
summary_json "$ENTRIES"
sticky_report
run MODE=gallery PAGES_URL='javascript:alert(1)/'
check "gallery: a URL that is not https is ignored" hasnt "visual-kit:gallery"

fresh gallery-nothing-changed
summary_json '{"entries":[{"file":"a.desktop.dark.png","scene":"a","result":"same"}]}'
sticky_report
run MODE=gallery PAGES_URL=$GURL
check "gallery, nothing changed: only the links" has "[Browse the full report]($GURL) · [all shots](${GURL}shots.html)"
check "gallery, nothing changed: no table" hasnt "### Changed shots"

fresh gallery-label
summary_json '{"entries":[{"file":"a.desktop.dark.png","scene":"a","result":"changed","element":{"label":"button \"Save\" | [x](https://evil.example)`<script>"}},{"file":"b.desktop.dark.png","scene":"b","result":"changed"}]}'
sticky_report
run MODE=gallery PAGES_URL=$GURL
# shellcheck disable=SC2016 # literal backticks
check "gallery: names the element" has '`a.desktop.dark.png` (changed)<br>in `button "Save"  x(https://evil.example)script`'
# shellcheck disable=SC2016 # literal backticks
check "gallery: no element, no line" has '| `b.desktop.dark.png` (changed) |'
check "gallery: the label cannot break the table or the code span" hasnt "<script>"

fresh report-cut-in-block
{ printf '## Visual check\n\n```diff\n'; head -c 61000 /dev/zero | tr '\0' 'x'; printf '\n```\n'; } > "$STATE/report/summary.md"
run MODE=report
bot > "$STATE/sticky"
check "cut inside a block: the block is closed" fences "$STATE/sticky"
check "cut inside a block: the note is outside it" has "_(summary truncated; the full report is in the artifact)_"

fresh report-cut-in-long-fence
{ printf '## Visual check\n\n````diff\n- a ``` b\n'; head -c 61000 /dev/zero | tr '\0' 'x'; printf '\n````\n'; } > "$STATE/report/summary.md"
run MODE=report
check "cut inside a 4-backtick block: closed with four" bash -c "grep -B2 -F '_(summary truncated' '$STATE'/comments/*.github-actions* | grep -qx '\`\`\`\`'"

fresh report-cut-after-closed-block
{ printf '## Visual check\n\n```diff\n- a\n```\n\n'; head -c 61000 /dev/zero | tr '\0' 'x'; printf '\n'; } > "$STATE/report/summary.md"
run MODE=report
check "cut after a closed block: nothing added" bash -c "[ \$(grep -c '^\`\`\`' \"$STATE\"/comments/*.github-actions*) = 2 ]"

# A narrowed check says so, lists what it rendered and what covers the rest.
NARROW_JSON='{"entries": [{"file": "assets.d.light.png", "scene": "assets", "result": "changed"}, {"file": "home.d.light.png", "scene": "home", "result": "same"}]}'
fresh narrowed
echo "$NARROW_JSON" > "$STATE/report/summary.json"
echo '<!-- visual-expect: assets, settings -->' > "$STATE/pr_body"
run MODE=report NARROWED='the visual-expect of #123 + smoke' DRIFT_COVERS=true
check "narrowed: says so, with the scenes rendered" has '> **Narrowed check:** 2 scene(s) rendered, from the visual-expect of #123 + smoke: `assets`, `home`.'
check "narrowed: drift covers the rest" has "The drift check on the default branch covers the rest after the merge, when it can judge that push"
check "narrowed: an expected scene left out is not called a typo alone" has '**Expected, but not rendered:** `settings`. Not part of this narrowed check'
check "narrowed: still the sticky comment" bash -c "head -n1 '$STATE'/comments/* | grep -qx '<!-- visual-kit:check -->'"

fresh narrowed-nodrift
rm "$STATE/report/summary.json"
run MODE=report NARROWED='the visual-expect of the PR' DRIFT_COVERS=false
check "narrowed, no report: still says so" has "> **Narrowed check:** only the scenes from the visual-expect of the PR."
check "narrowed, no drift-check: never claims cover" has "are not checked at all"

fresh full
echo "$NARROW_JSON" > "$STATE/report/summary.json"
run MODE=report NARROWED= DRIFT_COVERS=true
check "full check: says nothing of narrowing" bash -c "! grep -qi narrowed '$STATE'/comments/*"

# ── routes: visual/covers.json ─────────────────────────────────────────────
# The scenes a narrowed check renders for the files the PR changes. A real repository: git does the matching.
C="$TMP/covers-repo"
git init -q "$C"
cg() { git -C "$C" -c user.name=t -c user.email=t@t "$@"; }
# put <file>: create or change it (its path as content, plus a line per change).
put() { mkdir -p "$C/$(dirname -- "$1")"; printf '%s\n' "$1" >> "$C/$1"; }
# shellcheck disable=SC2016 # a literal file name with shell characters
for f in app.js ui/Settings.tsx ui/Old.tsx ui/Gone.tsx ui/dialogs/Hint.tsx 'ui/$(x).tsx' -dash.tsx; do put "$f"; done
mkdir -p "$C/visual"
echo '{"scenes":[
  {"name":"home","path":"/"},
  {"name":"settings","path":"/settings"},
  {"name":"hint","path":"/hint"},
  {"name":"first","path":"/1","serial":true},
  {"name":"second","path":"/2","serial":true},
  {"name":"third","path":"/3","serial":true},
  {"name":"landing","path":"/l","tags":["presentation"]}]}' > "$C/visual/scenes.json"
cg add -A; cg commit -qm base
BASE=$(cg rev-parse HEAD)

# covers <name> <covers.json or -> <changed file…>: a PR on BASE that changes those files, whose marker says "none".
covers() {
  fresh "covers-$1"
  cg reset -q --hard "$BASE"
  if [ "$2" != - ]; then printf '%s\n' "$2" > "$C/visual/covers.json"; fi
  shift 2
  local f
  for f in "$@"; do put "$f"; done
  cg add -A; cg commit -qm pr --allow-empty
  echo '<!-- visual-expect: none -->' > "$STATE/pr_body"
}
# route [VAR=value…]: the routes step on the PR.
route() {
  : > "$STATE/out"; : > "$STATE/summary"
  (cd "$C" && run MODE=routes BASE_SHA="$BASE" FORK=false SMOKE_ROUTES=home GITHUB_OUTPUT="$STATE/out" \
    GITHUB_STEP_SUMMARY="$STATE/summary" "$@")
}
routed() { grep -qx 0 "$STATE/rc" && grep -qx -- "routes=$1" "$STATE/out"; }
every() { grep -qx 0 "$STATE/rc" && ! grep -q . "$STATE/out" && grep -qF -- "Rendering all scenes: $1" "$STATE/stdout"; }
printed() { grep -qF -- "$1" "$STATE/stdout"; }
SETTINGS='{"settings":["ui/Settings.tsx"]}'

covers listed "$SETTINGS" ui/Settings.tsx
route
check "covers: a listed file adds its scene to the smoke set" routed home,settings
check "covers: the comment is told why" grep -qx "reason=the visual-expect of the PR + smoke + changed files" "$STATE/out"
check "covers: and the log" printed "Narrowed to 2 scene(s) from the visual-expect of the PR + smoke + 1 scene(s) of changed files (settings): ROUTES=home,settings"

covers unlisted "$SETTINGS" app.js
route
check "covers: an unlisted file, only the smoke set" routed home
check "covers: nothing about changed files" grep -qx "reason=the visual-expect of the PR + smoke" "$STATE/out"

covers nosmoke "$SETTINGS" ui/Settings.tsx
route SMOKE_ROUTES=
check "covers: none without a smoke set renders the covered scene" routed settings

covers nothing "$SETTINGS" app.js
route SMOKE_ROUTES=
check "covers: none, no smoke set, nothing covered: every scene" every "the visual-expect of the PR expects no change"

covers already "$SETTINGS" ui/Settings.tsx
echo '<!-- visual-expect: settings -->' > "$STATE/pr_body"
route
check "covers: a scene already selected is not added twice" routed settings,home
check "covers: nor reported" grep -qx "reason=the visual-expect of the PR + smoke" "$STATE/out"

covers renamed '{"settings":["ui/Old.tsx"],"hint":["ui/Gone.tsx"]}'
cg mv ui/Old.tsx ui/New.tsx; cg rm -q ui/Gone.tsx; cg commit -qm move
route
check "covers: a renamed or deleted file counts with its old path" routed home,settings,hint

covers star '{"settings":["ui/*.tsx"],"hint":["**/Hint.tsx"]}' ui/dialogs/Hint.tsx
route
check "covers: * stays within a directory, **/ does not" routed home,hint

covers trailing '{"settings":["ui/**"]}' ui/dialogs/Hint.tsx
route
check "covers: /** takes everything below" routed home,settings

covers serial '{"third":["app.js"]}' app.js
route
check "covers: a serial scene brings the earlier serial ones" routed home,third,first,second
check "covers: and says both" grep -qx "reason=the visual-expect of the PR + smoke + changed files + earlier serial scenes" "$STATE/out"
check "covers: names both" printed "+ 1 scene(s) of changed files (third) + 2 earlier serial scene(s) (first, second):"

covers absent - ui/Settings.tsx
route
check "covers: without the file, as before" routed home
check "covers: the same reason" grep -qx "reason=the visual-expect of the PR + smoke" "$STATE/out"
check "covers: the same log, nothing else" test "$(cat "$STATE/stdout")" = "visual-check-comment: Narrowed to 1 scene(s) from the visual-expect of the PR + smoke: ROUTES=home"

for bad in '{' '' '[]' '{"settings":"ui/Settings.tsx"}' '{"settings":[1]}' '{} {}'; do
  covers broken "$bad" ui/Settings.tsx
  route
  check "covers: '$bad' renders every scene" every "visual/covers.json is not a JSON object"
done

# Only says what to render: no harness change, even below a listed directory.
covers harness "$SETTINGS" ui/Settings.tsx
jq '. + {baseHarness: ["visual"]}' "$C/visual/scenes.json" > "$STATE/scenes.json"
cp "$STATE/scenes.json" "$C/visual/scenes.json"; cg commit -qam harness-dir
harness_base=$(cg rev-parse HEAD)
echo '{"settings":["app.js"]}' > "$C/visual/covers.json"; put app.js; cg commit -qam covers-only
route BASE_SHA="$harness_base"
check "covers: changing the file is no harness change" routed home,settings

covers unknown '{"nope":["app.js"],"landing":["app.js"],"a\nsettings":["app.js"],"settings":["app.js"]}' app.js
route
check "covers: an unknown scene is ignored, the rest works" routed home,settings
check "covers: with a warning" printed "::warning::visual/covers.json: 'nope' is not a check scene"
check "covers: a scene the check does not render is unknown" printed "'landing' is not a check scene"

covers badpattern '{"hint":["","/etc/passwd","../app.js","ui/../app.js","app.js\nx"],"settings":["app.js"]}' app.js
route
check "covers: bad patterns are ignored, the rest works" routed home,settings
check "covers: each with a warning" test "$(grep -c "::warning::visual/covers.json: pattern .* of 'hint' is empty, absolute or contains" "$STATE/stdout")" = 5

# Hostile names and patterns: neither run, nor read as an option, nor printed raw.
# shellcheck disable=SC2016 # literal
covers hostile '{"settings":["$(touch pwned).tsx","`touch pwned`","--output=pwned","-dash.tsx; touch pwned",":(top)app.js"],"$(touch pwned)\n::error::x":["app.js"],"/abs\u001b":[]}' app.js
route
check "covers: hostile patterns match nothing" routed home
check "covers: and run nothing" test ! -e "$C/pwned"
# shellcheck disable=SC2016 # literal
check "covers: hostile names are printed harmless" bash -c "! grep -q -F '\$(' '$STATE/stdout' && ! grep -q '^::error' '$STATE/stdout'"

# shellcheck disable=SC2016 # literal
covers literal '{"settings":["-dash.tsx"],"hint":["ui/$(x).tsx"]}' -dash.tsx 'ui/$(x).tsx'
route
check "covers: a leading dash or shell characters are part of the path" routed home,settings,hint

# ── routes: scenes added or edited in visual/scenes.json ─────────────────────────────
# adds <name> <jq filter> [<base>]: a PR on <base> that rewrites scenes.json with the filter; its marker says "none".
adds() {
  fresh "adds-$1"
  cg reset -q --hard "${3:-$BASE}"
  jq "$2" "$C/visual/scenes.json" > "$STATE/scenes.json"
  cp "$STATE/scenes.json" "$C/visual/scenes.json"
  cg commit -qam pr --allow-empty
  echo '<!-- visual-expect: none -->' > "$STATE/pr_body"
}
NEW='{name: "extra", path: "/extra"}'

adds one ".scenes += [$NEW]"
route
check "new scene: rendered with the smoke set" routed home,extra
check "new scene: the comment is told why" grep -qx "reason=the visual-expect of the PR + smoke + new scenes" "$STATE/out"
check "new scene: and the log" printed "Narrowed to 2 scene(s) from the visual-expect of the PR + smoke + 1 new scene(s) (extra): ROUTES=home,extra"
check "new scene: and the step summary" grep -qF "+ 1 new scene(s) (extra)" "$STATE/summary"

adds middle ".scenes |= .[:1] + [$NEW] + .[1:]"
route SMOKE_ROUTES=
check "new scene: between old ones, no smoke set" routed extra

adds named ".scenes += [$NEW]"
echo '<!-- visual-expect: extra -->' > "$STATE/pr_body"
route
check "new scene: one the marker names is not reported as added" routed extra,home
check "new scene: nor in the reason" grep -qx "reason=the visual-expect of the PR + smoke" "$STATE/out"

adds covered ".scenes += [$NEW]"
echo '{"extra":["app.js"]}' > "$C/visual/covers.json"; put app.js; cg add -A; cg commit -qm covered
route
check "new scene: covers.json does not add it again" grep -qx "reason=the visual-expect of the PR + smoke + new scenes" "$STATE/out"

adds marker ".scenes += [$NEW]"
: > "$STATE/pr_body"; : > "$STATE/closes"
route
check "new scene: no marker still renders every scene" every "no visual-expect marker"

adds format '.'
jq -c . "$C/visual/scenes.json" > "$STATE/scenes.json"; cp "$STATE/scenes.json" "$C/visual/scenes.json"; cg commit -qam compact
route
check "new scene: formatting alone is no change" routed home
check "new scene: and nothing is called new" grep -qx "reason=the visual-expect of the PR + smoke" "$STATE/out"

adds unshot '.scenes += [{name: "promo", path: "/p", tags: ["presentation"]}]'
route
check "new scene: one the check does not render is not selected" routed home

for case in \
  'removed|del(.scenes[1])|a check scene was removed or renamed' \
  'renamed|.scenes[1].name = "prefs"|a check scene was removed or renamed' \
  'reordered|.scenes |= [.[1], .[0]] + .[2:]|check scenes were reordered' \
  'serial-gained|.scenes[1].serial = true|a check scene changed its serial value' \
  'serial-lost|del(.scenes[3].serial)|a check scene changed its serial value' \
  'check-gained|.scenes[6].tags = ["check"]|a scene became or stopped being a check scene' \
  'check-lost|.scenes[1].tags = ["presentation"]|a scene became or stopped being a check scene' \
  'stills-lost|.scenes[1].stills = false|a scene became or stopped being a check scene' \
  'duplicate|.scenes += [.scenes[0]]|a scene name is used twice' \
  'top|.clock = "2026-01-01T00:00:00Z"|a top-level setting changed'; do
  name=${case%%|*}; why=${case##*|}; filter=${case#*|}; filter=${filter%|*}
  adds "$name" "$filter | .scenes += [$NEW]"
  route
  check "new scene: $name too renders every scene" every "$why in visual/scenes.json"
done

# Edited scenes: any key but the name, the check tag and `serial`.
EDIT='.scenes[1].steps = [{hover: "a"}]'
adds edited "$EDIT"
echo '<!-- visual-expect: hint -->' > "$STATE/pr_body"
route
check "edited scene: rendered with the marker's and the smoke set" routed hint,home,settings
check "edited scene: the comment is told why" grep -qx "reason=the visual-expect of the PR + smoke + edited scenes" "$STATE/out"
check "edited scene: and the log" printed "+ 1 edited scene(s) (settings): ROUTES=hint,home,settings"
check "edited scene: and the step summary" grep -qF "+ 1 edited scene(s) (settings)" "$STATE/summary"

adds edited-marker "$EDIT"
: > "$STATE/pr_body"; : > "$STATE/closes"
route
check "edited scene: no marker still renders every scene" every "no visual-expect marker"

adds edited-new "$EDIT | .scenes += [$NEW]"
route
check "edited scene: with a new one, both" routed home,settings,extra
check "edited scene: and both reasons" grep -qx "reason=the visual-expect of the PR + smoke + new scenes + edited scenes" "$STATE/out"

for filter in '.scenes[6].path = "/elsewhere"' 'del(.scenes[6])' '.scenes |= [.[6]] + .[:6]' \
  '.scenes += [{name: "promo", path: "/p", tags: ["presentation"]}]'; do
  adds presentation "$filter"
  route
  check "presentation scene: '$filter' changes nothing" routed home
  check "presentation scene: '$filter' nor the reason" grep -qx "reason=the visual-expect of the PR + smoke" "$STATE/out"
done

adds harness ".scenes += [$NEW]"
put visual/hooks.mjs; cg add -A; cg commit -qm hooks
route
check "new scene: with another harness change, every scene" every "the pull request changes the render harness"

# The fork point's copy is missing or broken.
for kind in missing broken; do
  cg reset -q --hard "$BASE"
  if [ "$kind" = missing ]; then cg rm -q visual/scenes.json; else echo '{' > "$C/visual/scenes.json"; fi
  cg commit -qam "$kind"
  bad_base=$(cg rev-parse HEAD)
  fresh "adds-$kind"
  mkdir -p "$C/visual"; cg show "$BASE:visual/scenes.json" > "$C/visual/scenes.json"; cg add -A; cg commit -qm pr
  echo '<!-- visual-expect: none -->' > "$STATE/pr_body"
  route BASE_SHA="$bad_base"
  check "new scene: a $kind fork-point scenes.json renders every scene" every "visual/scenes.json could not be compared with the fork point"
done

# Serial scenes: a new or edited one brings the later scenes it can affect.
SERIAL='{name: "writer", path: "/w", serial: true}'
adds serial-last ".scenes += [$SERIAL]"
route
check "new serial scene: last, with the earlier serial ones" routed home,writer,first,second,third

cg reset -q --hard "$BASE"
jq '.scenes += [{name: "tail", path: "/tail"}]' "$C/visual/scenes.json" > "$TMP/scenes.json"
cp "$TMP/scenes.json" "$C/visual/scenes.json"; cg commit -qam tail
in_order=$(cg rev-parse HEAD)
jq '.workers = 3' "$TMP/scenes.json" > "$C/visual/scenes.json"; cg commit -qam workers
parallel=$(cg rev-parse HEAD)
# `second` edited, or a new scene in its place before it.
EDIT_SERIAL='.scenes[4].steps = [{hover: "a"}]'
NEW_SERIAL=".scenes |= .[:4] + [$SERIAL] + .[4:]"

adds edited-parallel "$EDIT_SERIAL" "$parallel"
route BASE_SHA="$parallel" SMOKE_ROUTES=
check "edited serial scene: with workers, the serial ones before and after" routed second,third,first
check "edited serial scene: says which" printed "+ 1 edited scene(s) (second) + 1 later scene(s) (third) + 1 earlier serial scene(s) (first):"
check "edited serial scene: and the reason" grep -qx "reason=the visual-expect of the PR + edited scenes + later scenes + earlier serial scenes" "$STATE/out"

adds edited-in-order "$EDIT_SERIAL" "$in_order"
route BASE_SHA="$in_order" SMOKE_ROUTES=
check "edited serial scene: one worker, every scene after it" routed second,third,tail,first

adds new-parallel "$NEW_SERIAL" "$parallel"
route BASE_SHA="$parallel" SMOKE_ROUTES=
check "new serial scene: before existing ones, with workers" routed writer,second,third,first

adds new-in-order "$NEW_SERIAL" "$in_order"
route BASE_SHA="$in_order" SMOKE_ROUTES=
check "new serial scene: before existing ones, one worker" routed writer,second,third,tail,first

adds two ".scenes += [$SERIAL, {name: \"writer2\", path: \"/w2\", serial: true}]" "$parallel"
route BASE_SHA="$parallel"
check "new serial scenes: new ones after each other are fine" routed home,writer,writer2,first,second,third

# Names are the PR's: neither run nor printed raw, and never part of ROUTES unless plain.
# shellcheck disable=SC2016 # literal
for bad in '"$(touch pwned)"' '"a,b"' '"a\n::error::x"'; do
  adds hostile ".scenes += [{name: $bad, path: \"/x\"}]"
  route
  check "new scene: the name $bad renders every scene" every "the new scene"
  # shellcheck disable=SC2016 # literal
  check "new scene: $bad runs nothing and is printed harmless" bash -c "[ ! -e '$C/pwned' ] && ! grep -q -F '\$(' '$STATE/stdout' && ! grep -q '^::error' '$STATE/stdout'"
done

# A later scene that cannot be named would be left out.
cg reset -q --hard "$BASE"
jq '.scenes += [{name: "a,b", path: "/x", serial: true}]' "$C/visual/scenes.json" > "$STATE/scenes.json"
cp "$STATE/scenes.json" "$C/visual/scenes.json"; cg commit -qam comma
comma=$(cg rev-parse HEAD)
adds later-hostile '.scenes[3].steps = []' "$comma"
route BASE_SHA="$comma"
check "later scene: a name with a comma renders every scene" every "the later scene"

echo "visual-check-comment: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
