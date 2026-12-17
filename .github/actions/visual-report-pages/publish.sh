#!/usr/bin/env bash
# Publishes a visual-kit report to the repository's GitHub Pages site (visual-check.yml's `pages` input).
#
# The site (`pr-<n>/` per open pull request, `main/` for the default branch's latest push, an index, and `.nojekyll`) is
# kept as one parentless commit under STATE_REF (`refs/visual-reports/site`), force-pushed with a lease on the commit it
# read, retried when another publish won the race, so it never grows a history. It is NOT under refs/heads/*: the
# default refspec of `git clone` / `git fetch` does not match it, so developers never download report content. The
# action then uploads the finished site (SITE_OUT, reported as the `site-path` output) with upload-pages-artifact and
# deploys it with deploy-pages (Pages source "GitHub Actions"). Reports of pull requests closed more than
# KEEP_CLOSED_DAYS ago are dropped on the way: a merged PR's comment keeps working links and images for a while after
# the merge. Migration: while STATE_REF does not exist yet, the site is seeded from the old `refs/heads/$BRANCH`
# (`visual-reports`) if there is one, so existing reports survive the switch. Only static files are published: the
# report is produced by the pull request's code, so anything but HTML, PNG, JSON, Markdown, CSS and text (or a symlink)
# is refused.
#
# Environment: REPORT, SLOT, REPO, GH_TOKEN, KEEP_CLOSED_DAYS (default 30), STATE_REF, BRANCH (the legacy branch to seed
# from), SITE_OUT (where the finished site is copied; default under RUNNER_TEMP); tests: REMOTE (a local repository
# instead of GitHub), NO_PAGES_API.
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
SITE_OUT=${SITE_OUT:-${RUNNER_TEMP:-${TMPDIR:-/tmp}}/visual-report-site}

# Pull requests whose reports stay: the open ones and those closed within KEEP_CLOSED_DAYS. A failed or partial read
# drops nothing. The closed ones come from the pulls API sorted by last update (closing a PR updates it), read page by
# page until a page reaches past the window; not from search, whose index can lag behind a merge minutes ago.
KEEP_CLOSED_DAYS=${KEEP_CLOSED_DAYS:-30}
[[ "$KEEP_CLOSED_DAYS" =~ ^[0-9]+$ ]] || die "keep-closed-days must be a whole number of days, not '$KEEP_CLOSED_DAYS'"
since=$(date -u -d "-$KEEP_CLOSED_DAYS days" +%Y-%m-%dT%H:%M:%SZ)
recently_closed() {
  local page batch oldest
  for page in $(seq 1 50); do
    # One line per PR: number, closed_at, updated_at (ISO 8601 in UTC, so they compare as strings).
    batch=$(gh api "repos/$REPO/pulls?state=closed&sort=updated&direction=desc&per_page=100&page=$page" \
      --jq '.[] | "\(.number) \(.closed_at) \(.updated_at)"') || return 1
    [ -n "$batch" ] || return 0
    awk -v s="$since" '$2 >= s { print $1 }' <<<"$batch"
    oldest=$(tail -n 1 <<<"$batch" | awk '{ print $3 }')
    if [[ "$oldest" < "$since" ]]; then return 0; fi
  done
  return 1 # over 5000 PRs updated inside the window: unsure, so keep everything
}
keep=""
if ! keep=$(gh pr list --repo "$REPO" --state open --limit 1000 --json number --jq '.[].number' 2>/dev/null) ||
  ! closed=$(recently_closed 2>/dev/null); then
  say "could not list the pull requests; keeping every report"
  keep=""; KEEP_ALL=1
else
  keep=$(printf '%s\n%s\n' "$keep" "$closed")
fi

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
  if git fetch -q --depth=1 "$REMOTE" "$STATE_REF" 2>/dev/null; then
    lease=$(git rev-parse FETCH_HEAD)
    git checkout -q --detach FETCH_HEAD
  elif git fetch -q --depth=1 "$REMOTE" "refs/heads/$BRANCH" 2>/dev/null; then
    # Not migrated yet: start from the old branch's site. No lease: the first push of STATE_REF must create it.
    git checkout -q --detach FETCH_HEAD
    say "seeding $STATE_REF from the old $BRANCH branch"
  fi
  for d in pr-*; do
    [ -d "$d" ] || continue
    if [ -z "${KEEP_ALL:-}" ] && ! printf '%s\n' "$keep" | grep -qx "${d#pr-}"; then rm -rf "$d"; say "dropped $d (not in the open or recently closed pull requests)"; fi
  done
  rm -rf "$SLOT"
  cp -R "$REPORT" "$SLOT"
  shots "$SLOT"
  # Slots published before shots.html existed get one too, so the index never links a missing page.
  for d in main pr-*; do
    if [ -d "$d" ] && [ ! -f "$d/shots.html" ]; then shots "$d"; fi
  done
  touch .nojekyll
  index
  git checkout -q --orphan publish
  git add -A
  git commit -q -m "visual reports: $SLOT"
  if [ -n "$lease" ]; then
    if git push -q --force-with-lease="$STATE_REF:$lease" "$REMOTE" "HEAD:$STATE_REF" 2>/dev/null; then pushed=1; else pushed=0; fi
  else
    if git push -q "$REMOTE" "HEAD:$STATE_REF" 2>/dev/null; then pushed=1; else pushed=0; fi
  fi
  if [ "$pushed" = 1 ]; then
    rm -rf "$SITE_OUT"; mkdir -p "$SITE_OUT"
    git archive HEAD | tar -x -C "$SITE_OUT"
  fi
  cd "$work"
  if [ "$pushed" = 1 ]; then say "published $SLOT (attempt $attempt)"; break; fi
  [ "$attempt" -lt 5 ] || die "another publish kept winning the race; $SLOT is not published"
  say "the branch moved meanwhile; retrying"
  sleep $((attempt * 2 + RANDOM % 3))
done

url=""
if [ -z "${NO_PAGES_API:-}" ]; then
  if base=$(gh api "repos/$REPO/pages" --jq .html_url 2>/dev/null); then url="${base%/}/$SLOT/"; fi
fi
if [ -n "${GITHUB_OUTPUT:-}" ]; then
  echo "url=$url" >> "$GITHUB_OUTPUT"
  echo "site-path=$SITE_OUT" >> "$GITHUB_OUTPUT"
fi
say "state: $STATE_REF; site: $SITE_OUT; url: ${url:-none (no Pages site)}"
