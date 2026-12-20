#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
usage() {
  printf 'Usage: %s quick | focused SWIFT_TEST_REGEX | full\n' "$0" >&2
  exit 2
}

[[ "$#" -ge 1 ]] || usage
mode="$1"
case "$mode" in
  quick|focused|full) ;;
  *) usage ;;
esac
if [[ "$mode" == "focused" ]]; then
  [[ "$#" -eq 2 && -n "$2" ]] || usage
else
  [[ "$#" -eq 1 ]] || usage
fi

bash "$ROOT_DIR/scripts/doctor.sh"
case "$mode" in
  quick)
    bash "$ROOT_DIR/scripts/build.sh" --swift
    ;;
  focused)
    # swift test builds the test target; a second build would be redundant.
    bash "$ROOT_DIR/scripts/test.sh" --filter "$2"
    ;;
  full)
    bash "$ROOT_DIR/scripts/build.sh" --xcode
    bash "$ROOT_DIR/scripts/test.sh" --all
    ;;
  *) usage ;;
esac

bash "$ROOT_DIR/scripts/change-summary.sh"
printf 'Verification (%s) succeeded. UI behavior still requires real-app Computer Use evidence.\n' "$mode"
