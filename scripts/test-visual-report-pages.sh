#!/usr/bin/env bash
# Exercises .github/actions/visual-report-pages/publish.sh against a local bare repository and a fake gh.
#
# Usage: scripts/test-visual-report-pages.sh
set -uo pipefail

ROOT=$(cd "$(dirname "$0")/.." && pwd)
SCRIPT="$ROOT/.github/actions/visual-report-pages/publish.sh"
TMP=$(mktemp -d)
trap 'rm -rf "$TMP"' EXIT
PASS=0
FAIL=0

mkdir -p "$TMP/bin"
cat > "$TMP/bin/gh" <<'GH'
#!/usr/bin/env bash
case "$*" in
  "api repos/o/r/pulls?state=closed"*"&page=1 "*) [ ! -e "$STATE/closed-fails" ] || exit 1; cat "$STATE/closed" ;;
  "api repos/o/r/pulls?state=closed"*) ;;
  "api repos/o/r/pages "*) if [ -e "$STATE/pages-fails-once" ]; then rm "$STATE/pages-fails-once"; echo "HTTP 502" >&2; exit 1; fi
    if [ -e "$STATE/pages" ]; then cat "$STATE/pages"; else cat "$STATE/pages-error" >&2; exit 1; fi ;;
  "api -X POST repos/o/r/pages/builds "*) echo build >> "$STATE/builds" ;;
  "pr list "*) cat "$STATE/open" 2>/dev/null ;;
  *) echo "UNEXPECTED gh $*" >> "$STATE/log"; exit 1 ;;
esac
GH
# The site's size: the real one, or the number a test puts in $STATE/size.
cat > "$TMP/bin/du" <<DU
#!/usr/bin/env bash
if [ -e "\$STATE/size" ]; then cat "\$STATE/size"; else exec $(command -v du) "\$@"; fi
DU
chmod +x "$TMP/bin/gh" "$TMP/bin/du"
export PATH="$TMP/bin:$PATH"

fresh() {
  export STATE="$TMP/state-$1"
  rm -rf "$STATE"; mkdir -p "$STATE/report/head"
  git init -q --bare "$STATE/remote.git"
  printf '<html>report %s</html>\n' "$1" > "$STATE/report/index.html"
  printf 'png' > "$STATE/report/head/a.desktop.dark.png"
  printf '7\n' > "$STATE/open"; : > "$STATE/closed"
}
publish() {
  env REPO=o/r GH_TOKEN=t GITHUB_OUTPUT="$STATE/output" REMOTE="$STATE/remote.git" NO_PAGES_API=1 REPORT="$STATE/report" "$@" \
    bash "$SCRIPT" > "$STATE/stdout" 2>&1
  echo $? > "$STATE/rc"
}
export REF=refs/visual-reports/site
tree() { git --git-dir="$STATE/remote.git" ls-tree -r --name-only $REF 2>/dev/null; }
check() {
  local name=$1; shift
  if "$@"; then PASS=$((PASS + 1)); else FAIL=$((FAIL + 1)); echo "FAIL: $name"; sed 's/^/    /' "$STATE/stdout"; fi
}
has() { tree | grep -qx -- "$1"; }
hasnt() { ! tree | grep -qx -- "$1"; }
rc() { grep -qx "$1" "$STATE/rc"; }

fresh first
publish SLOT=pr-7
check "first publish: succeeds" rc 0
check "first publish: the report under its slot" has "pr-7/index.html"
check "first publish: its images" has "pr-7/head/a.desktop.dark.png"
check "first publish: no Jekyll" has ".nojekyll"
check "first publish: an index" has "index.html"
check "first publish: the index links the slot" bash -c "git --git-dir='$STATE/remote.git' show $REF:index.html | grep -q 'href=\"pr-7/\"'"

publish SLOT=main
check "second slot: kept the first" has "pr-7/index.html"
check "second slot: added" has "main/index.html"
check "one commit, no history" bash -c "[ \"\$(git --git-dir='$STATE/remote.git' rev-list --count $REF)\" = 1 ]"

printf 'v2\n' > "$STATE/report/index.html"
publish SLOT=pr-7
check "republish: replaces the slot" bash -c "git --git-dir='$STATE/remote.git' show $REF:pr-7/index.html | grep -qx v2"

fresh prune
publish SLOT=pr-7
printf '8\n' > "$STATE/open"
publish SLOT=pr-8
check "prune: a closed PR's report is dropped" hasnt "pr-7/index.html"
check "prune: the open one is there" has "pr-8/index.html"

ago() { date -u -d "-$1 days" +%Y-%m-%dT%H:%M:%SZ; }

fresh retention
printf '7\n6\n5\n' > "$STATE/open"
publish SLOT=pr-7
publish SLOT=pr-6
publish SLOT=pr-5
printf '8\n' > "$STATE/open"
printf '7 %s %s\n6 %s %s\n5 %s %s\n' "$(ago 1)" "$(ago 1)" "$(ago 10)" "$(ago 10)" "$(ago 40)" "$(ago 40)" > "$STATE/closed"
publish SLOT=pr-8
check "retention: a PR closed yesterday keeps its report" has "pr-7/index.html"
check "retention: so does one closed 10 days ago" has "pr-6/index.html"
check "retention: one closed 40 days ago is dropped" hasnt "pr-5/index.html"
publish SLOT=pr-8 KEEP_CLOSED_DAYS=5
check "retention: the window is configurable" hasnt "pr-6/index.html"
check "retention: inside a shorter window still kept" has "pr-7/index.html"
publish SLOT=pr-8 KEEP_CLOSED_DAYS=x
check "retention: a non-numeric window is refused" rc 1

# A site of 3 MB reports under a small limit. pr-9 was closed longest ago although its number is the highest.
big_site() {
  fresh "$1"
  head -c 3000000 /dev/urandom > "$STATE/report/head/a.desktop.dark.png"
  printf '<img src="head/a.desktop.dark.png">\n' > "$STATE/report/index.html"
  printf '3\n4\n5\n9\n' > "$STATE/open"
  for s in main pr-3 pr-4 pr-5 pr-9; do publish SLOT="$s"; done
  printf '3\n' > "$STATE/open"
  printf '4 %s %s\n9 %s %s\n5 %s %s\n' "$(ago 2)" "$(ago 0)" "$(ago 3)" "$(ago 0)" "$(ago 1)" "$(ago 0)" > "$STATE/closed"
}
big_site size
publish SLOT=pr-3 MAX_SITE_MB=100
check "size: below the limit nothing is dropped" bash -c "[ \"\$(git --git-dir='$STATE/remote.git' ls-tree --name-only $REF | grep -cE '^(main|pr-[3459])\$')\" = 5 ]"
publish SLOT=pr-3 MAX_SITE_MB=13
check "size: the report closed longest ago goes first" hasnt "pr-9/index.html"
check "size: one closed later stays once the site fits" has "pr-4/index.html"
check "size: and so does the newest" has "pr-5/index.html"
check "size: the index does not link the dropped report" bash -c "! git --git-dir='$STATE/remote.git' show $REF:index.html | grep -q pr-9"
check "size: the log names the report and the limit" grep -q 'dropped pr-9 .*limit of 13 MB' "$STATE/stdout"
publish SLOT=pr-5 MAX_SITE_MB=1
check "size: over the limit with nothing left to drop succeeds" rc 0
check "size: every other closed report is dropped" hasnt "pr-4/index.html"
check "size: the published slot stays, although closed" has "pr-5/index.html"
check "size: an open PR's report stays" has "pr-3/index.html"
check "size: main stays" has "main/index.html"
for v in x 0 -5; do
  publish SLOT=pr-3 MAX_SITE_MB="$v"
  check "size: a limit of $v is refused" rc 1
done

big_site size-unreadable
touch "$STATE/closed-fails"
publish SLOT=pr-3 MAX_SITE_MB=1
check "size: pull requests unreadable, nothing is dropped" bash -c "grep -qx 0 '$STATE/rc' && [ \"\$(git --git-dir='$STATE/remote.git' ls-tree --name-only $REF | grep -cE '^(main|pr-[3459])\$')\" = 5 ]"

fresh size-warning
printf '999\t.\n' > "$STATE/size"
publish SLOT=pr-7
check "size warning: none below 1 GB" bash -c "grep -qx 0 '$STATE/rc' && ! grep -q '::warning::' '$STATE/stdout'"
printf '1500\t.\n' > "$STATE/size"
publish SLOT=pr-7
check "size warning: what always stays is too large" grep -q '::warning::.*1500 MB.*open pull requests, main/ and pr-7' "$STATE/stdout"
publish SLOT=pr-7 MAX_SITE_MB=2000
check "size warning: the limit itself is too high" grep -q '::warning::.*Lower max-site-mb' "$STATE/stdout"
touch "$STATE/closed-fails"
publish SLOT=pr-7
check "size warning: pull requests unreadable" grep -q '::warning::.*could not be listed' "$STATE/stdout"

# Another publish wins the race: the first push is refused, and the retry applies the limit to the site it read again.
big_site size-retry
printf '#!/usr/bin/env bash\n[ -e "%s/raced" ] || { touch "%s/raced"; exit 1; }\n' "$STATE" "$STATE" > "$STATE/remote.git/hooks/pre-receive"
chmod +x "$STATE/remote.git/hooks/pre-receive"
publish SLOT=pr-3 MAX_SITE_MB=13
check "size: the limit holds after a lost push" bash -c "grep -q 'attempt 2' '$STATE/stdout' && [ \"\$(grep -c 'dropped pr-9' '$STATE/stdout')\" = 2 ]"
check "size: nothing but the oldest went" bash -c "! git --git-dir='$STATE/remote.git' cat-file -e $REF:pr-9 2>/dev/null && git --git-dir='$STATE/remote.git' cat-file -e $REF:pr-4"

fresh closed-unreadable
publish SLOT=pr-7
printf '8\n' > "$STATE/open"; touch "$STATE/closed-fails"
publish SLOT=pr-8
check "closed PRs unreadable, open readable: nothing is dropped" has "pr-7/index.html"

fresh prune-unknown
publish SLOT=pr-7
PATH_SAVE=$PATH; mkdir -p "$STATE/bin"; printf '#!/usr/bin/env bash\nexit 1\n' > "$STATE/bin/gh"; chmod +x "$STATE/bin/gh"
PATH="$STATE/bin:$PATH" publish SLOT=pr-8
PATH=$PATH_SAVE
check "open PRs unreadable: nothing is dropped" has "pr-7/index.html"

fresh bad-file
printf 'x' > "$STATE/report/run.sh"
publish SLOT=pr-7
check "a non-static file: refused" rc 1
check "a non-static file: nothing published" bash -c "! git --git-dir='$STATE/remote.git' rev-parse -q --verify $REF >/dev/null"

fresh many-bad-files
for i in $(seq 1 200); do printf 'x' > "$STATE/report/run-$i.sh"; done
publish SLOT=pr-7
check "many non-static files: refused with a reason" bash -c "grep -q 'not static report files' '$STATE/stdout' && grep -qx 1 '$STATE/rc'"

fresh symlink
ln -s /etc/passwd "$STATE/report/head/x.png"
publish SLOT=pr-7
check "a symlink: refused" rc 1

fresh bad-slot
publish SLOT='../x'
check "a slot outside the pattern: refused" rc 1

fresh no-report
rm "$STATE/report/index.html"
publish SLOT=pr-7
check "no index.html: refused" rc 1

fresh shots
printf 'png' > "$STATE/report/head/a.phone.light.png"
printf 'png' > "$STATE/report/head/b-c.desktop.dark.png"
mkdir -p "$STATE/report/base"; printf 'png' > "$STATE/report/base/zz.desktop.dark.png"
publish SLOT=pr-7
page() { git --git-dir="$STATE/remote.git" show $REF:pr-7/shots.html; }
check "shots: a page per slot" has "pr-7/shots.html"
check "shots: every head shot" bash -c "$(declare -f page); [ \$(page | grep -c '<figure>') = 3 ]"
check "shots: grouped by scene" bash -c "$(declare -f page); page | grep -q '<h2 id=\"b-c\">b-c</h2>'"
check "shots: one heading per scene" bash -c "$(declare -f page); [ \$(page | grep -c '<h2 id=\"a\">') = 1 ]"
check "shots: head, not base" bash -c "$(declare -f page); ! page | grep -q zz.desktop"
check "shots: the variant as caption" bash -c "$(declare -f page); page | grep -q '<figcaption>phone.light</figcaption>'"
check "shots: linked from the index" bash -c "git --git-dir='$STATE/remote.git' show $REF:index.html | grep -q 'href=\"pr-7/shots.html\"'"

fresh shots-base-only
rm -rf "$STATE/report/head"; mkdir -p "$STATE/report/base"; printf 'png' > "$STATE/report/base/old.desktop.dark.png"
publish SLOT=pr-7
check "shots: the base when there is no head" bash -c "$(declare -f page); page | grep -q 'src=\"base/old.desktop.dark.png\"'"

fresh shots-backfill
publish SLOT=pr-7
# A slot published before shots.html existed: drop its page from the branch, as an old publish left it.
old=$(mktemp -d); git init -q "$old"; git -C "$old" fetch -q "$STATE/remote.git" "$REF"; git -C "$old" checkout -q --detach FETCH_HEAD
rm "$old/pr-7/shots.html"; git -C "$old" checkout -q --orphan old; git -C "$old" add -A; git -C "$old" -c user.name=t -c user.email=t@t commit -qm "old slot"
git -C "$old" push -q --force "$STATE/remote.git" "HEAD:$REF"
printf '7\n8\n' > "$STATE/open"
publish SLOT=pr-8
check "shots: an older slot gets its page on the next publish" has "pr-7/shots.html"
check "shots: and the new slot its own" has "pr-8/shots.html"
rm -rf "$old"

fresh storage
# A code branch next to the site, as in a real repository, so the clone below has something to fetch.
code=$(mktemp -d); git init -q -b main "$code"; echo code > "$code/README"; git -C "$code" add -A
git -C "$code" -c user.name=t -c user.email=t@t commit -qm code; git -C "$code" push -q "$STATE/remote.git" main
publish SLOT=pr-7
clone_has_no_reports() {
  local c n; c=$(mktemp -d); git clone -q --no-local "file://$STATE/remote.git" "$c/c" 2>/dev/null
  # --no-local: a local-path clone would copy the whole object directory, unlike a clone over the network.
  # The clone holds the code commit's three objects (commit, tree, README) and nothing of the site.
  n=$(git -C "$c/c" cat-file --batch-all-objects --batch-check | wc -l)
  git -C "$c/c" rev-list --all --objects | grep -qE 'pr-7|index\.html' && n=-1
  rm -rf "$c"; [ "$n" = 3 ]
}
check "storage: the site is not on any branch" bash -c "[ \"\$(git --git-dir='$STATE/remote.git' for-each-ref --format='%(refname)' refs/heads)\" = refs/heads/main ]"
check "storage: a default clone has no report objects" clone_has_no_reports
rm -rf "$code"
check "storage: the caller is told to deploy" grep -qx deploy=true "$STATE/output"
check "storage: no state ref in a forbidden namespace" bash -c "! env REPO=o/r GH_TOKEN=t REMOTE='$STATE/remote.git' NO_PAGES_API=1 REPORT='$STATE/report' SLOT=pr-7 STATE_REF=refs/heads/x bash '$SCRIPT' >/dev/null 2>&1"

fresh migrate
old=$(mktemp -d); git init -q "$old"; mkdir "$old/pr-3"; echo old > "$old/pr-3/index.html"
git -C "$old" add -A; git -C "$old" -c user.name=t -c user.email=t@t commit -qm legacy
git -C "$old" push -q "$STATE/remote.git" HEAD:refs/heads/visual-reports
printf '3\n7\n' > "$STATE/open"
publish SLOT=pr-7
check "migration: the old branch's slots carry over" has "pr-3/index.html"
check "migration: the new slot is added" has "pr-7/index.html"
check "migration: the old branch is left alone" bash -c "git --git-dir='$STATE/remote.git' rev-parse -q --verify refs/heads/visual-reports >/dev/null"
rm -rf "$old"

# The Pages source, read from the API, decides where the site goes.
branch_has() { git --git-dir="$STATE/remote.git" ls-tree -r --name-only visual-reports 2>/dev/null | grep -qx -- "$1"; }
no_ref() { ! git --git-dir="$STATE/remote.git" rev-parse -q --verify "$1" >/dev/null; }
fresh source-branch
echo "legacy https://o.github.io/r/" > "$STATE/pages"
publish SLOT=pr-7 NO_PAGES_API=
publish SLOT=main NO_PAGES_API=
check "source branch: the site stays on the branch" branch_has "pr-7/index.html"
check "source branch: a second publish adds to it" branch_has "main/index.html"
check "source branch: no state ref" no_ref "$REF"
check "source branch: a Pages build is requested" test -s "$STATE/builds"
check "source branch: nothing to deploy" bash -c "grep -qx deploy=false '$STATE/output' && ! grep -q deploy=true '$STATE/output'"
check "source branch: the URL" grep -qx "url=https://o.github.io/r/pr-7/" "$STATE/output"
echo "workflow https://o.github.io/r/" > "$STATE/pages"; rm "$STATE/builds"
printf 'new\n' > "$STATE/report/index.html"
publish SLOT=pr-7 NO_PAGES_API=
check "after the switch: the ref has the new report" bash -c "git --git-dir='$STATE/remote.git' show $REF:pr-7/index.html | grep -qx new"
check "after the switch: and the old ones" has "main/index.html"
check "after the switch: the branch is not touched" bash -c "! git --git-dir='$STATE/remote.git' show visual-reports:pr-7/index.html | grep -qx new"
check "after the switch: deploy, no branch build" bash -c "grep -qx deploy=true '$STATE/output' && [ ! -e '$STATE/builds' ]"

fresh source-none
echo "gh: Not Found (HTTP 404)" > "$STATE/pages-error"
publish SLOT=pr-7 NO_PAGES_API=
check "no Pages site: kept on the branch, no URL" bash -c "grep -qx url= '$STATE/output' && grep -qx deploy=false '$STATE/output'"

fresh source-retry
echo "workflow https://o.github.io/r/" > "$STATE/pages"; touch "$STATE/pages-fails-once"
publish SLOT=pr-7 NO_PAGES_API=
check "Pages settings read on the second try: published" has "pr-7/index.html"
check "Pages settings read on the second try: no branch is created" no_ref refs/heads/visual-reports

fresh source-unreadable
echo "gh: Server Error (HTTP 502)" > "$STATE/pages-error"
publish SLOT=pr-7 NO_PAGES_API=
check "Pages settings unreadable: refused" rc 1
check "Pages settings unreadable: no branch is created" no_ref refs/heads/visual-reports

# same: unchanged; chg: changed; new: new; gone: removed. The index links what visual-kit's does.
trim_report() {
  local f; mkdir -p "$STATE"/report/{base,head,diff}; rm -f "$STATE"/report/head/*
  for f in base/same head/same base/chg head/chg diff/chg head/new base/gone; do echo "$f" > "$STATE/report/$f.desktop.dark.png"; done
  for f in base/chg head/chg diff/chg head/new base/gone; do printf '<a href="%s"><img src="%s"></a>\n' "$f.desktop.dark.png" "$f.desktop.dark.png"; done > "$STATE/report/index.html"
}
linked_kept() { local f; for f in base/chg head/chg diff/chg head/new base/gone; do has "$1/$f.desktop.dark.png" || return 1; done; }
fresh trim
trim_report
publish SLOT=main
publish SLOT=pr-7
for s in main pr-7; do
  check "trim: $s keeps every linked image" linked_kept "$s"
  check "trim: $s keeps its unchanged head shot" has "$s/head/same.desktop.dark.png"
  check "trim: $s drops the unchanged base shot" hasnt "$s/base/same.desktop.dark.png"
done
printf '8\n' > "$STATE/open"; printf '7 %s %s\n' "$(ago 1)" "$(ago 1)" > "$STATE/closed"
publish SLOT=pr-8
check "trim: a closed PR keeps every linked image" linked_kept pr-7
check "trim: a closed PR drops its unchanged head shot" hasnt "pr-7/head/same.desktop.dark.png"
check "trim: main still has it" has "main/head/same.desktop.dark.png"
check "trim: the closed PR's shots page links no dropped shot" bash -c "$(declare -f page); page | grep -q chg.desktop && ! page | grep -q same.desktop"

fresh trim-unknown-format
trim_report; echo '<script src="app.js"></script>' > "$STATE/report/index.html"
publish SLOT=pr-7
check "trim: a report format it does not know is left whole" has "pr-7/base/same.desktop.dark.png"

fresh trim-unknown-state
trim_report
publish SLOT=pr-7
printf '8\n' > "$STATE/open"; touch "$STATE/closed-fails"
publish SLOT=pr-8
check "trim: pull requests unreadable, no head shot is dropped" has "pr-7/head/same.desktop.dark.png"

echo "visual-report-pages: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
