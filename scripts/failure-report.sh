#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
usage() {
  printf 'Usage: %s [--log EXISTING_LOG_FILE]\n' "$0" >&2
  exit 2
}
log=""
case "$#" in
  0) ;;
  2) [[ "$1" == "--log" && -f "$2" && -r "$2" ]] || usage; log="$2" ;;
  *) usage ;;
esac

cd "$ROOT_DIR"
printf '%s\n' '--- Focused diagnostic context ---'
printf 'Branch: %s\n' "$(git branch --show-current)"
printf 'Commit: %s\n' "$(git rev-parse --short HEAD)"
printf '%s\n' 'Tracked diff summary:'
git diff --stat
git diff --cached --stat
printf '%s\n' 'Working tree summary:'
git status --short

if [[ -n "$log" ]]; then
  printf '%s\n' '--- Recent failure lines (up to 30 matches from last 300 log lines) ---'
  tail -n 300 "$log" | grep -Ei 'error:|fatal error|failed|test case.*fail' | tail -n 30 | cut -c 1-400 || true
  printf '%s\n' '--- Final 20 log lines (truncated to 400 characters) ---'
  tail -n 20 "$log" | cut -c 1-400
fi
printf '%s\n' 'Review and redact file paths/secrets before passing this report or logs to another agent.'
printf '%s\n' 'GUI evidence (screenshots, reproduction, expected vs actual) must be collected separately with Computer Use.'
