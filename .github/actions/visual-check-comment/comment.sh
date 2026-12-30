#!/usr/bin/env bash
# The sticky PR comment of visual-check.yml: one comment per PR, found by its marker and by its author (the Actions
# bot), so a collaborator's comment that quotes the marker is never edited.
#
#   MODE=start   before rendering: say the check is running, for which commit, since when, with the run link. An
#                earlier report stays below that line (marked as the previous push's), so the PR never loses it.
#   MODE=report  after rendering: replace the comment with the report (summary.md), the fork point it was compared
#                against (BASE_SHA) and, when the
#                PR body, or an issue the PR closes, states which scenes it means to change
#                (`<!-- visual-expect: a, b -->`), what changed against that statement. A hidden line records the
#                scenes this check saw change (`<!-- visual-kit:changed: a, b -->`), for the drift check after merge.
#                A report whose `base.available` is false (the merge base does not start) compared nothing: the comment
#                says so, leaves the expectations out and records no scene. MODE=drift gives no verdict for one and
#                sets the `base-unavailable` output.
#   MODE=gallery after the report was published to GitHub Pages (PAGES_URL): put a link to it and small base / head /
#                diff images of the changed shots into the sticky comment, replacing an earlier gallery.
#   MODE=drift   on a push to the default branch, after the commit was checked against an earlier one (PARENT_SHA, "the
#                parent" below): the PRs merged in the first-parent commits since then are looked up, and the scenes that
#                changed and that none of them showed in its own check (that record) or declared in its `visual-expect`
#                are drift (another PR landed in between, or the change never went through a check).
#                Comments on the newest of those PRs, writes the job summary and sets the `drift` output; a commit that
#                changes the renderer (DOCKERFILE) is reported, not judged.
#                A scene reported `new` that the parent's visual/scenes.json already had failed to render on the parent:
#                it is named as not judged (base capture failed), not drift. A scene the parent lacked stays `new`.
#
#   MODE=routes  before rendering a narrowed check: which scenes to render (output `routes`, empty = all); routes.sh.
#
# Environment (from the workflow, never interpolated into a script):
#   MODE, REPO, PR, GH_TOKEN, RUN_URL, HEAD_SHA, REPORT_PATH, PR_BODY, BASE_SHA
#   report of a narrowed check: NARROWED (why it was narrowed), DRIFT_COVERS (`true` when the caller runs drift-check)
#   routes: BASE_SHA, SMOKE_ROUTES, FORK
#   drift: COMMIT_SHA, PARENT_SHA, DOCKERFILE (PR and PR_BODY are looked up from the commits)
#   gallery: PAGES_URL (the published report, ending in /), RUN_ID (keeps GitHub's image proxy from showing old images)
#   tests: NOW (fixed timestamp)
set -uo pipefail

# The visual-expect reader, shared by the report, the drift check and the routes of a narrowed check.
# shellcheck source=expect.sh
. "$(dirname "$0")/expect.sh"
# shellcheck source=routes.sh
. "$(dirname "$0")/routes.sh"

MARK='<!-- visual-kit:check -->'
RUNNING='<!-- visual-kit:running -->'
RECORD='<!-- visual-kit:changed:'
NOW=${NOW:-$(date -u +'%H:%M UTC')}

say() { echo "visual-check-comment: $*"; }

# The id of the sticky comment, empty when there is none. Collect first, then take the first line:
# `gh api --paginate | head -n1` takes SIGPIPE once head exits while gh still has pages to write.
sticky() {
  local ids
  ids=$(gh api "repos/$REPO/issues/$PR/comments" --paginate \
    --jq ".[] | select(.user.login == \"github-actions[bot]\" and (.body | startswith(\"$MARK\"))) | .id") || return 0
  printf '%s' "${ids%%$'\n'*}"
}

put() {
  local id=$1 body=$2
  if [ -n "$id" ]; then
    gh api -X PATCH "repos/$REPO/issues/comments/$id" -f body="$body" --silent
  else
    gh api "repos/$REPO/issues/$PR/comments" -f body="$body" --silent
  fi
}

start() {
  local id old running
  id=$(sticky)
  running="$RUNNING"$'\n'"> ⏳ **Rendering** \`${HEAD_SHA:0:7}\` (started $NOW, [run]($RUN_URL)): the merge base, then this PR."
  if [ -n "$id" ]; then
    # The earlier report, without its marker and without an earlier run's "rendering" line.
    # A failed read is not an empty comment: leave the comment (and its report) as it is rather than overwrite it.
    old=$(gh api "repos/$REPO/issues/comments/$id" --jq .body) || { say "could not read comment $id; leaving it"; return 0; }
    old=$(printf '%s\n' "$old" | sed -e "\|^$MARK\$|d" -e "\|^$RUNNING\$|,/^> ⏳/d" -e '/^> _The report below is for the previous push._$/d')
    # Two pushes before the first report leave nothing to keep: no "previous push" note over an empty comment.
    if [ -n "$(printf '%s' "$old" | tr -d '[:space:]')" ]; then
      put "$id" "$MARK"$'\n'"$running"$'\n'"> _The report below is for the previous push._"$'\n\n'"$old"
    else
      put "$id" "$MARK"$'\n'"$running"
    fi
  else
    put "" "$MARK"$'\n'"$running"
  fi
}

# The scene a summary.json entry belongs to: `.scene` (visual-kit 0.5+) or the check profile's `scene.vp.scheme.png`.
SCENE='(.scene // (.file | sub("\\.[^.]+\\.[^.]+\\.png$"; "")))'

# visual-kit 0.7+: the element a changed entry names, as inert text for a code span. The label comes from the page the
# PR renders, so only plain characters survive (no backtick, pipe, angle bracket or newline), cut to 80.
LABEL='((.element.label // "") | tostring | gsub("[^A-Za-z0-9 ._:#()\"'"'"'/,+=-]"; "") | .[0:80])'

# visual-kit 0.7+: a changed entry's text diff as at most 12 lines of at most 120 characters, inert inside a ``` block
# (a backtick becomes a quote, so no line can close the block).
TEXT='([(.text.lines // [])[] | tostring | gsub("`"; "'"'"'") | gsub("[\r\n]"; " ") | .[0:120]] | .[0:12])'

# shellcheck disable=SC2016 # literal backticks
unread_line() { printf '_Visual expectations: could not read %s (a private repository needs `issues: read` for this job)._\n' "$UNREAD"; }

# What changed against the stated `<!-- visual-expect: ... -->`: empty when nobody stated any.
expectations() {
  local summary=$1 line names changed all found source
  # Not $(expected_marker): a subshell would lose UNREAD.
  local tmp
  tmp=$(mktemp) || return 0
  expected_marker > "$tmp"
  found=$(cat "$tmp"); rm -f "$tmp"
  if [ -z "$found" ]; then
    [ -z "$UNREAD" ] || unread_line
    return 0
  fi
  source=${found%%$'\t'*}
  line=${found#*$'\t'}
  # Scene names only: anything else in the list is dropped, never passed on.
  names=$(printf '%s' "$line" | sed -E 's/<!--[[:space:]]*visual-expect://; s/-->$//' | tr ',[:space:]' '\n' | grep -E '^[A-Za-z0-9._/-]+$' | sort -u)
  changed=$(jq -r "[.entries[] | select(.result != \"same\") | $SCENE] | unique | .[]" "$summary") || return 0
  all=$(jq -r "[.entries[] | $SCENE] | unique | .[]" "$summary") || return 0
  if [ "$names" = none ]; then names=""; fi
  # shellcheck disable=SC2016 # literal backticks
  local fmt='s/.*/`&`/'
  local expected unexpected unchanged missing
  expected=$(comm -12 <(printf '%s\n' "$names" | sed '/^$/d') <(printf '%s\n' "$changed" | sed '/^$/d') | sed "$fmt" | paste -sd, - | sed 's/,/, /g')
  unexpected=$(comm -13 <(printf '%s\n' "$names" | sed '/^$/d') <(printf '%s\n' "$changed" | sed '/^$/d') | sed "$fmt" | paste -sd, - | sed 's/,/, /g')
  unchanged=$(comm -23 <(printf '%s\n' "$names" | sed '/^$/d') <(printf '%s\n' "$changed" | sed '/^$/d') | comm -12 - <(printf '%s\n' "$all" | sed '/^$/d') | sed "$fmt" | paste -sd, - | sed 's/,/, /g')
  missing=$(comm -23 <(printf '%s\n' "$names" | sed '/^$/d') <(printf '%s\n' "$all" | sed '/^$/d') | sed "$fmt" | paste -sd, - | sed 's/,/, /g')
  printf '### Against the visual expectations of %s\n\n' "$source"
  if [ -z "$names" ]; then printf 'No visual change is expected.\n\n'; fi
  [ -z "$expected" ] || printf -- '- ✅ Changed as expected: %s\n' "$expected"
  [ -z "$unexpected" ] || printf -- '- ⚠️ **Changed, not expected:** %s. Say why in the PR, or fix it.\n' "$unexpected"
  [ -z "$unchanged" ] || printf -- '- ⚠️ **Expected, but unchanged:** %s. The change does not show there.\n' "$unchanged"
  # shellcheck disable=SC2016 # literal backticks
  local why='No such scene in this check (a typo, or it needs a scene in `visual/scenes.json`).'
  # shellcheck disable=SC2016 # literal backticks
  if [ -n "${NARROWED:-}" ]; then why='Not part of this narrowed check: a `visual-expect` edited after it started (push again), or a typo.'; fi
  [ -z "$missing" ] || printf -- '- ⚠️ **Expected, but not rendered:** %s. %s\n' "$missing" "$why"
  if [ -z "$expected$unexpected$unchanged$missing" ]; then printf -- '- ✅ Nothing changed, as expected.\n'; fi
  # An unreadable issue next to a readable one: the comparison above may be against the wrong spec.
  if [ -n "$UNREAD" ]; then printf '\n'; unread_line; fi
}

# What a narrowed check says first: that it left scenes out, which ones it rendered, and what covers the rest.
narrowed_line() {
  local json=$1 scenes="" n=0 rest
  # Names from the report, which the PR's code wrote: only plain ones reach the comment.
  if [ -f "$json" ]; then
    scenes=$(jq -r "[.entries[] | $SCENE] | unique | .[]" "$json" 2>/dev/null | grep -E '^[A-Za-z0-9._-]+$') || scenes=""
  fi
  # shellcheck disable=SC2016 # literal backticks
  rest='The other scenes are not checked at all: the caller does not run `drift-check`.'
  # shellcheck disable=SC2016 # literal backticks
  if [ "${DRIFT_COVERS:-}" = true ]; then rest='The drift check on the default branch covers the rest after the merge, when it can judge that push (see its `drift` job).'; fi
  if [ -n "$scenes" ]; then
    n=$(printf '%s\n' "$scenes" | wc -l | tr -d ' ')
    # shellcheck disable=SC2016 # literal backticks
    printf '> **Narrowed check:** %s scene(s) rendered, from %s: %s. %s' "$n" "$NARROWED" "$(printf '%s\n' "$scenes" | sed 's/.*/`&`/' | paste -sd, - | sed 's/,/, /g')" "$rest"
  else
    printf '> **Narrowed check:** only the scenes from %s. %s' "$NARROWED" "$rest"
  fi
}

# visual-kit writes `base.available: false` when the compared commit does not start: it rendered the working tree alone,
# every entry reads `new`, and nothing was compared. A report without the field had a comparison.
no_base() { [ -f "$1" ] && jq -e '.base.available == false' "$1" >/dev/null 2>&1; }

report() {
  local summary="$REPORT_PATH/summary.md" json="$REPORT_PATH/summary.json" body expect
  if [ -f "$summary" ]; then
    # An issue comment holds at most 65536 characters: cut at 60000 bytes and let iconv drop a multi-byte character
    # the cut may have split (iconv -c still exits 1 on an incomplete tail; the valid prefix is what we want).
    body=$(head -c 60000 "$summary" | iconv -f UTF-8 -t UTF-8 -c 2>/dev/null || true)
    if [ "$(wc -c < "$summary")" -gt 60000 ]; then
      # A cut inside a ``` block (visual-kit 0.7+ puts text diffs in them) would turn the rest of the comment into code.
      # The fence can be longer than three (visual-kit sizes it past any backtick run in the page text): close the open
      # one with its own fence. A line of at least as many backticks and nothing else closes; any other run opens.
      local open_fence
      open_fence=$(printf '%s\n' "$body" | awk '
        match($0, /^````*/) { run = substr($0, 1, RLENGTH)
          if (open == "") open = run
          else if (length(run) >= length(open) && $0 ~ /^`+[[:space:]]*$/) open = "" }
        END { print open }')
      if [ -n "$open_fence" ]; then body="$body"$'\n'"$open_fence"; fi
      body="$body"$'\n\n'"_(summary truncated; the full report is in the artifact)_"
    fi
    if [[ "${BASE_SHA:-}" =~ ^[0-9a-f]{40}$ ]] && ! no_base "$json"; then
      body="$body"$'\n\n'"_Compared against the fork point \`${BASE_SHA:0:7}\`: newer commits on the base branch are not part of this diff._"
    fi
  else
    body="## Visual check"$'\n\n'"The check produced no report; see the run log."
  fi
  if [ -n "${NARROWED:-}" ]; then body="$(narrowed_line "$json")"$'\n\n'"$body"; fi
  # Nothing of the report's `base.reason` or `base.log` goes in here: they are the app's own output.
  if no_base "$json"; then body="> ⚠️ **No comparison:** the merge base does not start, so this report shows this pull request's render alone."$'\n\n'"$body"; fi
  if [ -f "$json" ] && ! no_base "$json"; then
    live_body
    # Before the table's details: what the author has to look at first.
    expect=$(expectations "$json" 2>/dev/null) || expect=""
    [ -z "$expect" ] || body="$body"$'\n\n'"$expect"
  fi
  body="$MARK"$'\n'"$body"$'\n\n'"[Full report (before / after / diff)]($RUN_URL) is the \`visual-check-report\` artifact of this run."
  # What this check saw change, for the drift check on the default branch once the PR is merged (MODE=drift).
  if [ -f "$json" ]; then
    local seen
    seen=$(jq -r "[.entries[] | select(.result != \"same\") | $SCENE] | unique | join(\", \")" "$json" 2>/dev/null) || seen=""
    # Without a comparison no scene was shown as changed: recording them would hide later drift.
    if no_base "$json"; then seen=""; fi
    if [ -n "$seen" ]; then body="$body"$'\n'"$RECORD $seen -->"; else body="$body"$'\n'"$RECORD none -->"; fi
  fi
  put "$(sticky)" "$body"
}

# Scene names from a `<!-- visual-...: a, b -->` line: names only, anything else dropped; `none` means no scene.
names_of() { printf '%s' "$1" | sed -E 's/<!--[[:space:]]*visual-[a-z:-]*:[[:space:]]*//; s/-->$//' | tr ',[:space:]' '\n' | grep -E '^[A-Za-z0-9._/-]+$' | grep -vx none | sort -u; }

DRIFT_MARK='<!-- visual-kit:drift -->'

# The bot's drift comment on a PR (one per PR, updated by later pushes), empty when there is none.
drift_comment() {
  local ids
  ids=$(gh api "repos/$REPO/issues/$PR/comments" --paginate \
    --jq ".[] | select(.user.login == \"github-actions[bot]\" and (.body | startswith(\"$DRIFT_MARK\"))) | .id") || return 0
  printf '%s' "${ids%%$'\n'*}"
}

# visual-kit 0.7+: what changed in each drifted scene (its first changed shot that recorded something): the element
# and the text diff. At most DRIFT_DETAIL_MAX scenes; nothing for reports without that data.
DRIFT_DETAIL_MAX=${DRIFT_DETAIL_MAX:-5}
drift_detail() {
  local json=$1 scenes=$2 scene n=0 out="" entry file label lines
  while IFS= read -r scene; do
    [ -n "$scene" ] || continue
    entry=$(jq -c --arg s "$scene" "[.entries[] | select(.result == \"changed\" and $SCENE == \$s) | {file, label: $LABEL, lines: $TEXT} | select(.label != \"\" or (.lines | length) > 0)][0] // empty" "$json" 2>/dev/null) || entry=""
    [ -n "$entry" ] || continue
    n=$((n + 1)); [ "$n" -le "$DRIFT_DETAIL_MAX" ] || break
    file=$(jq -r .file <<<"$entry"); label=$(jq -r .label <<<"$entry"); lines=$(jq -r '.lines[]' <<<"$entry")
    [[ "$file" =~ ^[A-Za-z0-9._-]+\.png$ ]] || file=""
    out="$out"$'\n'"**\`$scene\`**${file:+ (\`$file\`)}${label:+, in \`$label\`}"
    [ -z "$lines" ] || out="$out"$'\n\n''```diff'$'\n'"$lines"$'\n''```'
    out="$out"$'\n'
  done <<<"$scenes"
  [ -z "$out" ] || printf '#### What changed\n%s' "$out"
}

drift() {
  local json="$REPORT_PATH/summary.json" short=${COMMIT_SHA:0:7} changed base_failed parent_scenes declared="" sources=() id comment record found unexpected list body
  output() { if [ -n "${GITHUB_OUTPUT:-}" ]; then printf '%s\n' "$1" >> "$GITHUB_OUTPUT"; fi; }
  note() { printf '%s\n' "$1" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"; say "$1"; }
  # judged=true only once a verdict exists: the drift job reports "could not judge" for anything else.
  judged() { output "judged=true"; output "drift=$1"; }
  if [ ! -f "$json" ]; then note "No report for \`$short\`: drift could not be judged (see the check step)."; return 0; fi
  # No verdict: the drift job warns when this commit's own render was filed, and fails otherwise.
  if no_base "$json"; then
    output "base-unavailable=true"
    note "Drift not checked: the compared commit does not start (\`$short\` against \`${PARENT_SHA:0:7}\`)."
    return 0
  fi
  # visual-kit's report has no field for "the base capture failed": a scene that failed on the parent is just missing
  # there, so its entries read `new`, as a scene added by the commit does. What tells them apart is the parent's own
  # scene list: a `new` entry of a scene the parent already had cannot have been added by this commit, so it was not
  # judged (the scene failed on the base). A scene absent from the parent stays new, and drift unless declared.
  # A parent whose list cannot be read judges nothing differently from before.
  parent_scenes=""
  # An empty PARENT_SHA would make `git show ":path"` read the index, i.e. this commit's own list.
  if [ -n "${PARENT_SHA:-}" ]; then
    parent_scenes=$(git show "$PARENT_SHA:visual/scenes.json" 2>/dev/null | jq -c '[(.scenes // [])[]?.name | strings]' 2>/dev/null) || parent_scenes=""
  fi
  [ -n "$parent_scenes" ] || parent_scenes='[]'
  changed=$(jq -r --argjson parent "$parent_scenes" "[.entries[] | select(.result != \"same\" and (.result != \"new\" or (($SCENE) as \$s | \$parent | index(\$s) | not))) | $SCENE] | unique | .[]" "$json") || { note "Unreadable report: drift could not be judged."; return 0; }
  base_failed=$(jq -r --argjson parent "$parent_scenes" "[.entries[] | select(.result == \"new\" and (($SCENE) as \$s | \$parent | index(\$s))) | $SCENE] | unique | .[]" "$json" 2>/dev/null) || base_failed=""
  if [ -n "$base_failed" ]; then
    # shellcheck disable=SC2016 # literal backticks
    note "\`$short\`: not judged (base capture failed): $(printf '%s\n' "$base_failed" | sed 's/.*/`&`/' | paste -sd, - | sed 's/,/, /g'). \`${PARENT_SHA:0:7}\` lists the scene but has no render of it, so there is nothing to compare."
  fi
  if [ -z "$changed" ]; then
    if [ -z "$base_failed" ]; then note "No scene changed in \`$short\` against \`${PARENT_SHA:0:7}\`."; else note "\`$short\`: nothing else changed against \`${PARENT_SHA:0:7}\`."; fi
    judged false; return 0
  fi
  if [ -n "${DOCKERFILE:-}" ] && ! git diff --quiet "$PARENT_SHA" "$COMMIT_SHA" -- "$DOCKERFILE" 2>/dev/null; then
    note "\`$short\` changes the renderer ($DOCKERFILE): $(printf '%s\n' "$changed" | wc -l | tr -d ' ') scene(s) moved with it. Not judged as drift."
    judged false
    return 0
  fi
  # Every PR merged since PARENT_SHA, newest first: a push whose run was dropped left its change to this one.
  local range="" sha number prs=() unjudged="" whose="its" by="" others=""
  if [ -n "${PARENT_SHA:-}" ]; then range=$(git rev-list --first-parent "$PARENT_SHA..$COMMIT_SHA" 2>/dev/null) || range=""; fi
  [ -n "$range" ] || range=$COMMIT_SHA
  for sha in $range; do
    if ! number=$(gh api "repos/$REPO/commits/$sha/pulls" --jq '[.[] | select(.merged_at != null)][0].number // empty' 2>/dev/null); then
      # A failed lookup is not "no pull request": its declarations would be missing, so there is no verdict.
      note "\`$short\`: the pull request of commit \`${sha:0:7}\` could not be looked up, so drift is not judged."
      return 0
    fi
    [[ "$number" =~ ^[0-9]+$ ]] || continue
    [[ " ${prs[*]} " == *" $number "* ]] || prs+=("$number")
  done
  # A PR that cannot be judged leaves the range unjudged. An unreadable comment returns at once (no verdict, the
  # drift job fails), so a fork or an old record found first must not hide it.
  for PR in "${prs[@]}"; do
    if [ "${#prs[@]}" -gt 1 ]; then whose="#$PR's"; fi
    # What the PR's own check showed its reviewer: the record in its sticky comment.
    id=$(sticky)
    if [ -n "$id" ]; then
      if ! comment=$(gh api "repos/$REPO/issues/comments/$id" --jq .body 2>/dev/null); then
        note "\`$short\` (#$PR): its visual check comment could not be read, so drift is not judged for it."
        return 0
      fi
      if record=$(printf '%s\n' "$comment" | grep -o -m1 -E "${RECORD}[^>]*-->"); then
        declared=$(printf '%s\n%s\n' "$declared" "$(names_of "$record")"); sources+=("$whose visual check")
      else
        # Checked before checks recorded what they saw: its reviewer saw a report this run cannot read back.
        unjudged=${unjudged:-"\`$short\` (#$PR): its visual check predates the record of changed scenes, so drift is not judged for it. Changed: $(printf '%s\n' "$changed" | paste -sd, - | sed 's/,/, /g')."}
        continue
      fi
    elif [ "$(gh pr view "$PR" --repo "$REPO" --json isCrossRepository --jq .isCrossRepository 2>/dev/null)" = true ]; then
      # A fork's check never comments, so there is no record to read.
      unjudged=${unjudged:-"\`$short\` (#$PR) came from a fork, whose check posts no record: drift is not judged for it."}
      continue
    fi
    # What the PR declared (its body, else the issues it closes).
    # shellcheck disable=SC2034 # read by expected_marker (expect.sh)
    PR_BODY=$(gh pr view "$PR" --repo "$REPO" --json body --jq .body 2>/dev/null) || PR_BODY=""
    found=$(expected_marker)
    if [ -n "$found" ]; then
      declared=$(printf '%s\n%s\n' "$declared" "$(names_of "${found#*$'\t'}")"); sources+=("$whose visual-expect (${found%%$'\t'*})")
    fi
  done
  if [ -n "$unjudged" ]; then
    note "$unjudged"
    judged false
    return 0
  fi
  # The newest merged PR gets the comment.
  PR=${prs[0]:-}
  if [ -n "$PR" ]; then
    by=$(printf '#%s\n' "${prs[@]}" | paste -sd, - | sed 's/,/, /g')
    if [ "${#prs[@]}" -gt 1 ]; then others=$(printf '#%s\n' "${prs[@]:1}" | paste -sd, - | sed 's/,/, /g'); fi
  fi
  unexpected=$(comm -23 <(printf '%s\n' "$changed" | sed '/^$/d' | sort -u) <(printf '%s\n' "$declared" | sed '/^$/d' | sort -u))
  if [ -z "$unexpected" ]; then
    note "\`$short\`: every changed scene was shown or declared by $by. No drift."
    judged false
    return 0
  fi
  # shellcheck disable=SC2016 # literal backticks
  list=$(printf '%s\n' "$unexpected" | sed 's/.*/`&`/' | paste -sd, - | sed 's/,/, /g')
  judged true
  output "scenes=$(printf '%s\n' "$unexpected" | paste -sd, -)"
  local detail
  detail=$(drift_detail "$json" "$unexpected")
  if [ -n "$PR" ]; then
    local against="nothing: no visual check ran on it and it declared no visual-expect"
    if [ "${#sources[@]}" -gt 0 ]; then against=$(printf '%s\n' "${sources[@]}" | paste -sd'|' - | sed 's/|/ and /g'); fi
    local finding="\`$short\` changes $list, which this PR did not show or declare"
    if [ -n "$others" ]; then finding="the merges up to \`$short\` change $list, which none of the pull requests merged since then showed or declared: this one and $others"; fi
    body="$DRIFT_MARK"$'\n'"### ⚠️ Visual drift on \`main\` after this merge"$'\n\n'"Checked against \`${PARENT_SHA:0:7}\`, $finding (compared with $against)."$'\n\n'"Usually another PR landed between this PR's last visual check and its merge and the two interact, or the change went in without a check. Look at the [report]($RUN_URL) (the \`visual-check-report\` artifact) and fix it, or say here why it is intended."
    [ -z "$detail" ] || body="$body"$'\n\n'"$detail"
    if [ -n "$UNREAD" ]; then body="$body"$'\n\n'"$(unread_line)"; fi
    id=$(drift_comment)
    if [ -n "$id" ]; then
      gh api -X PATCH "repos/$REPO/issues/comments/$id" -f body="$body" --silent || say "could not update the drift comment on #$PR"
    else
      gh api "repos/$REPO/issues/$PR/comments" -f body="$body" --silent || say "could not comment on #$PR"
    fi
  else
    local finding="\`$short\` changes $list and came from no merged pull request"
    if [ "$(printf '%s\n' "$range" | wc -l)" -gt 1 ]; then finding="The commits after \`${PARENT_SHA:0:7}\` up to \`$short\` change $list and came from no merged pull request"; fi
    body="### ⚠️ Visual drift on \`main\`"$'\n\n'"$finding, so nothing declared it."
    [ -z "$detail" ] || body="$body"$'\n\n'"$detail"
  fi
  printf '%s\n' "$body" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"
  say "drift in $short: $list"
}

GALLERY='<!-- visual-kit:gallery -->'
GALLERY_END='<!-- /visual-kit:gallery -->'
GALLERY_MAX=${GALLERY_MAX:-10}

gallery() {
  local json="$REPORT_PATH/summary.json" id body rows block more n v
  [[ "${PAGES_URL:-}" =~ ^https://[A-Za-z0-9.-]+/[A-Za-z0-9._/-]*/$ ]] || { say "no usable PAGES_URL; no gallery"; return 0; }
  [ -f "$json" ] || { say "no summary.json; no gallery"; return 0; }
  id=$(sticky)
  [ -n "$id" ] || { say "no sticky comment to add the gallery to"; return 0; }
  body=$(gh api "repos/$REPO/issues/comments/$id" --jq .body) || { say "could not read comment $id"; return 0; }
  v="?v=${RUN_ID:-0}"
  # Changed shots first, then new and removed ones; file names only from the report, checked against a strict pattern.
  rows=$(jq -r "[.entries[] | select(.result != \"same\")] | sort_by(if .result == \"changed\" then 0 else 1 end) | .[] | \"\\(.result)\\t\\(.file)\\t\\($LABEL)\"" "$json") || rows=""
  n=0; block=""
  while IFS=$'\t' read -r result file label; do
    [ -n "$file" ] || continue
    [[ "$file" =~ ^[A-Za-z0-9._-]+\.png$ ]] || continue
    # The report comes from the PR's code: only the results it can have reach the comment.
    case "$result" in changed|new|removed) ;; *) continue ;; esac
    n=$((n + 1))
    [ "$n" -le "$GALLERY_MAX" ] || continue
    local base="—" head="—" diff="—"
    [ "$result" = new ] || base="<a href=\"${PAGES_URL}base/$file\"><img src=\"${PAGES_URL}base/$file$v\" width=\"220\"></a>"
    [ "$result" = removed ] || head="<a href=\"${PAGES_URL}head/$file\"><img src=\"${PAGES_URL}head/$file$v\" width=\"220\"></a>"
    [ "$result" != changed ] || diff="<a href=\"${PAGES_URL}diff/$file\"><img src=\"${PAGES_URL}diff/$file$v\" width=\"220\"></a>"
    local what="\`$file\` ($result)"
    [ -z "$label" ] || what="$what<br>in \`$label\`"
    block="$block"$'\n'"| $what | $base | $head | $diff |"
  done <<< "$rows"
  more=""
  if [ "$n" -gt "$GALLERY_MAX" ]; then more=$'\n\n'"_and $((n - GALLERY_MAX)) more in the report._"; fi
  if [ "$n" -eq 0 ]; then
    block="$GALLERY"$'\n'"[Browse the full report](${PAGES_URL}) · [all shots](${PAGES_URL}shots.html)"$'\n'"$GALLERY_END"
  else
    block="$GALLERY"$'\n'"### Changed shots ([browse the full report](${PAGES_URL}) · [all shots](${PAGES_URL}shots.html))"$'\n\n'"| shot | base | head | diff |"$'\n'"| --- | --- | --- | --- |$block$more"$'\n'"$GALLERY_END"
  fi
  # Drop an earlier gallery, then put this one just above the report's closing link line.
  body=$(printf '%s\n' "$body" | sed "\|^$GALLERY\$|,\|^$GALLERY_END\$|d")
  body=$(printf '%s\n' "$body" | awk -v block="$block" '
    /^\[Full report \(before \/ after \/ diff\)\]/ && !done { print block; print ""; done = 1 }
    { print }
    END { if (!done) { print ""; print block } }')
  put "$id" "$body"
}

case "${MODE:-}" in
  start) start || say "could not post the progress comment (the check goes on)" ;;
  report) report ;;
  drift) drift ;;
  gallery) gallery ;;
  routes) routes ;;
  *) say "unknown MODE '${MODE:-}'"; exit 1 ;;
esac
