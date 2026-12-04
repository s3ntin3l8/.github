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
  *"--state closed"*) echo "$*" >> "$STATE/closed-args"; cat "$STATE/closed" 2>/dev/null ;;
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

fresh retention
publish SLOT=pr-7
printf '8\n' > "$STATE/open"; printf '7\n' > "$STATE/closed"
publish SLOT=pr-8
check "retention: a recently closed PR's report stays" has "pr-7/index.html"
check "retention: asks for PRs closed in the last 30 days" grep -q "closed:>=$(date -u -d '-30 days' +%Y-%m-%d)" "$STATE/closed-args"
publish SLOT=pr-8 KEEP_CLOSED_DAYS=5
check "retention: the window is configurable" grep -q "closed:>=$(date -u -d '-5 days' +%Y-%m-%d)" "$STATE/closed-args"
publish SLOT=pr-8 KEEP_CLOSED_DAYS=x
check "retention: a non-numeric window is refused" rc 1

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

echo "visual-report-pages: $PASS passed, $FAIL failed"
[ "$FAIL" = 0 ]
