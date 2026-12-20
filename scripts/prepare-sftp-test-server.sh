#!/bin/bash
# Sources and build outputs are local test tools, never shipped or committed.
set -euo pipefail
root=$(cd "$(dirname "$0")/.." && pwd)
output="$root/.build/sftp-test-sshd"
recipe=$(shasum -a 256 "$root/scripts/build-sftp-test-server.sh" | cut -d ' ' -f 1)
if [[ -x "$output/sshd" && -f "$output/recipe" && $(cat "$output/recipe") == "$recipe" ]]; then
  exit 0
fi
sources=$(mktemp -d "${TMPDIR:-/tmp}/range-test-ssh-sources.XXXXXX")
trap 'rm -rf "$sources"' EXIT
curl --fail --location --silent --show-error https://cdn.openbsd.org/pub/OpenBSD/OpenSSH/portable/openssh-10.3p1.tar.gz -o "$sources/openssh-10.3p1.tar.gz"
curl --fail --location --silent --show-error https://www.openssl.org/source/openssl-3.5.8.tar.gz -o "$sources/openssl-3.5.8.tar.gz"
bash "$root/scripts/build-sftp-test-server.sh" "$sources" "$output"
printf '%s\n' "$recipe" > "$output/recipe"
