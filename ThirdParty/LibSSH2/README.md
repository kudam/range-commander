# Bundled libssh2 1.11.1

SFTP uses libssh2 directly. The owner's decision of 2026-11-15 supersedes the
libcurl pilot: direct libssh2 provides exclusive create and private keys from
memory. The existing libcurl artifact and FTP/FTPS backend are unchanged.

## Verified official source

- Release: **1.11.1**, published 2024-10-16; stable release checked on
  2026-11-14 at https://libssh2.org/ and the official GitHub release page.
- Source: https://libssh2.org/download/libssh2-1.11.1.tar.gz
- SHA-256: `d9ec76cbe34db98eec3539fe2c899d26b0c837cb3eb466a56b0f109cabf658f7`
- Detached signature: https://libssh2.org/download/libssh2-1.11.1.tar.gz.asc
- Signing key: Daniel Stenberg, fingerprint
  `27ED EAF2 2F3A BCEB 50DB 9A12 5CC9 08FD B71E 12C2`.
- Official public key: https://daniel.haxx.se/mykey.asc

The archive signature was verified in an isolated GnuPG keyring against that
full fingerprint (GOODSIG and VALIDSIG). The key came from the author's
HTTPS site; no web-of-trust certification is claimed. Fetch and build scripts
both enforce the archive SHA-256. Sources and source archives stay outside Git.

## Build

```sh
bash scripts/fetch-third-party-sources.sh /tmp/range-sources
bash scripts/build-libssh2.sh /tmp/range-sources /tmp/LibSSH2.xcframework
```

The output must not already exist. The script separately builds arm64 and
x86_64, statically against the same pinned **OpenSSL 3.5.8** used by libcurl
(SHA-256 `a8f84a39918ec6415ce765d9b429d313ba97b8143169c172e734b9514464f5b2`).
OpenSSL uses `no-shared no-tests no-dso no-legacy`; libssh2 uses the OpenSSL
backend, no zlib, no examples, and disabled pkg-config discovery. Apple's
libtool combines the static archives, lipo makes the universal library, and
xcodebuild packages it with public libssh2 headers. CFLAGS are
`-O2 -fPIC -arch ARCH -mmacosx-version-min=26.0`. The deployment target stays
26.0, matching the app and existing libcurl/OpenSSL build. No subprocess,
additional entitlement or runtime Homebrew library is required by the app.
The build checks each architecture for the private key decoder and fails if it
is missing; its ABI and behavior must still be reviewed when upgrading libssh2.

Built with Xcode 27.2 (27B52), Apple Clang 21.0.0, macOS SDK 27.2.
The BSD license and included bcrypt/Blowfish notices are retained in
`COPYING`, `NOTICE.bcrypt`, and the application's `ThirdPartyNotices.md`.
OpenSSL's Apache-2.0 license remains in `../LibCurl/LICENSE.openssl.txt`.

## Adapter constraints

The C bridge serializes nonblocking libssh2 operations off the main thread,
uses monotonic deadlines and cancellation, and rejects untrusted host keys
before authentication. Existing OpenSSH wire blobs and SHA-256 fingerprints
remain unchanged; pinned host-key algorithms are selected before handshake.
Transport algorithms retain the previous ECDH/Curve25519 and AES-GCM floor.

Private-key authentication uses `libssh2_userauth_publickey_frommemory`.
Profile import also calls the pinned library's internal
`_libssh2_pub_priv_keyfilememory` decoder because 1.11.1 has no public standalone
validation API. This single version-specific bridge must be checked on an
upgrade. It retains the app's existing RSA and Ed25519 key types, including
bcrypt/AES-encrypted OpenSSH keys; it deliberately does not enable new key
types. ECDSA private keys, DSA, FIDO/security-key keys, certificates and agents
were not supported by the previous app parser and remain unsupported here.
Host keys support Ed25519, ECDSA nistp256/384/521, and RSA.
