#!/bin/bash
# TEST ONLY. Never bundled or installed. Run only with the loopback fixture config.
set -euo pipefail
[[ $# -eq 2 ]] || { echo "Usage: $0 SOURCE_DIRECTORY OUTPUT_DIRECTORY" >&2; exit 2; }
sources=$(cd "$1" && pwd)
mkdir -p "$2"
output=$(cd "$2" && pwd)
printf '%s  %s\n' \
  4ffe82920d07cc5ab3ff06759c04471e48ff2d33927695ef29afb39094b91bf5 "$sources/proftpd-1.3.9g.tar.gz" \
  a8f84a39918ec6415ce765d9b429d313ba97b8143169c172e734b9514464f5b2 "$sources/openssl-3.5.8.tar.gz" | shasum -a 256 -c -
work=$(mktemp -d "${TMPDIR:-/tmp}/range-test-proftpd.XXXXXX")
trap 'rm -rf "$work"' EXIT
tar -xzf "$sources/proftpd-1.3.9g.tar.gz" -C "$work"
# Cache the already pinned static OpenSSL build across fixture-only recipe changes.
ssl="$output/openssl"
if [[ ! -f "$ssl/lib/libcrypto.a" ]]; then
  tar -xzf "$sources/openssl-3.5.8.tar.gz" -C "$work"
  (
    cd "$work/openssl-3.5.8"
    ./Configure darwin64-arm64-cc no-shared no-tests no-dso no-legacy --prefix="$ssl" --openssldir="$ssl/config"
    make -j4
    make install_sw
  )
fi
(
  cd "$work/proftpd-1.3.9g"
  CPPFLAGS="-I$ssl/include" LDFLAGS="-L$ssl/lib" ./configure --prefix="$output" \
    --sysconfdir="$output/config" --localstatedir="$output/var" --enable-openssl \
    --with-modules=mod_tls --disable-auth-pam --disable-ident --disable-nls --disable-ctrls --disable-cap
  make -j4
  cp proftpd "$output/"
)
echo 'Built test-only ProFTPD. Never install or expose this daemon to a network.'
