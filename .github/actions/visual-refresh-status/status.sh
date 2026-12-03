#!/usr/bin/env bash
# Feedback for visual-refresh.yml. Never decides anything: it only reports, and the caller runs it with
# continue-on-error, so a bug here can never fail or block a refresh.
#
#   MODE=ack     at the start of a run, outside the one-refresh-at-a-time group: for a `/refresh-screenshots`
#                comment, react 👀 and post (or extend) one status comment on the PR that was commented on, saying
#                when the rolling PR was last rendered or checked and whether this run waits behind another one.
#   MODE=report  after the refresh job, whatever its result: record the outcome on the open rolling PR's body
#                (also for runs that found nothing to change, so "opened 3 days ago" never reads as "3 days stale"),
#                then, for a comment, finish the status line and react 🚀 / 👍 / 😕.
#
# Environment (all from the workflow, never interpolated into a template):
#   MODE, LABEL, BRANCH, REPO, RUN_ID, RUN_URL, BASE_BRANCH, EVENT_NAME, GH_TOKEN
#   comment runs: COMMENT_ID, PR_NUMBER, ACTOR
#   report:       RESULT (needs.refresh.result), BASE_SHA, REFRESH, CMP_OUTCOME, PUSHED, BEYOND, MAX_DIFF_PIXELS, PR,
#                 ALLOWED (the ack job's output)
#   tests:        NOW (fixed timestamp)
set -uo pipefail

LABEL=${LABEL:-}
[ -n "$LABEL" ] || LABEL=${BRANCH#bot/}
NOW=${NOW:-$(date -u +'%Y-%m-%d %H:%M UTC')}
LAST_MARK='<!-- visual-refresh:last -->'

say() { echo "visual-refresh-status: $*"; }

out() { [ -n "${GITHUB_OUTPUT:-}" ] && echo "$1" >> "$GITHUB_OUTPUT"; return 0; }

react() {
  [ -n "${COMMENT_ID:-}" ] || return 0
  gh api -X POST "repos/$REPO/issues/comments/$COMMENT_ID/reactions" -f content="$1" --silent \
    || say "could not add the $1 reaction"
}

# The open rolling PR for BRANCH: "number<TAB>body-line" of its last-refresh marker (empty when none).
rolling_pr() {
  gh pr list --repo "$REPO" --head "$BRANCH" --state open --json number --jq '.[0].number // empty' 2>/dev/null
}
last_line() {
  local pr=$1
  [ -n "$pr" ] || return 0
  gh pr view "$pr" --repo "$REPO" --json body --jq .body 2>/dev/null | grep -F -- "$LAST_MARK" | head -n 1 \
    | sed -e "s|$LAST_MARK||" -e 's/^_//' -e 's/_$//'
}

# Upserts this job's line in the status comment for COMMENT_ID on PR_NUMBER (created on first use).
status_line() {
  local text=$1 mark="<!-- visual-refresh-status:$COMMENT_ID -->" line_mark="<!-- vr:$LABEL -->" id body
  [ -n "${COMMENT_ID:-}" ] && [ -n "${PR_NUMBER:-}" ] || return 0
  id=$(gh api "repos/$REPO/issues/$PR_NUMBER/comments" --paginate \
        --jq ".[] | select(.body | contains(\"$mark\")) | .id" 2>/dev/null | head -n 1)
  if [ -n "$id" ]; then
    body=$(gh api "repos/$REPO/issues/comments/$id" --jq .body 2>/dev/null) || { say "could not read comment $id"; return 0; }
  else
    body="$mark
**/refresh-screenshots** by @${ACTOR:-someone} · [run]($RUN_URL)
"
  fi
  body=$(printf '%s\n' "$body" | grep -v -F -- "$line_mark")
  body="$body
$line_mark- **$LABEL**: $text"
  if [ -n "$id" ]; then
    gh api -X PATCH "repos/$REPO/issues/comments/$id" -f body="$body" --silent || say "could not update comment $id"
  else
    gh api -X POST "repos/$REPO/issues/$PR_NUMBER/comments" -f body="$body" --silent || say "could not post the status comment"
  fi
}

# Other runs of this same workflow that are running or queued (this run excluded): what a new run waits behind.
waiting_behind() {
  local wf
  wf=$(gh api "repos/$REPO/actions/runs/$RUN_ID" --jq .workflow_id 2>/dev/null) || return 0
  [ -n "$wf" ] || return 0
  for s in in_progress queued; do
    gh api "repos/$REPO/actions/workflows/$wf/runs?status=$s&per_page=20" \
      --jq ".workflow_runs[] | select(.id != $RUN_ID) | .html_url" 2>/dev/null
  done | head -n 1
}

writer() {
  local perm
  perm=$(gh api "repos/$REPO/collaborators/${ACTOR:-}/permission" --jq .permission 2>/dev/null) || return 1
  case "$perm" in admin|maintain|write) return 0 ;; *) return 1 ;; esac
}

ack() {
  if [ "${EVENT_NAME:-}" != issue_comment ]; then out allowed=true; return 0; fi
  # The refresh job's own check is the authoritative one; this only keeps a refused command from getting a
  # status comment on top of the refusal it already gets.
  if ! writer; then out allowed=false; say "commenter is not a writer: no status"; return 0; fi
  out allowed=true
  react eyes
  local pr last behind text
  pr=$(rolling_pr)
  last=$(last_line "$pr")
  behind=$(waiting_behind)
  if [ -n "$behind" ]; then text="⏳ queued behind [another refresh]($behind)"; else text="⏳ running"; fi
  if [ -n "$last" ]; then
    text="$text. Before this run: #$pr — $last"
  elif [ -n "$pr" ]; then
    text="$text. #$pr has no refresh on record yet."
  else
    text="$text. No rolling PR is open."
  fi
  status_line "$text"
}

record_on_pr() {
  local pr=$1 line=$2 body
  [ -n "$pr" ] || return 0
  body=$(gh pr view "$pr" --repo "$REPO" --json body --jq .body 2>/dev/null) || { say "could not read #$pr"; return 0; }
  body=$(printf '%s\n' "$body" | grep -v -F -- "$LAST_MARK")
  body="$body

${LAST_MARK}_${line}_"
  gh pr edit "$pr" --repo "$REPO" --body "$body" >/dev/null || say "could not update #$pr"
}

report() {
  local base=${BASE_SHA:-} pr=${PR:-} text="" body_line="" emoji=""
  local short=${base:0:7}
  [ -n "$pr" ] || pr=$(rolling_pr)
  local from="from \`$BASE_BRANCH\` @ $short"
  case "${RESULT:-}" in
    success)
      if [ "${REFRESH:-}" = true ] && [ "${PUSHED:-}" = true ]; then
        emoji=rocket
        text="✅ updated #$pr: ${BEYOND:-?} file(s) changed, rendered $from"
        body_line="Last refresh: $NOW, rendered $from: ${BEYOND:-?} file(s) differ ([run]($RUN_URL))."
      elif [ "${REFRESH:-}" = true ]; then
        emoji=+1
        text="✅ already up to date: #$pr holds this render ($from)"
        body_line="Last checked: $NOW $from: this PR still holds the current render ([run]($RUN_URL))."
      else
        emoji=+1
        local why="no image differs by more than ${MAX_DIFF_PIXELS:-the tolerance} px"
        [ "${CMP_OUTCOME:-}" = unchanged ] && why="nothing changed"
        if [ -n "$pr" ]; then
          text="✅ \`$BASE_BRANCH\` is already current ($why, $from); #$pr is no longer needed"
          body_line="Last checked: $NOW $from: $why, so \`$BASE_BRANCH\`'s committed images are current and this PR is no longer needed ([run]($RUN_URL))."
        else
          text="✅ \`$BASE_BRANCH\` is already current ($why, $from); no PR needed"
        fi
      fi
      [ -z "$body_line" ] || record_on_pr "$pr" "$body_line"
      ;;
    cancelled)
      emoji=confused
      text="⚠️ cancelled (stopped, or dropped from the refresh queue). Comment again to retry."
      ;;
    skipped)
      emoji=""
      text="⏭️ skipped"
      ;;
    *)
      emoji=confused
      text="❌ failed: see the [run]($RUN_URL)"
      ;;
  esac
  say "$LABEL: $text"
  if [ "${EVENT_NAME:-}" = issue_comment ] && [ "${ALLOWED:-true}" = true ]; then
    status_line "$text"
    [ -z "$emoji" ] || react "$emoji"
  fi
}

# In a subshell so that even an error `set -u` turns fatal ends there: the script itself always exits 0.
(
  case "${MODE:-}" in
    ack) ack ;;
    report) report ;;
    *) say "unknown MODE '${MODE:-}'" ;;
  esac
) || say "reporting failed (exit $?); the refresh itself is unaffected"
exit 0
