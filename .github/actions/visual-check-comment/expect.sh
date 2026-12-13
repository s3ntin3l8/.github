# shellcheck shell=bash
# The `<!-- visual-expect: ... -->` reader of comment.sh, shared by every mode that needs it (the report, the drift
# check and the routes of a narrowed check), so all three read the same marker: the first one in the PR body, else the
# first one in the issues the PR closes. Sourced, not run. Needs PR_BODY, PR, REPO and `gh`.

# The first `<!-- visual-expect: ... -->` in a text, empty when there is none.
marker() { printf '%s\n' "$1" | tr -d '\r' | grep -o -m1 -E '<!--[[:space:]]*visual-expect:[^>]*-->'; }

# Where the expectations come from: the PR body, else the issues the PR closes (the spec an agent worked from:
# a Task Master worker cannot edit the PR body). Prints "source<TAB>marker", nothing when no one stated any.
# A read that failed (a private repository whose token lacks `issues: read`) is reported in the comment through
# UNREAD, so a missing comparison is never silent. Do not call it in $(...): the subshell would lose UNREAD.
UNREAD=""
expected_marker() {
  local line issue body issues
  if line=$(marker "${PR_BODY:-}"); then printf 'the PR\t%s\n' "$line"; return 0; fi
  if ! issues=$(gh pr view "$PR" --repo "$REPO" --json closingIssuesReferences --jq '.closingIssuesReferences[].number' 2>/dev/null); then
    UNREAD="the issues this PR closes"
    return 0
  fi
  for issue in $issues; do
    [[ "$issue" =~ ^[0-9]+$ ]] || continue
    if ! body=$(gh issue view "$issue" --repo "$REPO" --json body --jq .body 2>/dev/null); then
      UNREAD="${UNREAD:+$UNREAD, }#$issue"
      continue
    fi
    if line=$(marker "$body"); then printf '#%s\t%s\n' "$issue" "$line"; return 0; fi
  done
  return 0
}

# The PR body as it is now, not as it was at the push: the author often writes the PR section while the check runs
# (and a re-run of a job replays the old event). Keeps the event's body when it cannot be read.
live_body() {
  local live
  if live=$(gh pr view "$PR" --repo "$REPO" --json body --jq .body 2>/dev/null); then PR_BODY=$live; fi
}
