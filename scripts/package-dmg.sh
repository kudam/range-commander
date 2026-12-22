#!/bin/bash

set -euo pipefail

if [[ "$#" -ne 0 ]]; then
	echo "Usage: $0" >&2
	exit 2
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUTPUT_DIR="$ROOT_DIR/build/release"
DERIVED_DATA_DIR="$OUTPUT_DIR/DerivedData"
# SHA-1 of the release certificate; empty keeps a local ad-hoc build.
SIGNING_IDENTITY="${RANGE_COMMANDER_SIGNING_IDENTITY:-}"
SIGNING_KEYCHAIN="${RANGE_COMMANDER_SIGNING_KEYCHAIN:-}"
if [[ -n "$SIGNING_IDENTITY" && ! "$SIGNING_IDENTITY" =~ ^[[:xdigit:]]{40}$ ]]; then
	echo "error: RANGE_COMMANDER_SIGNING_IDENTITY must be a certificate SHA-1" >&2
	exit 1
fi
mkdir -p "$OUTPUT_DIR"

WORK_DIR="$(mktemp -d "$OUTPUT_DIR/.range-commander-package.XXXXXX")"
MOUNT_POINT="$WORK_DIR/mount"
MOUNTED=0

# shellcheck source=lib/disk-image.sh
source "$ROOT_DIR/scripts/lib/disk-image.sh"
# Keeps WORK_DIR and fails the script if the image cannot be detached.
trap 'cleanup_disk_image_and_exit "$?" "$MOUNTED" "$MOUNT_POINT" "$WORK_DIR"' EXIT

ARCHIVE_PATH="$WORK_DIR/RangeCommander.xcarchive"

# SwiftTerm and its build-info plugin are pinned to an exact reviewed version and revision.
xcodebuild \
	-skipPackagePluginValidation \
	-quiet \
	-project "$ROOT_DIR/RangeCommander.xcodeproj" \
	-scheme RangeCommander \
	-configuration Release \
	-destination 'platform=macOS,arch=arm64' \
	-derivedDataPath "$DERIVED_DATA_DIR" \
	-archivePath "$ARCHIVE_PATH" \
	-onlyUsePackageVersionsFromResolvedFile \
	ARCHS=arm64 \
	ONLY_ACTIVE_ARCH=YES \
	CODE_SIGNING_ALLOWED=YES \
	CODE_SIGNING_REQUIRED=YES \
	CODE_SIGN_IDENTITY=- \
	archive

APP_PATH="$ARCHIVE_PATH/Products/Applications/RangeCommander.app"
if [[ ! -d "$APP_PATH" ]]; then
	echo "error: Xcode archive did not contain $APP_PATH" >&2
	exit 1
fi

INFO_PLIST="$APP_PATH/Contents/Info.plist"
VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$INFO_PLIST")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$INFO_PLIST")"
SAFE_VERSION="$(printf '%s' "$VERSION" | tr -c 'A-Za-z0-9._-' '_')"
SAFE_BUILD="$(printf '%s' "$BUILD" | tr -c 'A-Za-z0-9._-' '_')"
DMG_NAME="RangeCommander-${SAFE_VERSION}-${SAFE_BUILD}-arm64.dmg"
DMG_PATH="$OUTPUT_DIR/$DMG_NAME"
STAGED_DMG="$WORK_DIR/$DMG_NAME"

ARCHS_FOUND="$(lipo -archs "$APP_PATH/Contents/MacOS/RangeCommander")"
if [[ "$ARCHS_FOUND" != "arm64" ]]; then
	echo "error: expected an arm64-only app executable, found: $ARCHS_FOUND" >&2
	exit 1
fi

sign_code() {
	local args=(--force --sign "$SIGNING_IDENTITY" --timestamp=none)
	if [[ -n "$SIGNING_KEYCHAIN" ]]; then
		args+=(--keychain "$SIGNING_KEYCHAIN")
	fi
	codesign "${args[@]}" "$@"
}

verify_signer() {
	local app="$1" sparkle="$1/Contents/Frameworks/Sparkle.framework/Versions/B" code
	[[ -n "$SIGNING_IDENTITY" ]] || return 0
	for code in "$app" "$sparkle" "$sparkle/Autoupdate" "$sparkle/Updater.app" \
		"$sparkle/XPCServices/Installer.xpc" "$sparkle/XPCServices/Downloader.xpc"; do
		codesign --verify --strict -R="certificate leaf = H\"$SIGNING_IDENTITY\"" "$code" || return 1
	done
}

if [[ -n "$SIGNING_IDENTITY" ]]; then
	# Sign from the inside out, as Sparkle documents; do not use --deep.
	SPARKLE="$APP_PATH/Contents/Frameworks/Sparkle.framework/Versions/B"
	sign_code --options runtime "$SPARKLE/XPCServices/Installer.xpc"
	sign_code --options runtime --preserve-metadata=entitlements "$SPARKLE/XPCServices/Downloader.xpc"
	sign_code --options runtime "$SPARKLE/Autoupdate"
	sign_code --options runtime "$SPARKLE/Updater.app"
	sign_code --options runtime "$SPARKLE"
	sign_code --preserve-metadata=entitlements "$APP_PATH"
fi

codesign --verify --deep --strict --verbose=2 "$APP_PATH"
verify_signer "$APP_PATH"
SIGNATURE_DETAILS="$(codesign -dv --verbose=2 "$APP_PATH" 2>&1 || true)"
if [[ "$SIGNATURE_DETAILS" == *"Signature=adhoc"* ]]; then
	echo "Signature: ad-hoc (local build; not suitable for direct Gatekeeper-approved distribution)"
else
	echo "Signature details:"
	printf '%s\n' "$SIGNATURE_DETAILS" | sed -n '1,12p'
fi

STAGING_DIR="$WORK_DIR/staging"
mkdir -p "$STAGING_DIR"
ditto "$APP_PATH" "$STAGING_DIR/Range Commander.app"
ln -s /Applications "$STAGING_DIR/Applications"

hdiutil create \
	-volname 'Range Commander' \
	-srcfolder "$STAGING_DIR" \
	-format UDZO \
	-imagekey zlib-level=9 \
	"$STAGED_DMG"

hdiutil verify "$STAGED_DMG"

mkdir -p "$MOUNT_POINT"
hdiutil attach "$STAGED_DMG" -readonly -nobrowse -mountpoint "$MOUNT_POINT"
MOUNTED=1

[[ -d "$MOUNT_POINT/Range Commander.app" ]] || {
	echo "error: mounted image is missing Range Commander.app" >&2
	exit 1
}
[[ -L "$MOUNT_POINT/Applications" ]] || {
	echo "error: mounted image is missing the Applications shortcut" >&2
	exit 1
}
[[ "$(readlink "$MOUNT_POINT/Applications")" == "/Applications" ]] || {
	echo "error: Applications shortcut does not point to /Applications" >&2
	exit 1
}
[[ "$(lipo -archs "$MOUNT_POINT/Range Commander.app/Contents/MacOS/RangeCommander")" == "arm64" ]] || {
	echo "error: mounted app is not arm64-only" >&2
	exit 1
}
codesign --verify --deep --strict --verbose=2 "$MOUNT_POINT/Range Commander.app"
verify_signer "$MOUNT_POINT/Range Commander.app"

detach_disk_image "$MOUNT_POINT"
MOUNTED=0

mv -f "$STAGED_DMG" "$DMG_PATH"
echo "Created: $DMG_PATH"
du -h "$DMG_PATH"
if [[ -n "$SIGNING_IDENTITY" ]]; then
	echo "The app was signed with certificate $SIGNING_IDENTITY and was not notarized."
else
	echo "The app was built with an ad-hoc signature and was not notarized."
fi
