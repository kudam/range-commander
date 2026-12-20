#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
usage() {
  printf 'Usage: %s [--all|--filter SWIFT_TEST_REGEX]\n' "$0" >&2
  exit 2
}

mode="all"
filter=""
case "$#" in
  0) ;;
  1) [[ "$1" == "--all" ]] || usage ;;
  2)
    [[ "$1" == "--filter" && -n "$2" ]] || usage
    mode="filter"
    filter="$2"
    ;;
  *) usage ;;
esac

journal_dir="$(mktemp -d "${TMPDIR:-/tmp}/range-commander-test-journals.XXXXXXXX")"
trap 'rm -rf -- "$journal_dir"' EXIT
export RC_FOLDER_MIRROR_JOURNAL_DIRECTORY="$journal_dir"

cd "$ROOT_DIR"
# Several classes use the disposable FTP and SFTP servers. Preparation
# only compares a hash when the cached server is current.
bash "$ROOT_DIR/scripts/prepare-sftp-test-server.sh"
export RC_SFTP_TEST_SSHD="$ROOT_DIR/.build/sftp-test-sshd/sshd"
bash "$ROOT_DIR/scripts/prepare-ftp-test-server.sh"
export RC_FTP_TEST_PROFTPD="$ROOT_DIR/.build/ftp-test-proftpd/proftpd"
if [[ "$mode" == "filter" ]]; then
  printf 'SwiftPM tests matching: %s\n' "$filter"
  swift test --filter "$filter"
else
  printf 'Complete SwiftPM test suite. Network scenarios may need local fixtures.\n'
  swift test
fi
