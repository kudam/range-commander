# Bundled Vectorscan

Range Commander uses Vectorscan 5.4.13 for byte-oriented, streaming content
regex searches. This is an arm64-only static XCFramework linked through the
small C API in `Sources/VectorscanBridge`. The app does not bundle or load
PCRE, Ragel, Colm, Boost, or test-framework runtimes. The optional PCRE
integration and Vectorscan tests/tools/examples/benchmarks/documentation were
disabled for this build.

## Source and licenses

- Upstream: https://github.com/VectorCamp/vectorscan
- Release tag: `vectorscan/5.4.13`
- Full source revision: `acd7363aadea43da9c5246542d9969db843dd132`
- Official tag archive SHA-256: `11bfcd2dde32d8a08d1a2eebb09294b12a3fa2be140078f8091b751fa1fabd89`
- License: BSD-3-Clause; Vectorscan's full license and bundled notices are in
  `LICENSE` and are reproduced in the app's `ThirdPartyNotices.md` resource.

The archive is the official GitHub tag source archive. Build tools were used
only under `/private/tmp` and are not app dependencies: CMake 4.4.3 (official
macOS universal archive SHA-256
`0c5d65251c14cc884bfa16bdbed3c263ce5bffe2e21c0d0d00962cb0610464fa`),
Boost 1.88.0 headers (official archive SHA-256
`3621533e820dcab1e8012afd583c0c73cf0f77694952b81352bf38c1488f9cb4`), and
Colm Suite 2026.08 / Ragel 7.1.0, MIT-licensed (full source revision
`0164c85d326c9f2898c343c3d8b1946268d700ed`, source archive SHA-256
`bb2291f621e0d089bf19704182faea282349fdd29d8a7782c4508d0af2c3e28a`). The
Boost license is included in Vectorscan's notices; neither Boost headers nor
Colm/Ragel are shipped as runtime code.

## Build

The checked-in artifact was built on arm64 with Xcode 27.0 (build 27A266a),
Apple Clang 21.0.0, the macOS 27.0 SDK, and macOS 26.0 as the deployment
target. It is a static archive wrapped in an arm64-only macOS XCFramework. The
archive is approximately 10 MiB; it has no non-system dynamic dependencies.
The bridge links Apple's `libc++`.

Fetch and unpack the source first (the tag archive unpacks to a directory named
`vectorscan-vectorscan-5.4.13`). Install the build-only prerequisites listed
above, including Boost headers at `src/include/boost` and Ragel on `PATH`.

```sh
bash scripts/fetch-third-party-sources.sh /tmp/range-sources
mkdir -p /tmp/range-vectorscan-build
tar -xzf /tmp/range-sources/vectorscan-5.4.13.tar.gz -C /tmp/range-vectorscan-build
cd /tmp/range-vectorscan-build/vectorscan-vectorscan-5.4.13
```

Equivalent Vectorscan configure/build settings:

```sh
cmake -S . -B build-arm64 \
  -DCMAKE_BUILD_TYPE=MinSizeRel \
  -DCMAKE_OSX_ARCHITECTURES=arm64 \
  -DCMAKE_OSX_DEPLOYMENT_TARGET=26.0 \
  -DCMAKE_C_FLAGS='-arch arm64 -mmacosx-version-min=26.0' \
  -DCMAKE_CXX_FLAGS='-arch arm64 -mmacosx-version-min=26.0' \
  -DBUILD_STATIC_LIBS=ON \
  -DBUILD_SHARED_LIBS=OFF \
  -DBUILD_UNIT=OFF \
  -DBUILD_TOOLS=OFF \
  -DBUILD_EXAMPLES=OFF \
  -DBUILD_BENCHMARKS=OFF \
  -DBUILD_DOC=OFF
cmake --build build-arm64 --parallel
cmake --install build-arm64 --prefix install-arm64
xcodebuild -create-xcframework \
  -library install-arm64/lib/libhs.a \
  -headers install-arm64/include \
  -output Vectorscan.xcframework
```

The build used Boost 1.88.0 headers from `src/include/boost` and Ragel 7.1.0
from the Colm Suite install directory on `PATH`. Optional PCRE 8.41 was absent,
so Chimera was not built. Xcode and the active SDK may change the resulting
archive bytes; the pinned source and settings, rather than byte-identical
output, are the reproducibility record.

## Search behavior and limits

Each file or supported archive member gets its own stateful Vectorscan stream;
the app feeds at most 64 KiB at a time and checks cancellation between blocks.
No content is extracted to disk or loaded in full into memory. The existing
100,000-entry and 4 GiB per-search read budgets remain in force. Matching and
offsets are byte-based; expressions are UTF-8 pattern bytes, files are not
Unicode-decoded or normalized, and caseless mode folds ASCII only. Vectorscan
supports a PCRE-like subset, not all Foundation regex syntax: unsupported
expressions fail with the compiler's diagnostic instead of falling back to
literal search. Binary files can be searched; an excerpt is shown when the
matched bytes can be rendered safely as UTF-8.
