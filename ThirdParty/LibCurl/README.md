# Bundled libcurl

The macOS arm64 target links the static `CurlLib.xcframework` slice. It combines
libcurl 8.22.0 and OpenSSL 3.5.8; libcurl is built with FTP and explicit FTPS,
OpenSSL TLS, and Apple SecTrust. The application does not use `/usr/bin/curl`
or a system libcurl fallback. The C bridge relies on libcurl's easy API,
`CURLOPT_USE_SSL`, `CURLOPT_FTPSSLAUTH`, `CURLOPT_PROTOCOLS_STR`, and
and production certificate verification uses the Apple trust store.

Fetch the official source archives with `bash scripts/fetch-third-party-sources.sh /tmp/range-sources`. The script verifies these pinned SHA-256 values:

| Component | Version | SHA-256 |
|---|---|---|
| curl | 8.22.0 | `f7ef3ae8a22e521f289803fe93543eb64c329b58aa73a9e224dfd915a2a5f4f7` |
| OpenSSL | 3.5.8 | `a8f84a39918ec6415ce765d9b429d313ba97b8143169c172e734b9514464f5b2` |

Both were built for `arm64-apple-macos` with the repository's macOS SDK and
deployment target. OpenSSL was configured static with `no-shared no-tests
no-dso no-legacy`; curl was configured static with OpenSSL and Apple SecTrust,
and with FTP enabled. The resulting static archive contains curl and OpenSSL
objects. The XCFramework exposes the curl headers required by the bridge.

License and notice files are `COPYING.curl` and `LICENSE.openssl.txt`. curl is
MIT/X-inspired; OpenSSL 3.5.8 is Apache-2.0. The shipped binary combines these
two components only; build tools and source archives are not runtime
dependencies.

## Build recipe

On Apple Silicon with Xcode command-line tools, from the repository root, use a
fresh temporary directory. The result is a separate XCFramework; normal builds
use the checked-in artifact. Different toolchains may produce different bytes.

```sh
bash scripts/fetch-third-party-sources.sh /tmp/range-sources
mkdir -p /tmp/range-curl-build
cd /tmp/range-curl-build
tar -xzf /tmp/range-sources/openssl-3.5.8.tar.gz
tar -xJf /tmp/range-sources/curl-8.22.0.tar.xz
PREFIX="$(pwd)/install"
cd openssl-3.5.8
./Configure darwin64-arm64-cc no-shared no-tests no-dso no-legacy --prefix="$PREFIX" --openssldir="$PREFIX/ssl" -mmacosx-version-min=26.0
make -j4
make install_sw
cd ../curl-8.22.0
CFLAGS="-O2 -arch arm64 -mmacosx-version-min=26.0" CPPFLAGS="-I$PREFIX/include" LDFLAGS="-L$PREFIX/lib -arch arm64 -mmacosx-version-min=26.0" ./configure --prefix="$PREFIX" --disable-shared --enable-static --with-openssl="$PREFIX" --with-apple-sectrust --enable-ftp
make -j4
mkdir -p "$PREFIX/curl-headers"
cp -R include/curl "$PREFIX/curl-headers/"
libtool -static -o "$PREFIX/libCurlCombined.a" lib/.libs/libcurl.a "$PREFIX/lib/libssl.a" "$PREFIX/lib/libcrypto.a"
xcodebuild -create-xcframework -library "$PREFIX/libCurlCombined.a" -headers "$PREFIX/curl-headers" -output /tmp/CurlLib.xcframework
```
