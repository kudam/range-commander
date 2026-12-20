#!/bin/bash

set -euo pipefail

if [[ "$#" -gt 2 ]]; then
	echo "Usage: $0 [path/to/Info.plist] [major.minor.patch]" >&2
	exit 2
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
PLIST_PATH="${1:-$ROOT_DIR/Resources/Info.plist}"
# An exact version to set instead of the next patch, for a new minor or major release.
REQUESTED_VERSION="${2:-}"

if [[ ! -f "$PLIST_PATH" ]]; then
	echo "error: Info.plist not found: $PLIST_PATH" >&2
	exit 1
fi

VERSION="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleShortVersionString' "$PLIST_PATH")"
BUILD="$(/usr/libexec/PlistBuddy -c 'Print :CFBundleVersion' "$PLIST_PATH")"

if [[ "$VERSION" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
	MAJOR="${BASH_REMATCH[1]}"
	MINOR="${BASH_REMATCH[2]}"
	PATCH="${BASH_REMATCH[3]}"
else
	echo "error: expected a numeric major.minor.patch version, found: $VERSION" >&2
	exit 1
fi

if [[ ! "$BUILD" =~ ^[0-9]+$ ]]; then
	echo "error: expected a numeric build version, found: $BUILD" >&2
	exit 1
fi

if [[ -n "$REQUESTED_VERSION" ]]; then
	if [[ ! "$REQUESTED_VERSION" =~ ^([0-9]+)\.([0-9]+)\.([0-9]+)$ ]]; then
		echo "error: expected a numeric major.minor.patch version, received: $REQUESTED_VERSION" >&2
		exit 1
	fi
	NEW_MAJOR="${BASH_REMATCH[1]}"
	NEW_MINOR="${BASH_REMATCH[2]}"
	NEW_PATCH="${BASH_REMATCH[3]}"
	# The requested version must be higher than the current one.
	if ! ((10#$NEW_MAJOR > 10#$MAJOR ||
		(10#$NEW_MAJOR == 10#$MAJOR && 10#$NEW_MINOR > 10#$MINOR) ||
		(10#$NEW_MAJOR == 10#$MAJOR && 10#$NEW_MINOR == 10#$MINOR && 10#$NEW_PATCH > 10#$PATCH))); then
		echo "error: $REQUESTED_VERSION is not higher than the current $VERSION" >&2
		exit 1
	fi
	NEXT_VERSION="$((10#$NEW_MAJOR)).$((10#$NEW_MINOR)).$((10#$NEW_PATCH))"
else
	NEXT_VERSION="${MAJOR}.${MINOR}.$((10#$PATCH + 1))"
fi
NEXT_BUILD="$((10#$BUILD + 1))"

/usr/libexec/PlistBuddy -c "Set :CFBundleShortVersionString $NEXT_VERSION" "$PLIST_PATH"
/usr/libexec/PlistBuddy -c "Set :CFBundleVersion $NEXT_BUILD" "$PLIST_PATH"

printf 'version=%s\nbuild=%s\n' "$NEXT_VERSION" "$NEXT_BUILD"
