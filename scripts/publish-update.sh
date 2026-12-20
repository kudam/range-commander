#!/usr/bin/env bash
# Publishes an existing private release to the public, installer-only repository.
set -euo pipefail

APP_NAME="Range Commander"
SLUG="range-commander"
# The private development repository; the public kudam/range-commander holds the source only.
SOURCE_REPO="kudam/$SLUG-dev"
PUBLIC_REPO="kudam/app-downloads"
FEED_URL="https://kudam.github.io/app-downloads/$SLUG/appcast.xml"
# macOS ties granted permissions to this certificate; never publish with another one.
SIGNING_CERT_SHA1="DE181B319AA085EF5B7C3109501234AEA376ABE9"
# Never let GitHub fall back to the account email in public commits.
COMMITTER_NAME="kudam"
COMMITTER_EMAIL="22303335+kudam@users.noreply.github.com"

usage() {
  cat >&2 <<'EOF'
Usage: scripts/publish-update.sh v<VERSION> [--check] [--allow-feed-rollback]
  --check                validate and sign the private release and compare it
                         with the live feed without publishing anything
  --allow-feed-rollback  publish even if the live feed cannot be read or already
                         has a higher or conflicting build (only warns)
EOF
  exit 2
}

TAG=""
CHECK_ONLY=0
ALLOW_FEED_ROLLBACK=0
for argument in "$@"; do
  case "$argument" in
    --check) CHECK_ONLY=1 ;;
    --allow-feed-rollback) ALLOW_FEED_ROLLBACK=1 ;;
    *)
      [[ -z "$TAG" && "$argument" =~ ^v[0-9]+\.[0-9]+\.[0-9]+$ ]] || usage
      TAG="$argument"
      ;;
  esac
done
[[ -n "$TAG" ]] || usage

VERSION="${TAG#v}"
PUBLIC_TAG="$SLUG-$TAG"
ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
WORK_DIR="$(mktemp -d "${TMPDIR:-/tmp}/$SLUG-publish.XXXXXX")"
MOUNT_POINT="$WORK_DIR/mount"
MOUNTED=0

# shellcheck source=lib/disk-image.sh
source "$ROOT_DIR/scripts/lib/disk-image.sh"
# Keeps WORK_DIR and fails the script if the image cannot be detached.
trap 'cleanup_disk_image_and_exit "$?" "$MOUNTED" "$MOUNT_POINT" "$WORK_DIR"' EXIT

fail() {
  echo "error: $*" >&2
  exit 1
}

# Refuses to publish over the live feed unless --allow-feed-rollback was given.
refuse_feed() {
  if [[ "$ALLOW_FEED_ROLLBACK" -eq 1 ]]; then
    echo "warning: $*; continuing because of --allow-feed-rollback" >&2
  else
    fail "$*; nothing was published (--allow-feed-rollback overrides this)"
  fi
}

plist_value() {
  /usr/libexec/PlistBuddy -c "Print :$1" "$APP/Contents/Info.plist"
}

# Read the live feed from the repository, not from GitHub Pages, which can lag
# behind. Its blob SHA makes the final update fail if the feed changes meanwhile.
FEED_PATH="repos/$PUBLIC_REPO/contents/$SLUG/appcast.xml"
LIVE_FEED="$WORK_DIR/live-appcast.xml"
LIVE_SHA=""
LIVE_READ=0
echo "Reading the live feed from $PUBLIC_REPO..."
if live_fields="$(gh api "$FEED_PATH" --jq '[.sha, (.content | gsub("\n"; ""))] | @tsv')" \
  && IFS=$'\t' read -r LIVE_SHA live_content <<<"$live_fields" \
  && [[ -n "$LIVE_SHA" && -n "$live_content" ]] \
  && printf '%s' "$live_content" | base64 --decode > "$LIVE_FEED"; then
  LIVE_READ=1
else
  LIVE_SHA=""
  refuse_feed "could not read the live feed $FEED_PATH"
fi

echo "Downloading $TAG from the private repository..."
gh release download "$TAG" -R "$SOURCE_REPO" -p '*.dmg' -D "$WORK_DIR"
DMGS=("$WORK_DIR"/*.dmg)
[[ "${#DMGS[@]}" -eq 1 && -f "${DMGS[0]}" ]] || fail "expected exactly one DMG in $TAG"
DMG="${DMGS[0]}"
DMG_NAME="$(basename "$DMG")"

mkdir "$MOUNT_POINT"
hdiutil attach "$DMG" -readonly -nobrowse -mountpoint "$MOUNT_POINT" >/dev/null
MOUNTED=1
APP="$MOUNT_POINT/$APP_NAME.app"

[[ "$(plist_value CFBundleShortVersionString)" == "$VERSION" ]] || fail "app version does not match $TAG"
[[ "$(plist_value SUFeedURL)" == "$FEED_URL" ]] || fail "app does not use the public feed $FEED_URL"
PUBLIC_KEY="$(plist_value SUPublicEDKey)"
[[ -n "$PUBLIC_KEY" ]] || fail "SUPublicEDKey is empty"
codesign --verify --deep --strict "$APP"
codesign --verify --strict -R="certificate leaf = H\"$SIGNING_CERT_SHA1\"" "$APP" \
  || fail "the app is not signed with the pinned release certificate"

# The installer is public: refuse signer names and local paths that identify the owner.
while IFS= read -r -d '' code; do
  # Capture first: with pipefail, an early `grep -q` exit could hide a match.
  authorities="$(codesign -dvv "$code" 2>&1 | sed -n 's/^Authority=//p' || true)"
  if [[ "$authorities" == *@* ]]; then
    fail "the signing certificate of ${code#"$MOUNT_POINT"/} contains an email address"
  fi
done < <(find "$APP" \( -name '*.app' -o -name '*.framework' -o -name '*.xpc' -o -type f -perm +111 \) -print0)

PRIVATE_PATTERNS=("/Users/$(id -un)/")
OWNER_EMAIL="$(git -C "$ROOT_DIR" config user.email || true)"
[[ "$OWNER_EMAIL" == *@users.noreply.github.com || -z "$OWNER_EMAIL" ]] || PRIVATE_PATTERNS+=("$OWNER_EMAIL")
for pattern in "${PRIVATE_PATTERNS[@]}"; do
  status=0
  grep -rqaF -- "$pattern" "$APP" || status=$?
  [[ "$status" -ne 0 ]] || fail "the app contains a private email address or home directory path"
  [[ "$status" -eq 1 ]] || fail "could not scan the app for private data"
done

detach_disk_image "$MOUNT_POINT"
MOUNTED=0

bash "$ROOT_DIR/scripts/generate-appcast.sh" "$DMG"
APPCAST="$WORK_DIR/appcast.xml"
xpath() {
  xmllint --xpath "string(//*[local-name()='enclosure']/@*[local-name()='$1'])" "$APPCAST"
}
DOWNLOAD_URL="$(xpath url)"
[[ "$DOWNLOAD_URL" == "https://github.com/$PUBLIC_REPO/releases/download/$PUBLIC_TAG/$DMG_NAME" ]] \
  || fail "unexpected enclosure URL: $DOWNLOAD_URL"

# Verify with the key shipped in the app, not with the signing key in Keychain.
cat > "$WORK_DIR/verify.swift" <<'SWIFT'
import CryptoKit
import Foundation

let arguments = CommandLine.arguments
guard arguments.count == 4,
      let keyData = Data(base64Encoded: arguments[2]),
      let signature = Data(base64Encoded: arguments[3]),
      let key = try? Curve25519.Signing.PublicKey(rawRepresentation: keyData),
      let file = try? Data(contentsOf: URL(fileURLWithPath: arguments[1])),
      key.isValidSignature(signature, for: file) else { exit(1) }
SWIFT
swift "$WORK_DIR/verify.swift" "$DMG" "$PUBLIC_KEY" "$(xpath edSignature)" \
  || fail "the DMG signature does not match SUPublicEDKey in the app"
echo "Verified: feed URL, signing key, signature and private data checks."

ALREADY_PUBLISHED=0
if [[ "$LIVE_READ" -eq 1 ]]; then
  echo "Comparing with the live feed:"
  compare_status=0
  bash "$ROOT_DIR/scripts/compare-appcast.sh" "$LIVE_FEED" "$APPCAST" || compare_status=$?
  case "$compare_status" in
    0) ;;
    3) ALREADY_PUBLISHED=1 ;;
    1) refuse_feed "the live feed already has a higher or conflicting build" ;;
    *) refuse_feed "the live feed could not be compared" ;;
  esac
fi

if [[ "$CHECK_ONLY" -eq 1 ]]; then
  echo "Check only; nothing was published."
  exit 0
fi

[[ "$(gh api "repos/$PUBLIC_REPO" --jq .private)" == "false" ]] || fail "$PUBLIC_REPO must be public"

# Publish the DMG first; the feed must never point to a missing download.
if ! gh release view "$PUBLIC_TAG" -R "$PUBLIC_REPO" >/dev/null 2>&1; then
  gh release create "$PUBLIC_TAG" "$DMG" -R "$PUBLIC_REPO" --target main --latest=false \
    --title "$APP_NAME $VERSION" \
    --notes "$APP_NAME $VERSION for Apple silicon, macOS 26 or later. The app is not notarized by Apple."
fi
curl -fsSL --retry 5 --retry-all-errors -o "$WORK_DIR/public.dmg" "$DOWNLOAD_URL" \
  || fail "the DMG cannot be downloaded without signing in: $DOWNLOAD_URL"
cmp -s "$DMG" "$WORK_DIR/public.dmg" || fail "the public DMG differs from the private release"

if [[ "$ALREADY_PUBLISHED" -eq 1 ]]; then
  echo "The live feed already publishes $APP_NAME $VERSION; it was not rewritten."
  echo "  download: $DOWNLOAD_URL"
  exit 0
fi

ARGS=(-f "message=Publish $APP_NAME $VERSION" -f branch=main
  -f "content=$(base64 -i "$APPCAST" | tr -d '\n')"
  -f "committer[name]=$COMMITTER_NAME" -f "committer[email]=$COMMITTER_EMAIL"
  -f "author[name]=$COMMITTER_NAME" -f "author[email]=$COMMITTER_EMAIL")
# Without a SHA (only after --allow-feed-rollback), GitHub only creates a missing feed.
if [[ -n "$LIVE_SHA" ]]; then
  ARGS+=(-f "sha=$LIVE_SHA")
fi
gh api -X PUT "$FEED_PATH" "${ARGS[@]}" --silent

echo "Waiting for GitHub Pages..."
for _ in {1..40}; do
  if curl -fsSL -o "$WORK_DIR/public.xml" "$FEED_URL?t=$(date +%s)" 2>/dev/null \
    && cmp -s "$APPCAST" "$WORK_DIR/public.xml"; then
    echo "Published: $FEED_URL"
    echo "  download: $DOWNLOAD_URL"
    exit 0
  fi
  sleep 15
done
fail "the feed was committed but is not available yet: $FEED_URL"
