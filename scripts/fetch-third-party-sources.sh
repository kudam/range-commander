#!/bin/bash
set -euo pipefail

if [[ $# -ne 1 ]]; then
  echo "Usage: $0 OUTPUT_DIRECTORY" >&2
  exit 2
fi
mkdir -p "$1"
output=$(cd "$1" && pwd)
tmp=$(mktemp -d "${TMPDIR:-/tmp}/range-sources.XXXXXX")
trap 'rm -rf "$tmp"' EXIT
fetch() {
  local name=$1 url=$2 digest=$3
  curl --fail --location --silent --show-error "$url" -o "$tmp/$name"
  printf '%s  %s\n' "$digest" "$tmp/$name" | shasum -a 256 -c -
  mv "$tmp/$name" "$output/$name"
}
fetch libarchive-3.8.9.tar.gz https://libarchive.org/downloads/libarchive-3.8.9.tar.gz f5a6539059cf5e597dbeda37bfa4874b1e8dea063c8d93bf85a2b44af90a5bd4
fetch xz-5.8.4.tar.gz https://github.com/tukaani-project/xz/releases/download/v5.8.4/xz-5.8.4.tar.gz 0014c7886930454fe8bd4228665b51af55eeae560ea135c9c4cd33f55b2591d9
fetch curl-8.22.0.tar.xz https://curl.se/download/curl-8.22.0.tar.xz f7ef3ae8a22e521f289803fe93543eb64c329b58aa73a9e224dfd915a2a5f4f7
fetch openssl-3.5.8.tar.gz https://www.openssl.org/source/openssl-3.5.8.tar.gz a8f84a39918ec6415ce765d9b429d313ba97b8143169c172e734b9514464f5b2
fetch libssh2-1.11.1.tar.gz https://libssh2.org/download/libssh2-1.11.1.tar.gz d9ec76cbe34db98eec3539fe2c899d26b0c837cb3eb466a56b0f109cabf658f7
fetch vectorscan-5.4.13.tar.gz https://github.com/VectorCamp/vectorscan/archive/refs/tags/vectorscan/5.4.13.tar.gz 11bfcd2dde32d8a08d1a2eebb09294b12a3fa2be140078f8091b751fa1fabd89
