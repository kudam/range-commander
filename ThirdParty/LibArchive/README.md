# Vendored libarchive

Range Commander bundles upstream libarchive 3.8.9 and liblzma from XZ Utils
5.8.4 in one universal static macOS XCFramework. The C bridge supports
content-detected reading, extraction and ZIP/TAR/TAR.GZ/TAR.XZ/7z writing. LZMA and
LZMA2 7z and TAR.XZ reading and writing use this same bridge, without a subprocess or
system liblzma fallback. bzip2 (TAR.BZ2 and bzip2 7z) uses the
macOS system `libbz2`, linked dynamically and not bundled, like zlib.
Optional libb2, lz4 and zstd remain disabled.

The content-detected reader registers only filters decoded inside the
process: gzip, bzip2, compress (.Z), xz, lzma, lzip, uu and RPM, each gated on
libarchive reporting its codec library (`archive_zlib_version()`,
`archive_bzlib_version()`, `archive_liblzma_version()`) and on an
`ARCHIVE_OK` registration. `archive_read_support_filter_all` is not used, so
upstream's external-program fallbacks (`bzip2 -d`, `zstd -d`, `lz4 -d`,
`lzop -d`, `lrzip -d`, `grzip -d`, found through PATH) are never registered.
The bridge recognises zstd, lz4, lzop, lrzip and grzip signatures itself and
reports them as unsupported compression instead of an invalid archive. The
extension-based readers register only TAR (plain TAR also gzip, only to detect
a mismatched extension; TAR.GZ inflates with zlib itself) or only ZIP, and the
TAR.GZ writer refuses to fall back to an external gzip.

- Upstream: https://github.com/libarchive/libarchive
- Official source: https://libarchive.org/downloads/libarchive-3.8.9.tar.gz
- SHA-256: `f5a6539059cf5e597dbeda37bfa4874b1e8dea063c8d93bf85a2b44af90a5bd4`
- License: BSD 2-Clause; see `COPYING` and upstream per-file notices.
- liblzma source, signature verification and license: [../XZ/README.md](../XZ/README.md).

## Build

From the repository root on macOS with Xcode command-line tools:

```sh
bash scripts/fetch-third-party-sources.sh /tmp/range-sources
bash scripts/build-libarchive.sh /tmp/range-sources /tmp/LibArchive.xcframework
```

Use a new output path. The build script verifies both pinned source hashes,
applies the patches below, builds each architecture separately, combines
libarchive and liblzma with Apple's static libtool, then creates a universal
`arm64`/`x86_64` library using lipo and `xcodebuild -create-xcframework`.
Headers expose only libarchive. No manifest is needed by consumers; the
bridge target links the platform zlib and libbz2 (`-lz -lbz2` in
`Package.swift`), which also reaches the Xcode app through the local package
product. This matches the existing libcurl/OpenSSL combined-static-library
packaging.

Both components use `-O2 -fPIC -mmacosx-version-min=13.0` and the selected
macOS SDK. libarchive is configured static with zlib, bzip2 (SDK `bzlib.h`
and `libbz2.tbd`) and LZMA enabled; the script checks `HAVE_LIBLZMA`,
`HAVE_LZMA_H`, `HAVE_BZLIB_H` and `HAVE_LIBBZ2` in `config.h`.
bsdtar/bsdcpio/bsdcat/bsdunzip, libb2, lz4, zstd, OpenSSL, XML, expat,
and iconv are disabled. pkg-config discovery is disabled to avoid linking
unrelated local libraries. XZ builds only static liblzma, with its tools,
scripts, documentation and NLS disabled. libarchive's own `configure.ac`
provides the `--with-lzma` consumer integration used here.

The checked-in artifact was built with Xcode 27.2 (27B52), Apple clang
21.0.0 (clang-2100.4.1.1) and macOS SDK 27.2. Different toolchains may produce different bytes.
Normal SwiftPM and Xcode builds use the packaged artifact and need no source
download. Source archives and build products outside the XCFramework stay
out of Git.

## Local patches and safety

- `0001-preserve-tar-utf8-path-bytes.patch` retains exact UTF-8 TAR path bytes
  for V7/ustar, GNU long names and PAX records. It rejects empty, malformed
  UTF-8 and embedded-NUL paths; metadata conversion remains unchanged.
- `0002-bound-lzma-decoder-memory.patch` caps LZMA decoder memory at 256 MiB
  for 7z, XZ/LZMA/lzip filters and ZIP LZMA/XZ. In 7z the raw decoder's memory
  requirement is checked before allocating its dictionary. Upstream's modern
  LZMA decoder otherwise has no memory cap. This is a decoder budget, separate
  from the existing 64 GiB input/expanded-content limits; ordinary default
  dictionaries fit. Archives requiring more memory are rejected.

All reads still pass through the existing no-follow descriptors, bounded
input/output, 64 KiB streaming buffers and cancellation callbacks. Existing
expansion confirmation, path/entry limits, destination identity, disk reserve,
staging, rollback and Undo policies apply to LZMA too. Integration tests create
LZMA/LZMA2 7z and TAR.XZ with macOS tar, compare extraction with original bytes
and an independent system-tar extraction, and exercise cancellation, low disk
space, entry limits and oversized decoder dictionaries. Stored 7z, ZIP, TAR,
TAR.GZ and RAR remain covered by the archive tests. bzip2 7z and TAR.BZ2
are browsed, previewed and extracted with matching bytes. With fake
`bzip2`, `zstd`, `lz4`, `lzop`, `lrzip`, `grzip` and other programs first in
PATH, the tests verify that no reader starts a child process and that zstd,
lz4, lzop, lrzip and grzip report unsupported compression in the panel, F3
and extraction, distinct from corrupt input.

The static library still contains upstream's program-fallback objects, but
nothing in the bridge references them, so they are not linked. To repeat the
check after a build, from the repository root:

```sh
nm -m .build/debug/RangeCommander | grep -E 'BZ2_bzDecompress'
nm .build/debug/RangeCommander | grep -E '__archive_read_program|__archive_create_child|filter_program' || echo 'no spawn path linked'
```
