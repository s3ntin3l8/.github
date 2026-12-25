# shellcheck shell=bash
# comment.sh's MODE=routes: which scenes a pull request's check has to render (visual-check.yml's `narrow-prs`).
# The answer is the output `routes`: the scenes of the PR's visual-expect plus SMOKE_ROUTES, plus those whose files
# the PR changes per visual/covers.json (and the serial scenes before any serial one among them), or empty, which
# renders every scene. Empty is the answer to every doubt, since a scene left out is only checked after the merge.
# A PR whose only harness change is new scenes in visual/scenes.json is narrowed too, with the new check scenes added.
# Sourced by comment.sh, after expect.sh. Runs in the checkout of the PR's head.

# The same matching as visual-kit's `--routes`: a scene name, or a path that matches itself and everything below it.
# $1 route; stdin "name<TAB>path" lines of the check scenes. Prints the names it selects.
select_scenes() {
  local route=$1 r name path
  r=$route
  while [[ "$r" == */ ]]; do r=${r%/}; done
  r=${r:-/}
  while IFS=$'\t' read -r name path; do
    path=${path%%[?#]*}
    while [[ "$path" == */ ]]; do path=${path%/}; done
    path=${path:-/}
    if [ "$name" = "$route" ] || [ "$path" = "$r" ] || [[ "$path" == "$r"/* ]]; then printf '%s\n' "$name"; fi
  done
}

# A marker word or smoke entry as it may be printed: anything but plain characters is dropped.
plain() { printf '%s' "$1" | tr -cd 'A-Za-z0-9._/-' | cut -c1-80; }

# The scenes a check renders (visual-kit: the `check` tag, on by default; a loop-only scene has no shot).
SHOT='select(((.tags // ["check", "audit"]) | index("check")) != null and .stills != false)'

# $1 the fork point's scenes.json, $2 the PR's (files). Prints the check scenes the PR adds, one per line, when adding
# scenes is all it does: compared as parsed JSON, the other keys are equal and the old scenes are all there, unchanged
# and in order. Otherwise one line starting with `!`, the reason to render everything. Fails on unreadable input.
# A new `serial` scene must come after every old check scene it could change: with `workers` above 1 the serial ones
# (the others render first), with 1 all of them (everything renders in file order). Both sides render with the PR's
# scenes.json, but the fork point's app may not be able to run the new scene's steps: then only the head has its
# writes, and a later scene really differs.
added_scenes() {
  jq -rn --slurpfile b "$1" --slurpfile h "$2" '
    def sound: length == 1 and (.[0] | type == "object" and (.scenes | type == "array"
      and all(.[]; type == "object" and (.name | type == "string"))));
    def unique_names: [.[0].scenes[].name] | length == (unique | length);
    if ([$b, $h] | all(.[]; sound)) | not then error("shape")
    elif ([$b, $h] | all(.[]; unique_names)) | not then "!a scene name is used twice in"
    elif ($b[0] | del(.scenes)) != ($h[0] | del(.scenes)) then "!a top-level setting changed in"
    else INDEX($b[0].scenes[]; .name) as $old
      | if [$h[0].scenes[] | select(.name | in($old))] != $b[0].scenes
        then "!a scene was changed, removed, renamed or reordered in"
        else [$h[0].scenes[] | '"$SHOT"'] as $shots
          | (($h[0].workers // 1) <= 1) as $in_order
          | if any(range($shots | length); . as $i
                | ($shots[$i] | .serial == true and (.name | in($old) | not))
                  and any($shots[$i + 1:][]; (.name | in($old)) and ($in_order or .serial == true)))
            then "!a new serial scene runs before existing ones in"
            else $shots[] | select(.name | in($old) | not) | .name | gsub("[[:cntrl:]]"; "?")
            end
        end
    end'
}

routes() {
  local config=visual/scenes.json extra scenes found tmp source line word rc entry names routes="" selected="" smoke=0 n
  local checked serial name pending="" earlier="" old fresh="" new=()
  local covers=visual/covers.json entries kind value known=0 covered=()
  out() { if [ -n "${GITHUB_OUTPUT:-}" ]; then printf '%s\n' "$1" >> "$GITHUB_OUTPUT"; fi; }
  note() { say "$1"; printf '%s\n' "$1" >> "${GITHUB_STEP_SUMMARY:-/dev/null}"; }
  all() { note "Rendering all scenes: $1."; }
  add() { case ",$routes," in *",$1,"*) ;; *) routes="${routes:+$routes,}$1" ;; esac; }

  # The drift check does not judge a fork's PR (it has no record of what was checked), so nothing would cover the rest.
  [ "${FORK:-}" != true ] || { all "the pull request comes from a fork"; return 0; }
  [ -f "$config" ] || { all "there is no $config"; return 0; }
  [[ "${BASE_SHA:-}" =~ ^[0-9a-f]{40}$ ]] || { all "the fork point is unknown"; return 0; }
  # The same paths the base render's cache key is made of (visual-check.yml, "Cache key for the base render").
  extra=$(jq -r '((.baseHarness // []) + (.cacheKeyFiles // []))[]' "$config") || { all "$config is unreadable"; return 0; }
  local paths=(visual/scenes.json visual/hooks.mjs visual/host-hooks.sh visual/Dockerfile)
  while IFS= read -r entry; do [ -z "$entry" ] || paths+=("$entry"); done <<< "$extra"
  # Only says what to render, so it is no part of the harness, even under a listed directory.
  paths+=(":(exclude)$covers")
  rc=0
  # $config is judged by its content below; every other harness path by whether it changed at all.
  git diff --quiet "$BASE_SHA" HEAD -- "${paths[@]}" ":(exclude)$config" || rc=$?
  [ "$rc" -ne 1 ] || { all "the pull request changes the render harness"; return 0; }
  [ "$rc" -eq 0 ] || { all "the harness could not be compared with the fork point"; return 0; }
  git diff --quiet "$BASE_SHA" HEAD -- "$config" || rc=$?
  if [ "$rc" -eq 1 ]; then
    old=$(mktemp) || { all "no temporary file"; return 0; }
    rc=0
    git show "$BASE_SHA:$config" > "$old" 2>/dev/null && fresh=$(added_scenes "$old" "$config" 2>/dev/null) || rc=$?
    rm -f "$old"
    [ "$rc" -eq 0 ] || { all "$config could not be compared with the fork point"; return 0; }
    [[ "$fresh" != '!'* ]] || { all "${fresh#!} $config"; return 0; }
  else
    [ "$rc" -eq 0 ] || { all "the harness could not be compared with the fork point"; return 0; }
  fi
  checked=".scenes[] | $SHOT"
  scenes=$(jq -r "$checked"' | "\(.name)\t\(.path)"' "$config") || { all "$config is unreadable"; return 0; }
  serial=$(jq -r "$checked"' | select(.serial == true) | .name' "$config") || { all "$config is unreadable"; return 0; }

  live_body
  tmp=$(mktemp) || { all "no temporary file"; return 0; }
  expected_marker > "$tmp"
  found=$(cat "$tmp"); rm -f "$tmp"
  [ -z "$UNREAD" ] || { all "could not read $UNREAD"; return 0; }
  [ -n "$found" ] || { all "no visual-expect marker"; return 0; }
  source=${found%%$'\t'*}
  line=${found#*$'\t'}
  names=$(printf '%s' "$line" | sed -E 's/<!--[[:space:]]*visual-expect://; s/-->$//' | tr ',[:space:]' '\n' | sed '/^$/d')
  [ -n "$names" ] || { all "the visual-expect of $source names no scene"; return 0; }
  while IFS= read -r word; do
    [ "$word" != none ] || continue
    if ! [[ "$word" =~ ^[A-Za-z0-9._-]+$ ]] || ! grep -qxF -- "$word" <<< "$(cut -f1 <<< "$scenes")"; then
      all "\`$(plain "$word")\` in the visual-expect of $source is not a check scene in $config"
      return 0
    fi
    add "$word"
    selected="$selected$word"$'\n'
  done <<< "$names"

  while IFS= read -r entry; do
    [ -n "$entry" ] || continue
    local hit
    hit=$(printf '%s\n' "$scenes" | select_scenes "$entry")
    # An entry that selects nothing would be dead weight, and on its own would fail the run ("no scene matches").
    if [ -z "$hit" ] || ! [[ "$entry" =~ ^[A-Za-z0-9._/-]+$ ]]; then
      echo "::warning::smoke-routes entry '$(plain "$entry")' matches no check scene in $config; ignored."
      continue
    fi
    add "$entry"
    selected="$selected$hit"$'\n'
    smoke=1
  done < <(printf '%s\n' "${SMOKE_ROUTES:-}" | tr ',' '\n' | sed -E 's/^[[:space:]]+//; s/[[:space:]]+$//')

  # A new scene has no screenshot anyone has seen, so it is rendered whether or not the marker names it.
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || { all "the new scene \`$(plain "$name")\` cannot be named in ROUTES"; return 0; }
    ! grep -qxF -- "$name" <<< "$selected" || continue
    add "$name"
    selected="$selected$name"$'\n'
    new+=("$name")
  done <<< "$fresh"

  # visual/covers.json ({"<scene>": ["<path pattern>", ...]}): a scene is rendered too when the PR changes a file one of
  # its patterns matches. Its names and patterns are the PR's: printed through `plain`, given to git only as a pathspec.
  if [ -e "$covers" ] || [ -L "$covers" ]; then
    # One "s<TAB>name" line per scene, then a "p<TAB>pattern" line each. A control character would split a line: it
    # makes a name unknown and a pattern empty.
    entries=$(jq -rs 'if length == 1 and (.[0] | type == "object" and all(.[]; type == "array" and all(.[]; type == "string")))
      then .[0] | to_entries[] | "s\t\(.key | gsub("[[:cntrl:]]"; "?"))", (.value[] | "p\t\(if test("[[:cntrl:]]") then "" else . end)")
      else error("shape") end' "$covers" 2>/dev/null) || { all "$covers is not a JSON object of scene names with pattern lists"; return 0; }
    while IFS= read -r entry; do
      [ -n "$entry" ] || continue
      kind=${entry%%$'\t'*}
      value=${entry#*$'\t'}
      if [ "$kind" = s ]; then
        name=$value
        known=1
        if ! grep -qxF -- "$name" <<< "$(cut -f1 <<< "$scenes")"; then
          echo "::warning::$covers: '$(plain "$name")' is not a check scene in $config; ignored."
          known=0
        fi
        continue
      fi
      [ "$known" = 1 ] || continue
      if [ -z "$value" ] || [[ "$value" == /* ]] || [[ "$value" == *..* ]]; then
        echo "::warning::$covers: pattern '$(plain "$value")' of '$(plain "$name")' is empty, absolute or contains '..'; ignored."
        continue
      fi
      ! grep -qxF -- "$name" <<< "$selected" || continue
      # git's own matching: `*` stays within a directory, `**/` does not; a deleted or renamed file has its old path.
      rc=0
      git diff --quiet --no-renames "$BASE_SHA" HEAD -- ":(glob)$value" 2>/dev/null || rc=$?
      [ "$rc" -ne 0 ] || continue
      [ "$rc" -eq 1 ] || { all "a pattern of $covers could not be compared with the fork point"; return 0; }
      # A comma would split it in ROUTES.
      [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || { all "the scene \`$(plain "$name")\` of $covers cannot be named in ROUTES"; return 0; }
      add "$name"
      selected="$selected$name"$'\n'
      covered+=("$name")
    done <<< "$entries"
  fi

  [ -n "$routes" ] || { all "the visual-expect of $source expects no change and smoke-routes selects nothing"; return 0; }
  # visual-kit renders `serial` scenes one at a time, in scene order, against the same demo. A selected one may
  # read what an earlier one wrote, as it did in the full base render, so every serial scene before it runs too.
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    if grep -qxF -- "$name" <<< "$selected"; then
      earlier="$earlier$pending"
      pending=""
    else
      pending="$pending$name"$'\n'
    fi
  done <<< "$serial"
  local added=()
  while IFS= read -r name; do
    [ -n "$name" ] || continue
    # From scenes.json, unlike the marker's words: a comma would split it in ROUTES.
    [[ "$name" =~ ^[A-Za-z0-9._-]+$ ]] || { all "the earlier serial scene \`$(printf '%s' "$name" | tr -c 'A-Za-z0-9._-' '?' | cut -c1-80)\` cannot be named in ROUTES"; return 0; }
    add "$name"
    selected="$selected$name"$'\n'
    added+=("$name")
  done <<< "$earlier"

  n=$(printf '%s' "$selected" | sed '/^$/d' | sort -u | wc -l | tr -d ' ')
  local reason="the visual-expect of $source" also=""
  [ "$smoke" = 0 ] || reason="$reason + smoke"
  if [ "${#new[@]}" -gt 0 ]; then
    also=" + ${#new[@]} new scene(s) ($(printf '%s\n' "${new[@]}" | paste -sd, - | sed 's/,/, /g'))"
  fi
  if [ "${#covered[@]}" -gt 0 ]; then
    also="$also + ${#covered[@]} scene(s) of changed files ($(for name in "${covered[@]}"; do plain "$name"; done | paste -sd, - | sed 's/,/, /g'))"
  fi
  if [ "${#added[@]}" -gt 0 ]; then
    also="$also + ${#added[@]} earlier serial scene(s) ($(printf '%s\n' "${added[@]}" | paste -sd, - | sed 's/,/, /g'))"
  fi
  note "Narrowed to $n scene(s) from $reason$also: ROUTES=$routes"
  [ "${#new[@]}" -eq 0 ] || reason="$reason + new scenes"
  [ "${#covered[@]}" -eq 0 ] || reason="$reason + changed files"
  [ "${#added[@]}" -eq 0 ] || reason="$reason + earlier serial scenes"
  out "routes=$routes"
  out "reason=$reason"
}
