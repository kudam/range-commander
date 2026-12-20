#!/usr/bin/env bash
# Compares the single update item of a live Sparkle appcast with a new one.
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
Usage: scripts/compare-appcast.sh <live-appcast.xml> <new-appcast.xml>

Prints both versions and a verdict. Exit status:
  0  the new feed has a higher build (sparkle:version); publishing is allowed
  1  refused: the new build is lower, or equal with a different item
  2  usage error
  3  the item is already published (same build, URL, length, signature,
     version and minimum system; pubDate is ignored)
  4  a feed is missing, invalid, has not exactly one item, or a build is not
     a whole number
EOF
  exit 2
}

[[ "$#" -eq 2 ]] || usage

invalid() {
  echo "error: $*" >&2
  exit 4
}

# Reads one feed into globals prefixed with $2 (LIVE_ or NEW_).
read_feed() {
  local file="$1" prefix="$2" item="//*[local-name()='item']" count field name value
  [[ -f "$file" ]] || invalid "feed not found: $file"
  count="$(xmllint --xpath "count($item)" "$file" 2>/dev/null)" || invalid "not a readable XML feed: $file"
  [[ "$count" == 1 ]] || invalid "expected exactly one item in $file, found ${count:-none}"
  for field in version shortVersionString minimumSystemVersion enclosure:url enclosure:length enclosure:edSignature; do
    case "$field" in
      enclosure:*) name="${field#enclosure:}"; value="$item/*[local-name()='enclosure']/@*[local-name()='$name']" ;;
      *) name="$field"; value="$item/*[local-name()='$name']" ;;
    esac
    value="$(xmllint --xpath "normalize-space($value)" "$file" 2>/dev/null)" || invalid "could not read $name from $file"
    if [[ -z "$value" && "$name" != minimumSystemVersion ]]; then
      invalid "$file has no $name"
    fi
    printf -v "$prefix$name" '%s' "$value"
  done
  local build_var="${prefix}version"
  [[ "${!build_var}" =~ ^[0-9]+$ ]] || invalid "the build (sparkle:version) in $file is not a whole number: ${!build_var}"
}

# Prints -1, 0 or 1 comparing two whole numbers of any length.
compare_numbers() {
  local a="${1#"${1%%[!0]*}"}" b="${2#"${2%%[!0]*}"}"
  a="${a:-0}" b="${b:-0}"
  if (( ${#a} != ${#b} )); then
    (( ${#a} < ${#b} )) && echo -1 || echo 1
  elif [[ "$a" == "$b" ]]; then
    echo 0
  elif [[ "$a" < "$b" ]]; then
    echo -1
  else
    echo 1
  fi
}

read_feed "$1" LIVE_
read_feed "$2" NEW_

echo "live: $LIVE_shortVersionString (build $LIVE_version)"
echo "new:  $NEW_shortVersionString (build $NEW_version)"

case "$(compare_numbers "$NEW_version" "$LIVE_version")" in
  1)
    echo "verdict: newer build; publishing is allowed"
    exit 0
    ;;
  -1)
    echo "verdict: refused, the new build is lower than the live one"
    exit 1
    ;;
esac

for name in shortVersionString minimumSystemVersion url length edSignature; do
  live_var="LIVE_$name" new_var="NEW_$name"
  if [[ "${!live_var}" != "${!new_var}" ]]; then
    echo "verdict: refused, the same build differs in $name"
    echo "  live: ${!live_var}"
    echo "  new:  ${!new_var}"
    exit 1
  fi
done
echo "verdict: already published, the live item is identical"
exit 3
