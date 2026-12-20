#!/usr/bin/env bash
set -euo pipefail

ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd -P)"
STATE_DIR="$ROOT/build/agent-app-state"
XCODE_DERIVED="$HOME/Library/Developer/Xcode/DerivedData"

usage() {
  cat >&2 <<'EOF'
Usage:
  scripts/agent-apps.sh audit
  scripts/agent-apps.sh snapshot
  scripts/agent-apps.sh cleanup SNAPSHOT [--apply]
  scripts/agent-apps.sh prune [--apply]

audit:   List running Range Commander processes and common application copies.
snapshot: Record processes BEFORE launching a test app in Xcode; prints snapshot path.
cleanup: Close only NEW, verifiably Xcode-built processes since that snapshot.
prune:   Remove unused Range Commander .app BUILD PRODUCTS only (not installed apps).

cleanup and prune are dry-run unless --apply is given.
Never deletes or terminates apps under /Applications or ~/Applications.
EOF
  exit 2
}

# Debug has a separate wrapper name; both configurations keep the RangeCommander executable.
# Identify both by executable path, never by display name or bundle ID alone.
running_apps() {
  local pid command process_table
  if ! process_table="$(ps -axo pid=,command=)"; then
    printf 'error: cannot enumerate processes; refusing lifecycle action\n' >&2
    return 1
  fi
  if [[ -z "$process_table" ]]; then
    printf 'error: process enumeration returned no data; refusing lifecycle action\n' >&2
    return 1
  fi
  while read -r pid command; do
    [[ "$pid" =~ ^[0-9]+$ ]] || continue
    case "$command" in
      *"/RangeCommanderDev.app/Contents/MacOS/RangeCommander"*|*"/RangeCommander.app/Contents/MacOS/RangeCommander"*|*"/Range Commander.app/Contents/MacOS/RangeCommander"*)
        printf '%s\t%s\n' "$pid" "$command"
        ;;
    esac
  done <<< "$process_table"
}

# Never select installations, user apps, or arbitrary lookalike executables.
is_generated_process() {
  local command="$1"
  case "$command" in
    *"/Build/Products/"*"/RangeCommander.app/Contents/MacOS/RangeCommander"*|*"/Build/Products/"*"/RangeCommanderDev.app/Contents/MacOS/RangeCommander"*)
      case "$command" in
        "$ROOT/"*|"$XCODE_DERIVED/RangeCommander-"*) return 0 ;;
      esac
      ;;
  esac
  return 1
}

# Restrict deletion to Xcode-generated build products under recognized project roots.
is_generated_bundle() {
  local path="$1"
  case "$path" in
    "$ROOT/"*"/Build/Products/"*"/RangeCommanderDev.app"|\
    "$XCODE_DERIVED/RangeCommander-"*"/Build/Products/"*"/RangeCommanderDev.app"|\
    "$ROOT/"*"/Build/Products/"*"/RangeCommander.app"|\
    "$XCODE_DERIVED/RangeCommander-"*"/Build/Products/"*"/RangeCommander.app")
      return 0 ;;
  esac
  return 1
}

bundle_is_running() {
  local path="$1" process_table="$2" command pid
  while IFS=$'\t' read -r pid command; do
    [[ "$command" == *"$path/Contents/MacOS/RangeCommander"* ]] && return 0
  done <<< "$process_table"
  return 1
}

generated_bundles() {
  local folder
  for folder in "$ROOT/build" "$ROOT/DerivedData" "$XCODE_DERIVED"; do
    [[ -d "$folder" ]] || continue
    find "$folder" -type d \( -name 'RangeCommander.app' -o -name 'RangeCommanderDev.app' \) -print -prune 2>/dev/null || true
  done
}

case "${1:-}" in
  audit)
    [[ "$#" -eq 1 ]] || usage
    processes="$(running_apps)" || exit 1
    printf '%s\n' '--- Running Range Commander processes ---'
    printf '%s\n' "$processes"
    printf '%s\n' '--- Generated Xcode app bundles (not installed copies) ---'
    generated_bundles | while IFS= read -r path; do
      if is_generated_bundle "$path"; then
        printf 'BUILD %s\n' "$path"
      fi
    done
    printf '%s\n' '--- Common installed/manual locations (protected) ---'
    for folder in /Applications "$HOME/Applications" "$HOME/Downloads" "$HOME/Desktop"; do
      [[ -d "$folder" ]] || continue
      while IFS= read -r path; do
        case "$path" in
          */RangeCommanderDev.app|*/RangeCommander.app|*/Range\ Commander.app)
            printf 'KEEP  %s\n' "$path" ;;
        esac
      done < <(find "$folder" -type d -name '*.app' -print -prune 2>/dev/null || true)
    done
    printf '%s\n' 'Other copies elsewhere may not appear in this limited inventory.'
    ;;
  snapshot)
    [[ "$#" -eq 1 ]] || usage
    mkdir -p "$STATE_DIR"
    snapshot="$(mktemp "$STATE_DIR/before.XXXXXXXX")"
    if ! running_apps > "$snapshot"; then
      rm -f -- "$snapshot"
      exit 1
    fi
    printf '%s\n' "$snapshot"
    ;;
  cleanup)
    [[ "$#" -eq 2 || "$#" -eq 3 ]] || usage
    snapshot="$2"
    apply=0
    if [[ "$#" -eq 3 ]]; then
      [[ "$3" == "--apply" ]] || usage
      apply=1
    fi
    # Only accept snapshots emitted by THIS script in this project's ignored build/.
    [[ "$snapshot" == "$STATE_DIR"/before.* && -f "$snapshot" ]] || {
      printf 'Refusing unrecognized snapshot path: %s\n' "$snapshot" >&2
      exit 2
    }
    processes="$(running_apps)" || exit 1
    count=0
    failed=0
    while IFS=$'\t' read -r pid command; do
      [[ "$pid" =~ ^[0-9]+$ ]] || continue
      if grep -q "^${pid}"$'\t' "$snapshot"; then continue; fi
      if ! is_generated_process "$command"; then
        printf 'KEEP process %s (installed or unrecognized app origin)\n' "$pid"
        continue
      fi
      count=$((count+1))
      printf '%s process %s: %s\n' "$([[ "$apply" -eq 1 ]] && printf STOP || printf WOULD_STOP)" "$pid" "$command"
      if [[ "$apply" -eq 1 ]]; then
        # Recheck both PID identity and app path immediately before signaling.
        current="$(ps -p "$pid" -o command= 2>/dev/null || true)"
        if [[ "$current" != "$command" ]]; then
          printf 'SKIP process %s: identity changed\n' "$pid" >&2
          continue
        fi
        kill -TERM "$pid" 2>/dev/null || true
        sleep 1
        if ps -p "$pid" -o pid= >/dev/null 2>&1; then
          printf 'Process %s still running; no force kill attempted\n' "$pid" >&2
          failed=1
        fi
      fi
    done <<< "$processes"
    printf '%s eligible agent test instance(s); apply=%s\n' "$count" "$apply"
    [[ "$failed" -eq 0 ]] || exit 1
    ;;
  prune)
    [[ "$#" -eq 1 || "$#" -eq 2 ]] || usage
    apply=0
    if [[ "$#" -eq 2 ]]; then
      [[ "$2" == "--apply" ]] || usage
      apply=1
    fi
    count=0
    processes="$(running_apps)" || exit 1
    while IFS= read -r path; do
      is_generated_bundle "$path" || continue
      if bundle_is_running "$path" "$processes"; then
        printf 'KEEP running build product: %s\n' "$path"
        continue
      fi
      if [[ -L "$path" ]]; then
        printf 'SKIP symlink: %s\n' "$path"
        continue
      fi
      count=$((count+1))
      printf '%s %s\n' "$([[ "$apply" -eq 1 ]] && printf REMOVE || printf WOULD_REMOVE)" "$path"
      if [[ "$apply" -eq 1 ]]; then
        rm -rf -- "$path"
      fi
    done < <(generated_bundles)
    printf '%s eligible non-running build bundle(s); apply=%s\n' "$count" "$apply"
    ;;
  *) usage ;;
esac
