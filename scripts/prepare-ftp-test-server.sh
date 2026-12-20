#!/bin/bash
# Sources and build outputs are local test tools, never shipped or committed.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
output="$root/.build/ftp-test-proftpd"
recipe=$(shasum -a 256 "$root/scripts/build-ftp-test-server.sh" | cut -d ' ' -f 1)
if [[ -x "$output/proftpd" && -f "$output/recipe" && $(cat "$output/recipe") == "$recipe" ]]; then
  exit 0
fi
sources=$(mktemp -d "${TMPDIR:-/tmp}/range-test-ftp-sources.XXXXXX")
trap 'rm -rf "$sources"' EXIT
curl --fail --location --silent --show-error https://github.com/proftpd/proftpd/archive/refs/tags/v1.3.9g.tar.gz -o "$sources/proftpd-1.3.9g.tar.gz"
curl --fail --location --silent --show-error https://www.openssl.org/source/openssl-3.5.8.tar.gz -o "$sources/openssl-3.5.8.tar.gz"
bash "$root/scripts/build-ftp-test-server.sh" "$sources" "$output"
printf '%s\n' "$recipe" > "$output/recipe"
