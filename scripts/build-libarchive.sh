#!/bin/bash
# Build the bundled static libarchive + liblzma without Homebrew runtime libraries.
# bzip2 links the macOS system libbz2 dynamically (-lbz2), like zlib (-lz).
set -euo pipefail

if [[ $# -ne 2 ]]; then
  echo "Usage: $0 SOURCE_DIRECTORY OUTPUT_XCFRAMEWORK" >&2
  exit 2
fi
root=$(cd "$(dirname "$0")/.." && pwd)
sources=$(cd "$1" && pwd)
mkdir -p "$(dirname "$2")"
output="$(cd "$(dirname "$2")" && pwd)/$(basename "$2")"
[[ ! -e "$output" ]] || { echo "Output already exists: $output" >&2; exit 2; }
printf '%s  %s\n' \
  f5a6539059cf5e597dbeda37bfa4874b1e8dea063c8d93bf85a2b44af90a5bd4 "$sources/libarchive-3.8.9.tar.gz" \
  0014c7886930454fe8bd4228665b51af55eeae560ea135c9c4cd33f55b2591d9 "$sources/xz-5.8.4.tar.gz" | shasum -a 256 -c -

work=$(mktemp -d "${TMPDIR:-/tmp}/range-libarchive.XXXXXX")
trap 'rm -rf "$work"' EXIT
export SDKROOT="$(xcrun --sdk macosx --show-sdk-path)"
export CC="$(xcrun -f clang)"
export MACOSX_DEPLOYMENT_TARGET=13.0
xcodebuild -version
xcrun --sdk macosx --show-sdk-version
"$CC" --version

tar -xzf "$sources/libarchive-3.8.9.tar.gz" -C "$work"
tar -xzf "$sources/xz-5.8.4.tar.gz" -C "$work"
for patch in "$root"/ThirdParty/LibArchive/patches/*.patch; do
  (cd "$work/libarchive-3.8.9" && patch -p1 < "$patch")
done
for arch in arm64 x86_64; do
  prefix="$work/$arch/install"
  mkdir -p "$work/$arch/xz" "$work/$arch/archive"
  export CFLAGS="-O2 -fPIC -arch $arch -mmacosx-version-min=13.0"
  export LDFLAGS="-arch $arch -mmacosx-version-min=13.0"
  (
    cd "$work/$arch/xz"
    "$work/xz-5.8.4/configure" --host="$arch-apple-darwin" --prefix="$prefix" \
      --disable-shared --enable-static --disable-nls --disable-doc \
      --disable-xz --disable-xzdec --disable-lzmadec --disable-lzmainfo \
      --disable-lzma-links --disable-scripts
    make -j4
    make install
  )
  (
    cd "$work/$arch/archive"
    # Disable pkg-config discovery of unrelated local libraries. Use only our
    # freshly built static liblzma and the platform zlib and libbz2 from the SDK.
    PKG_CONFIG=false CPPFLAGS="-I$prefix/include" LDFLAGS="$LDFLAGS -L$prefix/lib" \
      "$work/libarchive-3.8.9/configure" --host="$arch-apple-darwin" \
      --disable-shared --enable-static \
      --disable-bsdtar --disable-bsdcpio --disable-bsdcat --disable-bsdunzip \
      --with-bz2lib --without-libb2 --without-lz4 --without-zstd \
      --with-lzma --without-openssl --without-xml2 --without-expat --without-iconv
    grep -E '^#define HAVE_LIBLZMA 1$' config.h
    grep -E '^#define HAVE_LZMA_H 1$' config.h
    grep -E '^#define HAVE_BZLIB_H 1$' config.h
    grep -E '^#define HAVE_LIBBZ2 1$' config.h
    make -j4 libarchive.la
  )
  xcrun libtool -static -o "$work/$arch/libarchive.a" \
    "$work/$arch/archive/.libs/libarchive.a" "$prefix/lib/liblzma.a"
done
mkdir "$work/headers"
cp "$work/libarchive-3.8.9/libarchive/archive.h" "$work/libarchive-3.8.9/libarchive/archive_entry.h" "$work/headers/"
xcrun lipo -create "$work/arm64/libarchive.a" "$work/x86_64/libarchive.a" -output "$work/libarchive.a"
xcodebuild -create-xcframework -library "$work/libarchive.a" -headers "$work/headers" -output "$output"
