#!/usr/bin/env bash
set -euo pipefail

usage() {
  cat >&2 <<'EOF'
Usage: scripts/generate-appcast.sh <path-to-dmg> [download-url-prefix]

Signs a packaged Range Commander DMG with Sparkle's EdDSA key from the macOS
Keychain (via Sparkle's `sign_update` tool) and writes a valid `appcast.xml`
next to the DMG.

If [download-url-prefix] is omitted, the enclosure URL defaults to:
  https://github.com/kudam/app-downloads/releases/download/range-commander-v<VERSION>/<DMG_NAME>

Environment overrides:
  SPARKLE_SIGN_UPDATE   Explicit path to Sparkle's sign_update binary
  SPARKLE_ACCOUNT       Keychain account name passed to sign_update (optional)
EOF
  exit 2
}

if [[ "$#" -lt 1 || "$#" -gt 2 ]]; then
  usage
fi

if [[ "$1" == "-h" || "$1" == "--help" ]]; then
  usage
fi

DMG_INPUT="$1"
URL_PREFIX="${2:-}"

if [[ ! -f "$DMG_INPUT" ]]; then
  echo "error: DMG file not found: $DMG_INPUT" >&2
  exit 1
fi

DMG_DIR="$(cd "$(dirname "$DMG_INPUT")" && pwd)"
DMG_NAME="$(basename "$DMG_INPUT")"
DMG_PATH="$DMG_DIR/$DMG_NAME"
APPCAST_PATH="$DMG_DIR/appcast.xml"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"

find_sign_update() {
  if [[ -n "${SPARKLE_SIGN_UPDATE:-}" ]]; then
    if [[ -x "$SPARKLE_SIGN_UPDATE" ]]; then
      printf '%s\n' "$SPARKLE_SIGN_UPDATE"
      return 0
    fi
    echo "error: SPARKLE_SIGN_UPDATE is not executable: $SPARKLE_SIGN_UPDATE" >&2
    return 1
  fi

  local candidate
  local search_roots=(
    "$ROOT_DIR/.build/artifacts"
    "$ROOT_DIR/build/release/DerivedData"
    "$HOME/Library/Developer/Xcode/DerivedData"
  )

  for root in "${search_roots[@]}"; do
    [[ -d "$root" ]] || continue
    candidate="$(find "$root" -maxdepth 8 -type f -path '*/Sparkle/bin/sign_update' -perm -u+x 2>/dev/null | head -n 1 || true)"
    if [[ -n "$candidate" && -x "$candidate" ]]; then
      printf '%s\n' "$candidate"
      return 0
    fi
  done

  echo "error: could not find Sparkle's sign_update binary." >&2
  echo "Run 'swift package resolve' or 'bash scripts/build.sh --xcode' first, or set SPARKLE_SIGN_UPDATE." >&2
  return 1
}

SIGN_UPDATE="$(find_sign_update)"

# shellcheck source=lib/disk-image.sh
source "$ROOT_DIR/scripts/lib/disk-image.sh"
MOUNT_POINT="$(mktemp -d "${TMPDIR:-/tmp}/range-commander-appcast.XXXXXX")"
MOUNTED=0
# Keeps the mount point and fails the script if the image cannot be detached.
trap 'cleanup_disk_image_and_exit "$?" "$MOUNTED" "$MOUNT_POINT" "$MOUNT_POINT"' EXIT

hdiutil attach "$DMG_PATH" -readonly -nobrowse -mountpoint "$MOUNT_POINT" >/dev/null
MOUNTED=1

APP_INFO_PLIST=""
for app_name in "Range Commander.app" "RangeCommander.app"; do
  if [[ -f "$MOUNT_POINT/$app_name/Contents/Info.plist" ]]; then
    APP_INFO_PLIST="$MOUNT_POINT/$app_name/Contents/Info.plist"
    break
  fi
done

if [[ -z "$APP_INFO_PLIST" ]]; then
  echo "error: could not locate Range Commander.app/Contents/Info.plist inside $DMG_PATH" >&2
  exit 1
fi

SHORT_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$APP_INFO_PLIST")"
BUILD_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$APP_INFO_PLIST")"
MIN_SYSTEM_VERSION="$(/usr/libexec/PlistBuddy -c 'Print :LSMinimumSystemVersion' "$APP_INFO_PLIST" 2>/dev/null || echo '26.0')"

detach_disk_image "$MOUNT_POINT"
MOUNTED=0

SIGN_ARGS=(-p)
if [[ -n "${SPARKLE_ACCOUNT:-}" ]]; then
  SIGN_ARGS=(--account "$SPARKLE_ACCOUNT" -p)
fi

ED_SIGNATURE="$("$SIGN_UPDATE" "${SIGN_ARGS[@]}" "$DMG_PATH" | tr -d '\r\n')"
if [[ -z "$ED_SIGNATURE" ]]; then
  echo "error: sign_update returned an empty EdDSA signature" >&2
  exit 1
fi

DMG_LENGTH="$(stat -f%z "$DMG_PATH")"
PUB_DATE="$(LC_ALL=C date -u '+%a, %d %b %Y %H:%M:%S +0000')"

if [[ -n "$URL_PREFIX" ]]; then
  BASE_URL="${URL_PREFIX%/}"
else
  BASE_URL="https://github.com/kudam/app-downloads/releases/download/range-commander-v${SHORT_VERSION}"
fi

ENCLOSURE_URL="${BASE_URL}/${DMG_NAME}"

python3 - "$APPCAST_PATH" "$SHORT_VERSION" "$BUILD_VERSION" "$MIN_SYSTEM_VERSION" "$PUB_DATE" "$ENCLOSURE_URL" "$DMG_LENGTH" "$ED_SIGNATURE" <<'PY'
import sys
from xml.sax.saxutils import escape, quoteattr

(
    output_path,
    short_version,
    build_version,
    min_system_version,
    pub_date,
    enclosure_url,
    dmg_length,
    ed_signature,
) = sys.argv[1:]

xml = f"""<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
    <channel>
        <title>Range Commander</title>
        <link>https://github.com/kudam/app-downloads/releases</link>
        <description>Most recent updates to Range Commander.</description>
        <language>en</language>
        <item>
            <title>Version {escape(short_version)}</title>
            <pubDate>{escape(pub_date)}</pubDate>
            <sparkle:version>{escape(build_version)}</sparkle:version>
            <sparkle:shortVersionString>{escape(short_version)}</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>{escape(min_system_version)}</sparkle:minimumSystemVersion>
            <enclosure
                url={quoteattr(enclosure_url)}
                length={quoteattr(dmg_length)}
                type="application/octet-stream"
                sparkle:edSignature={quoteattr(ed_signature)} />
        </item>
    </channel>
</rss>
"""

with open(output_path, "w", encoding="utf-8") as handle:
    handle.write(xml)
PY

if command -v xmllint >/dev/null 2>&1; then
  xmllint --noout "$APPCAST_PATH"
fi

echo "Generated: $APPCAST_PATH"
echo "  version: $SHORT_VERSION ($BUILD_VERSION)"
echo "  url:     $ENCLOSURE_URL"
echo "  length:  $DMG_LENGTH"
