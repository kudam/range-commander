#!/usr/bin/env bash
# Opt-in and local only: runs the DiskImage…Tests classes on small disposable disk images.
# It detaches only what it attached itself and never touches /Volumes.
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
TIME_LIMIT=900
if [[ "$#" -gt 1 ]]; then
  printf 'Usage: %s [SWIFT_TEST_REGEX]\n' "$0" >&2
  exit 2
fi
if [[ -n "${CI:-}" ]]; then
  printf 'Disk-image tests run only locally, never in CI.\n' >&2
  exit 2
fi

# Find out which classes the filter selects, so that only their images are attached. SwiftPM
# matches it against the same names: "RangeCommanderTests.Class/test".
filter="${1:-DiskImage(Copy|Exchange|Quarantine|Rename)Tests/}"
image_tests="$(awk '
  FNR == 1 { name = "" }
  /^[a-z ]*class / { name = match($0, /DiskImage(Copy|Exchange|Quarantine|Rename)Tests/) ? substr($0, RSTART, RLENGTH) : "" }
  name != "" && $1 == "func" && $2 ~ /^test/ {
    method = $2
    sub(/\(.*/, "", method)
    print "RangeCommanderTests." name "/" method
  }
' "$ROOT_DIR"/Tests/RangeCommanderTests/*.swift)"
selected="$(grep -E -- "$filter" <<<"$image_tests" || true)"
if [[ -z "$selected" ]]; then
  printf 'No disk-image test matches: %s\n' "$filter" >&2
  exit 2
fi
selects() { [[ "$selected" == *"DiskImage$1Tests/"* ]]; }

work="$(mktemp -d "${TMPDIR:-/tmp}/range-commander-disk-images.XXXXXXXX")"
work="$(cd "$work" && pwd -P)"
mounts="$work/mounts"
mkdir "$mounts"
names=()
test_pid=""

is_mounted() { [[ "$(stat -f %d "$1")" != "$(stat -f %d "$mounts")" ]]; }

# Prints a process and all its descendants, parents first.
process_tree() {
  local child
  printf '%s\n' "$1"
  for child in $(pgrep -P "$1" || true); do process_tree "$child"; done
}

# Prints those of the given processes that still run. A zombie has already ended.
still_running() {
  local pid state
  for pid in "$@"; do
    state="$(ps -o stat= -p "$pid" 2>/dev/null || true)"
    if [[ -n "$state" && "$state" != Z* ]]; then printf '%s\n' "$pid"; fi
  done
}

stop_tests() {
  [[ -n "$test_pid" ]] || return 0
  # swift test runs xctest in another process group, so signal exactly the
  # processes this script started. A child test also ends itself after a while.
  local pids pid alive=""
  pids="$(process_tree "$test_pid")"
  for pid in $pids; do kill -TERM "$pid" 2>/dev/null || true; done
  for _ in 1 2 3 4 5; do
    alive="$(still_running $pids)"
    [[ -n "$alive" ]] || break
    sleep 1
  done
  for pid in $alive; do kill -KILL "$pid" 2>/dev/null || true; done
  for _ in 1 2 3 4 5; do
    alive="$(still_running $alive)"
    [[ -n "$alive" ]] || break
    sleep 1
  done
  if [[ -n "$alive" ]]; then
    # It may be stuck in the kernel on one of the images, so anything that touches them, even
    # `stat`, could get stuck too. Waiting for the process could take forever.
    printf 'ERROR: these test processes survived KILL: %s\n' "${alive//$'\n'/ }" >&2
    printf 'Nothing was detached or removed. Restart the Mac before touching: %s\n' "$work" >&2
    exit 1
  fi
  wait "$test_pid" 2>/dev/null || true
  test_pid=""
}

cleanup() {
  local status=$? name target
  trap - EXIT
  trap '' INT TERM HUP
  stop_tests
  for name in ${names[@]+"${names[@]}"}; do
    # Prefer the device recorded when attaching. An interrupted attach leaves only
    # the mount point, which was recorded before it.
    if [[ -s "$work/$name.device" ]]; then
      target="$(<"$work/$name.device")"
    elif is_mounted "$mounts/$name"; then
      target="$mounts/$name"
    else
      continue
    fi
    hdiutil detach "$target" >/dev/null 2>&1 || {
      sleep 2
      hdiutil detach "$target" -force >/dev/null 2>&1 || true
    }
  done
  for name in ${names[@]+"${names[@]}"}; do
    if is_mounted "$mounts/$name"; then
      printf 'ERROR: still mounted, so %s was kept: %s\n' "$work" "$mounts/$name" >&2
      exit 1
    fi
  done
  if hdiutil info | grep -F "$work/" >&2; then
    printf 'ERROR: the images above are still attached, so %s was kept.\n' "$work" >&2
    exit 1
  fi
  rm -rf -- "$work"
  printf 'Disk images: all detached and removed.\n'
  exit "$status"
}
trap cleanup EXIT
trap 'exit 130' INT
trap 'exit 143' TERM HUP

attach() {
  local name="$1" size="$2" filesystem="$3" index hint
  mkdir "$mounts/$name"
  names+=("$name")
  hdiutil create -quiet -size "$size" -fs "$filesystem" -volname RCTEST -layout GPTSPUD "$work/$name.dmg"
  hdiutil attach "$work/$name.dmg" -nobrowse -noautoopen -owners on \
    -mountpoint "$mounts/$name" -plist >"$work/$name.plist" 2>"$work/$name.log" || {
      cat "$work/$name.log" >&2
      exit 1
    }
  for index in 0 1 2 3 4 5; do
    hint="$(plutil -extract "system-entities.$index.content-hint" raw -o - "$work/$name.plist" 2>/dev/null || true)"
    if [[ "$hint" == "GUID_partition_scheme" ]]; then
      plutil -extract "system-entities.$index.dev-entry" raw -o - "$work/$name.plist" >"$work/$name.device"
    fi
  done
  if [[ ! -s "$work/$name.device" ]] || ! is_mounted "$mounts/$name"; then
    printf 'The %s image was not mounted where expected.\n' "$name" >&2
    exit 1
  fi
}

if selects Copy || selects Exchange || selects Rename; then
  attach apfs 24m "APFS"
  attach case 24m "Case-sensitive APFS"
  attach exfat 24m "ExFAT"
  attach fat32 40m "MS-DOS FAT32"
  attach hfs 24m "HFS+"
fi
if selects Copy || selects Exchange; then
  # One image for each full-disk scenario, see DiskImageCopyTests.verifyFull.
  for scenario in 1 2 3 4 5 6 7 8 9 10 11; do attach "exfat$scenario" 12m "ExFAT"; done
  # For DiskImageExchangeTests. These get full too, but other files have to fit first.
  attach exfat12 24m "ExFAT"
  attach exfat13 24m "ExFAT"
fi
# Extraction and sparse copies need more than 64 MiB of free space.
if selects Copy || selects Quarantine; then attach apfs-large 100m "APFS"; fi
if selects Quarantine; then
  attach exfat-large 100m "ExFAT"
  attach fat32-large 100m "MS-DOS FAT32"
  attach hfs-large 100m "HFS+"
fi

# A separate process group keeps Ctrl-C from ending only part of the process tree.
set -m
RC_DISK_IMAGE_TESTS="$mounts" bash "$ROOT_DIR/scripts/test.sh" --filter "$filter" </dev/null &
test_pid=$!
set +m
deadline=$((SECONDS + TIME_LIMIT))
while kill -0 "$test_pid" 2>/dev/null; do
  if ((SECONDS >= deadline)); then
    printf 'ERROR: the tests ran longer than %s s.\n' "$TIME_LIMIT" >&2
    exit 124
  fi
  sleep 1
done
status=0
wait "$test_pid" || status=$?
test_pid=""
exit "$status"
