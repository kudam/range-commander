#!/usr/bin/env bash
set -euo pipefail

if [[ "$#" -ne 0 ]]; then
  printf 'Usage: %s\n' "$0" >&2
  exit 2
fi

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
cd "$ROOT_DIR"

printf '%s\n' '--- Current branch ---'
git branch --show-current
printf '%s\n' '--- Working tree status ---'
git status --short
printf '%s\n' '--- Unstaged diff summary ---'
git diff --stat
printf '%s\n' '--- Staged diff summary ---'
git diff --cached --stat
printf '%s\n' '--- Whitespace checks ---'
git diff --check
git diff --cached --check
printf 'No whitespace errors detected in tracked changes. Untracked files were not checked.\n'
