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
  "pr list "*) cat "$STATE/open" 2>/dev/null ;;
  *) echo "UNEXPECTED gh $*" >> "$STATE/log"; exit 1 ;;
esac
GH
chmod +x "$TMP/bin/gh"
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
  env REPO=o/r GH_TOKEN=t BRANCH=visual-reports REMOTE="$STATE/remote.git" NO_PAGES_API=1 REPORT="$STATE/report" "$@" \
    bash "$SCRIPT" > "$STATE/stdout" 2>&1
  echo $? > "$STATE/rc"
}
tree() { git --git-dir="$STATE/remote.git" ls-tree -r --name-only visual-reports 2>/dev/null; }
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
check "first publish: the index links the slot" bash -c "git --git-dir='$STATE/remote.git' show visual-reports:index.html | grep -q 'href=\"pr-7/\"'"

publish SLOT=main
check "second slot: kept the first" has "pr-7/index.html"
check "second slot: added" has "main/index.html"
check "one commit, no history" bash -c "[ \"\$(git --git-dir='$STATE/remote.git' rev-list --count visual-reports)\" = 1 ]"

printf 'v2\n' > "$STATE/report/index.html"
publish SLOT=pr-7
check "republish: replaces the slot" bash -c "git --git-dir='$STATE/remote.git' show visual-reports:pr-7/index.html | grep -qx v2"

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
check "a non-static file: nothing published" bash -c "! git --git-dir='$STATE/remote.git' rev-parse -q --verify visual-reports >/dev/null"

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
page() { git --git-dir="$STATE/remote.git" show visual-reports:pr-7/shots.html; }
check "shots: a page per slot" has "pr-7/shots.html"
check "shots: every head shot" bash -c "$(declare -f page); [ \$(page | grep -c '<figure>') = 3 ]"
check "shots: grouped by scene" bash -c "$(declare -f page); page | grep -q '<h2 id=\"b-c\">b-c</h2>'"
check "shots: one heading per scene" bash -c "$(declare -f page); [ \$(page | grep -c '<h2 id=\"a\">') = 1 ]"
check "shots: head, not base" bash -c "$(declare -f page); ! page | grep -q zz.desktop"
check "shots: the variant as caption" bash -c "$(declare -f page); page | grep -q '<figcaption>phone.light</figcaption>'"
check "shots: linked from the index" bash -c "git --git-dir='$STATE/remote.git' show visual-reports:index.html | grep -q 'href=\"pr-7/shots.html\"'"

fresh shots-base-only
rm -rf "$STATE/report/head"; mkdir -p "$STATE/report/base"; printf 'png' > "$STATE/report/base/old.desktop.dark.png"
publish SLOT=pr-7
check "shots: the base when there is no head" bash -c "$(declare -f page); page | grep -q 'src=\"base/old.desktop.dark.png\"'"

fresh shots-backfill
publish SLOT=pr-7
# A slot published before shots.html existed: drop its page from the branch, as an old publish left it.
old=$(mktemp -d); git clone -q -b visual-reports "$STATE/remote.git" "$old" 2>/dev/null
rm "$old/pr-7/shots.html"; git -C "$old" -c user.name=t -c user.email=t@t commit -qam "old slot"; git -C "$old" push -q origin visual-reports
printf '7\n8\n' > "$STATE/open"
publish SLOT=pr-8
check "shots: an older slot gets its page on the next publish" has "pr-7/shots.html"
check "shots: and the new slot its own" has "pr-8/shots.html"
rm -rf "$old"

echo "visual-report-pages: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
