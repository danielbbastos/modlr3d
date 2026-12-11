#!/usr/bin/env bash
# Content policy: no third-party material and no naming of other CAD/design
# software in tracked files, file names, commit messages or branch names.
#
#   scripts/check_content_policy.sh                      tracked files + paths
#   scripts/check_content_policy.sh --commits A..B       also commit messages
#   scripts/check_content_policy.sh --text "branch-name" also an arbitrary text
#
# Exits 1 and lists file:line for every hit, 2 on bad usage. Text files are
# scanned by content and path; binary files (images, video, archives) only by
# path, so a screenshot is caught by its file name, not by what it shows. The
# terms are written with bracket tricks so this file never matches itself.
set -u
cd "$(git rev-parse --show-toplevel)"

usage() {
  echo "usage: $0 [--commits RANGE] [--text STRING]..." >&2
  exit 2
}

NB='(^|[^[:alnum:]_])'   # portable word boundaries
NE='([^[:alnum:]_]|$)'

# Case-insensitive terms that are always forbidden.
CORE="sh[a]pr|fusion ?3[6]0|[p]arasolid|[a]utodesk|[c]atia|[s]ketchup|[m]otorcycle|[c]oca|[t]ufts|[t]raceparts|[g]anter|[h]elicoil|[r]okae|[l]ebai|[i]tem24|wiki\\.[f]reecad|[p]ractice[- ](problem|sheet)"
WORD="${NB}([c]oke|[B]EG ?55|[s]iemens|[s]wpp)${NE}"
# Case-sensitive: the product names, not the physics words ("plasticity").
NAMES="${NB}([P]lasticity|PLASTICIT[Y]|[S]olid ?Edge|SOLID ?EDG[E])${NE}"
# Allowed only where the mouse navigation presets are described.
PRESET="${NB}[o]nshape${NE}|${NB}solid ?[w]orks${NE}"

CI="(${CORE})|(${WORD})"

# Files where the navigation preset names may appear (and only those names).
ALLOW=(
  ':!modlr3d/App/AppSettings.swift'
  ':!modlr3d/Localizable.xcstrings'
  ':!scripts/l10n/glossaries/*.md'
)
# No test mentions the presets; add its path here if one ever does.

fail=0
report() { printf '%s\n' "$1" >&2; fail=1; }

hits=$(git grep -nIiE "$CI" -- . ':!ThirdParty' 2>/dev/null)
[ -n "$hits" ] && report "$hits"

hits=$(git grep -nIE "$NAMES" -- . ':!ThirdParty' 2>/dev/null)
[ -n "$hits" ] && report "$hits"

hits=$(git grep -nIiE "$PRESET" -- . ':!ThirdParty' "${ALLOW[@]}" 2>/dev/null)
[ -n "$hits" ] && report "$hits"

paths=$(git ls-files -- . ':!ThirdParty' | { grep -iE "(${CI})|${PRESET}"; grep -E "$NAMES"; })
[ -n "$paths" ] && report "$(printf '%s\n' "$paths" | sed 's/$/: file name matches the content policy/')"

check_text() { # label, text
  local m
  m=$({ printf '%s\n' "$2" | grep -niE "(${CI})|${PRESET}"; printf '%s\n' "$2" | grep -nE "$NAMES"; })
  [ -n "$m" ] && report "$(printf '%s\n' "$m" | sed "s/^/$1:/")"
}

while [ $# -gt 0 ]; do
  case "$1" in
    --commits) [ $# -ge 2 ] || usage; check_text "commit-message" "$(git log --format=%B "$2")"; shift 2 ;;
    --text) [ $# -ge 2 ] || usage; check_text "text" "$2"; shift 2 ;;
    *) usage ;;
  esac
done

if [ "$fail" -ne 0 ]; then
  echo "content policy: the lines above name other software or carry third-party material (see CONTRIBUTING.md)." >&2
  exit 1
fi
echo "content policy: ok"
