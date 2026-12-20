#!/usr/bin/env bash
set -euo pipefail

if [[ "$#" -ne 0 ]]; then
  printf 'Usage: %s\n' "$0" >&2
  exit 2
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
failures=0

ok()   { printf 'OK   %s\n' "$1"; }
fail() { printf 'FAIL %s\n' "$1" >&2; failures=$((failures + 1)); }

if [[ "$(uname -s)" == "Darwin" ]]; then ok "macOS"; else fail "Requires macOS"; fi
if [[ "$(uname -m)" == "arm64" ]]; then ok "Apple Silicon (arm64)"; else fail "Expected native arm64 Mac"; fi

for executable in xcodebuild xcode-select swift git; do
  if command -v "$executable" >/dev/null 2>&1; then
    ok "$executable: $(command -v "$executable")"
  else
    fail "$executable is not installed / not on PATH"
  fi
done

if command -v xcode-select >/dev/null 2>&1; then
  developer_dir="$(xcode-select -p 2>/dev/null || true)"
  if [[ -n "$developer_dir" && -d "$developer_dir/Platforms/MacOSX.platform" ]]; then
    ok "Full Xcode selected: $developer_dir"
  else
    fail "Select full Xcode: sudo xcode-select -s /Applications/Xcode.app/Contents/Developer"
  fi
fi

for path in \
  "RangeCommander.xcodeproj" \
  "ThirdParty/LibArchive/LibArchive.xcframework" \
  "ThirdParty/LibCurl/CurlLib.xcframework" \
  "ThirdParty/LibSSH2/LibSSH2.xcframework" \
  "ThirdParty/Vectorscan/Vectorscan.xcframework"; do
  if [[ -e "$ROOT_DIR/$path" ]]; then ok "$path"; else fail "Missing $path"; fi
done

if [[ "$failures" -ne 0 ]]; then
  printf '%s prerequisite(s) failed. No project files were changed.\n' "$failures" >&2
  exit 1
fi

printf 'Environment ready. This does not verify build, tests, signing or GUI behavior.\n'
