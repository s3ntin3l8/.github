#!/usr/bin/env bash
# Publishes a visual-kit report to the repository's GitHub Pages site (visual-check.yml's `pages` input).
#
# The site (`pr-<n>/` per pull request, `main/` for the default branch's latest push, an index, and `.nojekyll`) is kept
# as one parentless commit, force-pushed with a lease on the commit it read and retried when another publish won the
# race, so it never grows a history. WHERE it is kept follows the repository's Pages source, so a repository migrates by
# switching that setting and nothing breaks before it does:
#   "GitHub Actions"        STATE_REF (`refs/visual-reports/site`). Not under refs/heads/*, so the default refspec of
#                           `git clone` / `git fetch` never downloads report content. The `deploy` output is `true`, and
#                           visual-check.yml's deploy job puts the ref's content on Pages. While the ref does not exist
#                           yet, the site is seeded from BRANCH, so existing reports survive the switch.
#   "Deploy from a branch"  refs/heads/BRANCH (`visual-reports`), which Pages builds itself, as before.
#
# What stays: reports of open pull requests, and of those closed within KEEP_CLOSED_DAYS, so a merged PR's comment keeps
# working links and images for a while. Images no page links are dropped (see `trim`): they were over 90% of the site.
# While the site is larger than MAX_SITE_MB, the reports of the pull requests closed longest ago go early (see `fit`): in
# a busy repository a few days of reports pass GitHub's 1 GB limit, so no number of days alone keeps the site under it.
# Only static files are published: the report is produced by the pull request's code, so anything but HTML, PNG, JSON,
# Markdown, CSS and text (or a symlink) is refused.
#
# Environment: REPORT, SLOT, REPO, GH_TOKEN, KEEP_CLOSED_DAYS (default 30), MAX_SITE_MB (default 900), STATE_REF, BRANCH;
# tests: REMOTE (a local repository instead of GitHub), NO_PAGES_API (with PAGES_SOURCE: `workflow` or `legacy`).
set -euo pipefail

say() { echo "visual-report-pages: $*"; }
die() { echo "::error::visual-report-pages: $*"; exit 1; }

[[ "$SLOT" =~ ^(pr-[0-9]+|main)$ ]] || die "slot must be pr-<number> or main, not '$SLOT'"
[ -f "$REPORT/index.html" ] || die "no index.html in $REPORT: nothing to publish"
if [ -n "$(find "$REPORT" -type l -print -quit)" ]; then die "the report holds a symlink: refusing to publish it"; fi
# `|| true`: with many offending files `head` exits early and `find` dies of SIGPIPE; the list is still enough to explain.
bad=$(find "$REPORT" -type f ! \( -name '*.html' -o -name '*.png' -o -name '*.json' -o -name '*.md' -o -name '*.css' -o -name '*.txt' \) | head -3 || true)
[ -z "$bad" ] || die "the report holds files that are not static report files: $(printf '%s ' "$bad")"
REPORT=$(cd "$REPORT" && pwd)
REMOTE=${REMOTE:-https://x-access-token:${GH_TOKEN}@github.com/${REPO}.git}
STATE_REF=${STATE_REF:-refs/visual-reports/site}
BRANCH=${BRANCH:-visual-reports}
[[ "$STATE_REF" =~ ^refs/[A-Za-z0-9._/-]+$ && "$STATE_REF" != refs/heads/* && "$STATE_REF" != refs/tags/* ]] ||
  die "state-ref must be a ref outside refs/heads/ and refs/tags/ (so a clone never fetches it), not '$STATE_REF'"

# The Pages source decides where the site is kept. Only a definite "no Pages site" counts as the old setup: guessing it
# after a failed read would bring the branch back in a repository that has migrated.
base=""
if [ -n "${NO_PAGES_API:-}" ]; then
  source=${PAGES_SOURCE:-workflow}
else
  source=""
  for attempt in 1 2 3; do
    if pages=$(gh api "repos/$REPO/pages" --jq '"\(.build_type) \(.html_url)"' 2>&1); then
      source=${pages%% *}; base=${pages#* }; break
    elif grep -q 'HTTP 404' <<<"$pages"; then
      source=legacy; break
    fi
    sleep "$attempt"
  done
  [ -n "$source" ] || die "could not read the repository's Pages settings: $pages"
fi
case "$source" in
  workflow) TARGET=$STATE_REF ;;
  legacy) TARGET="refs/heads/$BRANCH" ;;
  *) die "unknown Pages source '$source'" ;;
esac

# Pull requests whose reports stay: the open ones and those closed within KEEP_CLOSED_DAYS. A failed or partial read
# drops nothing. The closed ones come from the pulls API sorted by last update (closing a PR updates it), read page by
# page until a page reaches past the window; not from search, whose index can lag behind a merge minutes ago.
KEEP_CLOSED_DAYS=${KEEP_CLOSED_DAYS:-30}
[[ "$KEEP_CLOSED_DAYS" =~ ^[0-9]+$ ]] || die "keep-closed-days must be a whole number of days, not '$KEEP_CLOSED_DAYS'"
MAX_SITE_MB=${MAX_SITE_MB:-900}
[[ "$MAX_SITE_MB" =~ ^[1-9][0-9]*$ ]] || die "max-site-mb must be a whole number of megabytes above 0, not '$MAX_SITE_MB'"
since=$(date -u -d "-$KEEP_CLOSED_DAYS days" +%Y-%m-%dT%H:%M:%SZ)
# One line per PR: number, closed_at.
recently_closed() {
  local page batch oldest
  for page in $(seq 1 50); do
    # One line per PR: number, closed_at, updated_at (ISO 8601 in UTC, so they compare as strings).
    batch=$(gh api "repos/$REPO/pulls?state=closed&sort=updated&direction=desc&per_page=100&page=$page" \
      --jq '.[] | "\(.number) \(.closed_at) \(.updated_at)"') || return 1
    [ -n "$batch" ] || return 0
    awk -v s="$since" '$2 >= s { print $1, $2 }' <<<"$batch"
    oldest=$(tail -n 1 <<<"$batch" | awk '{ print $3 }')
    if [[ "$oldest" < "$since" ]]; then return 0; fi
  done
  return 1 # over 5000 PRs updated inside the window: unsure, so keep everything
}
open=""; closed=""; keep=""; KEEP_ALL=""
if ! open=$(gh pr list --repo "$REPO" --state open --limit 1000 --json number --jq '.[].number' 2>/dev/null) ||
  ! closed=$(recently_closed 2>/dev/null); then
  say "could not list the pull requests; keeping every report"
  KEEP_ALL=1
else
  keep=$(printf '%s\n%s\n' "$open" "$(awk '{ print $1 }' <<<"$closed")")
fi
listed() { grep -qx -- "$2" <<<"$1"; }

# shots.html: every shot of the slot's head render (the base's when there is no head), grouped by scene, so a slot
# shows how the app looks and not only what changed. Only file names matching the shot pattern are listed.
shots() {
  local where=$1 dir="" f scene caption last="" n=0
  for d in head base; do
    if [ -n "$(find "$where/$d" -maxdepth 1 -name '*.png' -print -quit 2>/dev/null)" ]; then dir=$d; break; fi
  done
  {
    printf '<!doctype html><meta charset="utf-8"><meta name="viewport" content="width=device-width">\n'
    printf '<title>All shots: %s</title>\n' "$where"
    printf '<style>body{font:14px system-ui;background:#0f1115;color:#e6e6e6;margin:24px}a{color:#8ab4f8}'
    printf 'h2{font-size:15px;margin:28px 0 8px}.g{display:flex;flex-wrap:wrap;gap:12px}'
    printf 'figure{margin:0;width:260px}img{width:100%%;border:1px solid #2a2f37}figcaption{color:#8a8f98;font-size:12px}</style>\n'
    printf '<h1>All shots <small>(%s)</small></h1>\n<p><a href="./">Changes</a> · <a href="../">All reports</a></p>\n' "$where"
    if [ -z "$dir" ]; then printf '<p>No shots in this report.</p>\n'; fi
    if [ -n "$dir" ]; then
      while IFS= read -r f; do
        [[ "$f" =~ ^[A-Za-z0-9._-]+\.png$ ]] || continue
        scene=$(sed -E 's/\.[^.]+\.[^.]+\.png$//; s/\.png$//' <<<"$f")
        if [ "$scene" != "$last" ]; then
          [ -z "$last" ] || printf '</div>\n'
          printf '<h2 id="%s">%s</h2>\n<div class="g">\n' "$scene" "$scene"; last=$scene
        fi
        caption=${f#"$scene".}; caption=${caption%.png}
        printf '<figure><a href="%s/%s"><img loading="lazy" src="%s/%s" alt="%s"></a><figcaption>%s</figcaption></figure>\n' \
          "$dir" "$f" "$dir" "$f" "$f" "$caption"
        n=$((n + 1))
      done < <(cd "$where/$dir" && find . -maxdepth 1 -name '*.png' -printf '%f\n' | LC_ALL=C sort)
      [ -z "$last" ] || printf '</div>\n'
    fi
  } > "$where/shots.html"
  say "$where/shots.html: $n shots"
}

# Drops a slot's images that no page links. index.html and the PR comment show only the shots that changed, are new or
# were removed; shots.html shows the head render. So an unlinked base image is never shown, and once the pull request is
# closed (`all` unset) an unlinked head image goes too, which leaves shots.html with the shots the report links.
trim() {
  local slot=$1 all=$2 linked f dropped=0
  linked=$(grep -oE '(base|head|diff)/[A-Za-z0-9._-]+' "$slot/index.html" 2>/dev/null | LC_ALL=C sort -u || true)
  # A diff image means a shot changed. A report that has one but links nothing is in a format this does not know.
  if [ -z "$linked" ] && [ -n "$(find "$slot/diff" -name '*.png' -print -quit 2>/dev/null)" ]; then
    say "$slot: index.html links no image; not trimmed"; return 0
  fi
  # Without a head render shots.html shows the base.
  [ -n "$(find "$slot/head" -maxdepth 1 -name '*.png' -print -quit 2>/dev/null)" ] || return 0
  while IFS= read -r f; do
    if [ -n "$all" ] && [[ "$f" == head/* ]]; then continue; fi
    rm -f -- "${slot:?}/$f"; dropped=$((dropped + 1))
  done < <(cd "$slot" && find base head -maxdepth 1 -name '*.png' 2>/dev/null | LC_ALL=C sort | LC_ALL=C comm -23 - <(printf '%s\n' "$linked"))
  [ "$dropped" -gt 0 ] || return 0
  say "$slot: dropped $dropped images no page links"
  if [ -z "$all" ]; then shots "$slot"; fi
}

site_mb() { du -sm --exclude=.git . | cut -f1; }

# Drops the reports of the pull requests closed longest ago until the site fits MAX_SITE_MB. The open pull requests'
# reports, main/ and the slot being published stay, even when they alone are over the limit.
fit() {
  local n at mb
  [ -z "$KEEP_ALL" ] || return 0
  mb=$(site_mb)
  while read -r n at; do
    [ "$mb" -gt "$MAX_SITE_MB" ] || return 0
    if [ -z "$n" ] || [ ! -d "pr-$n" ] || [ "pr-$n" = "$SLOT" ] || listed "$open" "$n"; then continue; fi
    rm -rf "pr-$n"
    say "dropped pr-$n (closed $at): the site was $mb MB, over the limit of $MAX_SITE_MB MB"
    mb=$(site_mb)
  done < <(LC_ALL=C sort -k2,2 <<<"$closed")
}

index() {
  {
    printf '<!doctype html><meta charset="utf-8"><title>Visual reports</title>\n<h1>Visual reports</h1>\n<ul>\n'
    for d in main pr-*; do
      [ -d "$d" ] || continue
      printf '<li><a href="%s/">%s</a> · <a href="%s/shots.html">all shots</a></li>\n' "$d" "$d" "$d"
    done
    printf '</ul>\n'
  } > index.html
}

work=$(mktemp -d)
trap 'rm -rf "$work"' EXIT
export GIT_CONFIG_GLOBAL=/dev/null GIT_CONFIG_NOSYSTEM=1
for attempt in 1 2 3 4 5; do
  rm -rf "$work/site"; git init -q "$work/site"; cd "$work/site"
  git config user.name "github-actions[bot]"
  git config user.email "41898282+github-actions[bot]@users.noreply.github.com"
  lease=""
  if git fetch -q --depth=1 "$REMOTE" "$TARGET" 2>/dev/null; then
    lease=$(git rev-parse FETCH_HEAD)
    git checkout -q --detach FETCH_HEAD
  elif [ "$source" = workflow ] && git fetch -q --depth=1 "$REMOTE" "refs/heads/$BRANCH" 2>/dev/null; then
    git checkout -q --detach FETCH_HEAD
    say "seeding $TARGET from the old $BRANCH branch"
  fi
  for d in pr-*; do
    [ -d "$d" ] || continue
    if [ -z "$KEEP_ALL" ] && ! listed "$keep" "${d#pr-}"; then rm -rf "$d"; say "dropped $d (not in the open or recently closed pull requests)"; fi
  done
  rm -rf "$SLOT"
  cp -R "$REPORT" "$SLOT"
  shots "$SLOT"
  # Slots published before shots.html existed get one too, so the index never links a missing page.
  for d in main pr-*; do
    if [ -d "$d" ] && [ ! -f "$d/shots.html" ]; then shots "$d"; fi
  done
  for d in main pr-*; do
    [ -d "$d" ] || continue
    if [ "$d" = main ] || [ -n "$KEEP_ALL" ] || listed "$open" "${d#pr-}"; then trim "$d" 1; else trim "$d" ""; fi
  done
  fit
  touch .nojekyll
  index
  git checkout -q --orphan publish
  git add -A
  git commit -q -m "visual reports: $SLOT"
  # An empty lease means the ref must not exist yet.
  if git push -q --force-with-lease="$TARGET:$lease" "$REMOTE" "HEAD:$TARGET" 2>/dev/null; then pushed=1; else pushed=0; fi
  size=$(site_mb)
  cd "$work"
  if [ "$pushed" = 1 ]; then say "published $SLOT (attempt $attempt)"; break; fi
  [ "$attempt" -lt 5 ] || die "another publish kept winning the race; $SLOT is not published"
  say "$TARGET moved meanwhile; retrying"
  sleep $((attempt * 2 + RANDOM % 3))
done

# GitHub's limit for a Pages site; past it a deployment may run into its 10-minute timeout.
if [ "$size" -ge 1000 ]; then
  if [ -n "$KEEP_ALL" ]; then why="The pull requests could not be listed completely, so no old report was dropped."
  elif [ "$size" -le "$MAX_SITE_MB" ]; then why="Lower max-site-mb."
  else why="The reports that always stay (open pull requests, main/ and $SLOT) are over it on their own."; fi
  echo "::warning::visual-report-pages: the site is $size MB; GitHub Pages supports 1 GB. $why"
fi

url=""; deploy=false
[ -z "$base" ] || url="${base%/}/$SLOT/"
if [ "$source" = workflow ]; then
  deploy=true
elif [ -z "${NO_PAGES_API:-}" ]; then
  # A push by the workflow token may not start a Pages build on its own: ask for one.
  gh api -X POST "repos/$REPO/pages/builds" --silent 2>/dev/null || say "could not request a Pages build (is Pages enabled?)"
fi
if [ -n "${GITHUB_OUTPUT:-}" ]; then printf 'url=%s\ndeploy=%s\n' "$url" "$deploy" >> "$GITHUB_OUTPUT"; fi
say "kept in $TARGET, $size MB; url: ${url:-none (no Pages site)}"
