#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
usage() {
  printf 'Usage: %s [--xcode|--swift] [--release]\n' "$0" >&2
  exit 2
}

mode="xcode"
mode_selected=0
configuration="Debug"
while [[ "$#" -gt 0 ]]; do
  case "$1" in
    --xcode)
      [[ "$mode_selected" -eq 0 ]] || usage
      mode="xcode"
      mode_selected=1
      ;;
    --swift)
      [[ "$mode_selected" -eq 0 ]] || usage
      mode="swift"
      mode_selected=1
      ;;
    --release) configuration="Release" ;;
    *) usage ;;
  esac
  shift
done

cd "$ROOT_DIR"
if [[ "$mode" == "swift" ]]; then
  if [[ "$configuration" == "Release" ]]; then
    printf 'SwiftPM Release build (no app launch).\n'
    swift build -c release
  else
    printf 'SwiftPM Debug build (no app launch).\n'
    swift build
  fi
else
  printf 'Xcode %s build for My Mac / arm64 (no app launch).\n' "$configuration"
  # SwiftTerm and its build-info plugin are pinned to an exact reviewed version and revision.
  xcodebuild -project RangeCommander.xcodeproj \
    -skipPackagePluginValidation \
    -scheme RangeCommander \
    -configuration "$configuration" \
    -destination 'platform=macOS,arch=arm64' \
    build
fi
