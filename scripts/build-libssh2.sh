#!/bin/bash
# Rebuild the universal static SFTP library without Homebrew runtime libraries.
set -euo pipefail
[[ $# -eq 2 ]] || { echo "Usage: $0 SOURCE_DIRECTORY OUTPUT_XCFRAMEWORK" >&2; exit 2; }
sources=$(cd "$1" && pwd)
mkdir -p "$(dirname "$2")"
output="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
[[ ! -e "$output" ]] || { echo "Output already exists: $output" >&2; exit 2; }
printf '%s  %s\n' \
  d9ec76cbe34db98eec3539fe2c899d26b0c837cb3eb466a56b0f109cabf658f7 "$sources/libssh2-1.11.1.tar.gz" \
  a8f84a39918ec6415ce765d9b429d313ba97b8143169c172e734b9514464f5b2 "$sources/openssl-3.5.8.tar.gz" | shasum -a 256 -c -
work=$(mktemp -d "${TMPDIR:-/tmp}/range-libssh2.XXXXXX")
trap 'rm -rf "$work"' EXIT
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export CC="$(xcrun -f clang)"
export MACOSX_DEPLOYMENT_TARGET=26.0
xcodebuild -version
xcrun --sdk macosx --show-sdk-version
"$CC" --version
for arch in arm64 x86_64; do
  mkdir "$work/$arch"
  tar -xzf "$sources/openssl-3.5.8.tar.gz" -C "$work/$arch"
  tar -xzf "$sources/libssh2-1.11.1.tar.gz" -C "$work/$arch"
  prefix="$work/$arch/install"
  export CFLAGS="-O2 -fPIC -arch $arch -mmacosx-version-min=26.0"
  export LDFLAGS="-arch $arch -mmacosx-version-min=26.0"
  (
    cd "$work/$arch/openssl-3.5.8"
    ./Configure "darwin64-$arch-cc" no-shared no-tests no-dso no-legacy \
      --prefix="$prefix" --openssldir="$prefix/ssl" -mmacosx-version-min=26.0
    make -j4
    make install_sw
  )
  (
    cd "$work/$arch/libssh2-1.11.1"
    PKG_CONFIG=false CPPFLAGS="-I$prefix/include" LDFLAGS="$LDFLAGS -L$prefix/lib" \
      ./configure --host="$arch-apple-darwin" --prefix="$prefix" \
        --disable-shared --enable-static --with-crypto=openssl \
        --without-libz --disable-examples-build
    make -j4
    xcrun libtool -static -o "$work/$arch/libssh2-openssl.a" \
      src/.libs/libssh2.a "$prefix/lib/libssl.a" "$prefix/lib/libcrypto.a"
  )
  if ! xcrun nm -gU "$work/$arch/libssh2-openssl.a" | awk '$NF == "__libssh2_pub_priv_keyfilememory" { found = 1 } END { exit !found }'; then
    echo "Error: libssh2 1.11.1 private key decoder _libssh2_pub_priv_keyfilememory is missing from the $arch library" >&2
    exit 1
  fi
done
mkdir "$work/headers"
cp "$work/arm64/libssh2-1.11.1/include/"*.h "$work/headers/"
xcrun lipo -create "$work/arm64/libssh2-openssl.a" "$work/x86_64/libssh2-openssl.a" -output "$work/libssh2-openssl.a"
xcodebuild -create-xcframework -library "$work/libssh2-openssl.a" -headers "$work/headers" -output "$output"
