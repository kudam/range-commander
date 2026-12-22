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

## Security patches

The build script verifies every patch against `patches/SHA256SUMS`, rejects
unlisted files with the `.patch` suffix and applies the series in order without
fuzz to a fresh source tree for each architecture.

Patch 0008 transfers ownership of queued KEXINIT before recursive rekeying.
Clearing the payload on return from EAGAIN as upstream does could discard a
partial packet already allocated by the nested read. Local patch 0028 rejects
AES-GCM lengths below one block before calculating the remaining decrypt
length. The cipher checks in 0001 alone run too late for a fragmented packet.

| File | Upstream commit | Advisory or issue | Purpose |
| --- | --- | --- | --- |
| [`0001-a2ed82d4-gcm-bounds.patch`](patches/0001-a2ed82d4-gcm-bounds.patch) | [`a2ed82d4`](https://github.com/libssh2/libssh2/commit/a2ed82d40964bbc0d64cd717aa0a5a892117d2e6) | GHSA-c4f7-cvfc-33j7 | Prevent out-of-bounds AES-GCM access |
| [`0002-5e477614-open.patch`](patches/0002-5e477614-open.patch) | [`5e477614`](https://github.com/libssh2/libssh2/commit/5e4776146552d898b9c0e1b313cd093fa8dc92d0) | GHSA-px3w-7g75-hg7w | Avoid a dangling SFTP open response |
| [`0003-b9254798-mkdir.patch`](patches/0003-b9254798-mkdir.patch) | [`b9254798`](https://github.com/libssh2/libssh2/commit/b9254798b6437af5dd43180c6d3b3db555f03f6e) | #2706 | Prevent double free on failed mkdir write |
| [`0004-22bba2ef-pseudo-kex.patch`](patches/0004-22bba2ef-pseudo-kex.patch) | [`22bba2ef`](https://github.com/libssh2/libssh2/commit/22bba2ef5b0e189ad16db4c4e7da4a7c55683465) | GHSA-92x4-f995-pjxq | Reject pseudo-methods during negotiation |
| [`0005-631e2f82-kex-callback.patch`](patches/0005-631e2f82-kex-callback.patch) | [`631e2f82`](https://github.com/libssh2/libssh2/commit/631e2f82a32ef016299ebb1af66efeae0161f68e) | — | Prevent a NULL key exchange call |
| [`0006-b671ac9b-signature-list.patch`](patches/0006-b671ac9b-signature-list.patch) | [`b671ac9b`](https://github.com/libssh2/libssh2/commit/b671ac9bdd7fa4dc321c9c07d553bdea68bed727) | — | Bound repeated signature names by the server list |
| [`0007-358d51bc-payload-free.patch`](patches/0007-358d51bc-payload-free.patch) | [`358d51bc`](https://github.com/libssh2/libssh2/commit/358d51bccfa54de81fa3fd84f730ef7b82abc4d8) | — | Avoid stale pointers after transport errors |
| [`0008-823a2286-payload-owner.patch`](patches/0008-823a2286-payload-owner.patch) | [`823a2286`](https://github.com/libssh2/libssh2/commit/823a2286404611b4cc58729e6fed04626af932ed) | — | Prevent leaks and double frees during teardown |
| [`0009-bf7fa4c1-extended-data.patch`](patches/0009-bf7fa4c1-extended-data.patch) | [`bf7fa4c1`](https://github.com/libssh2/libssh2/commit/bf7fa4c19f90e3b00b1ce5386925c57013197f9d) | — | Keep ignored data valid across window adjustment retries |
| [`0010-ce2a7b80-service-accept.patch`](patches/0010-ce2a7b80-service-accept.patch) | [`ce2a7b80`](https://github.com/libssh2/libssh2/commit/ce2a7b80c405362f9ea540dca21aba80eec5a910) | — | Prevent truncated service name reads |
| [`0011-9ffbe62b-channel-failure.patch`](patches/0011-9ffbe62b-channel-failure.patch) | [`9ffbe62b`](https://github.com/libssh2/libssh2/commit/9ffbe62b021072a7dde481f751120f400a6ad65b) | — | Prevent truncated channel failure reads |
| [`0012-b5c37a91-channel-size.patch`](patches/0012-b5c37a91-channel-size.patch) | [`b5c37a91`](https://github.com/libssh2/libssh2/commit/b5c37a910d774065155458abcd6d2d89cc21a661) | GHSA-4q73-hh48-fmr8 | Reject zero packet sizes on all four channel paths |
| [`0013-15621fa9-flush-refund.patch`](patches/0013-15621fa9-flush-refund.patch) | [`15621fa9`](https://github.com/libssh2/libssh2/commit/15621fa9cc4ab4430ec8df69b0a534c0aacba9e7) | — | Prevent DATA refund underflow |
| [`0014-7be4b001-flush-retry.patch`](patches/0014-7be4b001-flush-retry.patch) | [`7be4b001`](https://github.com/libssh2/libssh2/commit/7be4b001369103516f869de7a684129ddc1da9a8) | GHSA-qjch-p85v-2w2r | Avoid double window adjustment after EAGAIN |
| [`0015-9438f90a-sftp-eof.patch`](patches/0015-9438f90a-sftp-eof.patch) | [`9438f90a`](https://github.com/libssh2/libssh2/commit/9438f90ae03f52d54297f15ef23b05ebb7c5f598) | GHSA-2q3j-q544-xxp7 | Stop reads on premature channel EOF |
| [`0016-e3379a5c-readdir.patch`](patches/0016-e3379a5c-readdir.patch) | [`e3379a5c`](https://github.com/libssh2/libssh2/commit/e3379a5c973665f58c7752d8b9535e89514d7a1b) | — | Cap directory responses at 16 MiB and prevent window overflow |
| [`0017-dd154670-fstat.patch`](patches/0017-dd154670-fstat.patch) | [`dd154670`](https://github.com/libssh2/libssh2/commit/dd1546700d0ed8ff7138bc1ccc288286fb3ab2b4) | — | Clear missing attributes on STATUS OK |
| [`0018-fe907ca4-extension-count.patch`](patches/0018-fe907ca4-extension-count.patch) | [`fe907ca4`](https://github.com/libssh2/libssh2/commit/fe907ca47a8a00ae4698a70f08eb0bda2e5a0aba) | — | Bound extension processing |
| [`0019-17626857-extension-strings.patch`](patches/0019-17626857-extension-strings.patch) | [`17626857`](https://github.com/libssh2/libssh2/commit/17626857d20b3c9a1addfa45979dadcee1cd84a4) | — | Stop parsing truncated extensions |
| [`0020-441ca6df-empty-payload.patch`](patches/0020-441ca6df-empty-payload.patch) | [`441ca6df`](https://github.com/libssh2/libssh2/commit/441ca6df7c8f1816c7ea477348c45645f1cc4102) | — | Reject packets without a message type |
| [`0021-31ec5a8b-agent-length.patch`](patches/0021-31ec5a8b-agent-length.patch) | [`31ec5a8b`](https://github.com/libssh2/libssh2/commit/31ec5a8b55cc90efb0bd1bb2be621e416f1444ef) | — | Use the actual agent failure message length |
| [`0022-b2816ba7-rsa-sign.patch`](patches/0022-b2816ba7-rsa-sign.patch) | [`b2816ba7`](https://github.com/libssh2/libssh2/commit/b2816ba7f486f4ab52e4adbce58540e4728f46da) | — | Reject unwritten RSA signatures |
| [`0023-2fb5803c-key-free.patch`](patches/0023-2fb5803c-key-free.patch) | [`2fb5803c`](https://github.com/libssh2/libssh2/commit/2fb5803ce1fadf03065da7d260fae6e1826f1acd) | — | Prevent double free on key parsing errors |
| [`0024-8cad398b-base64.patch`](patches/0024-8cad398b-base64.patch) | [`8cad398b`](https://github.com/libssh2/libssh2/commit/8cad398b0fefbaa16cc950e2e248fd07c7d66ddc) | — | Prevent malformed base64 buffer overflow |
| [`0025-0fcb6625-key-terminator.patch`](patches/0025-0fcb6625-key-terminator.patch) | [`0fcb6625`](https://github.com/libssh2/libssh2/commit/0fcb66251b6022f4b800d94c77242217a628aa92) | — | Terminate decrypted OpenSSH key data |
| [`0026-590cdfe7-signal-length.patch`](patches/0026-590cdfe7-signal-length.patch) | [`590cdfe7`](https://github.com/libssh2/libssh2/commit/590cdfe79519441ebfb3472289600ebd0e632977) | — | Validate signal bounds before allocating |
| [`0027-0a17ea04-signal-replace.patch`](patches/0027-0a17ea04-signal-replace.patch) | [`0a17ea04`](https://github.com/libssh2/libssh2/commit/0a17ea04dcc2b10b6817ae19d690e15f66c83624) | GHSA-53q9-wmqr-fh7c | Release previous exit signals |
| [`0028-local-gcm-minimum-packet-length.patch`](patches/0028-local-gcm-minimum-packet-length.patch) | Local | — | Prevent negative decrypt lengths on a partial first GCM block |

### Upstream fixes that are not included

The upstream log from the 1.11.1 tag to `42e3e67e` (2026-12-21) was checked for
fixes in the code the app uses. These do not apply to this build:

| Upstream | Why it does not apply |
| --- | --- |
| `42e33d81` (GHSA-6c79-444r-wx26), `70864b47` (GHSA-949f-w9qj-9q6h), `18c3a345`, `39f14b87`, `3e14d67d` | Encrypt-then-MAC and separate MACs: the bridge offers only AES-GCM |
| `15257c08` (GHSA-x4g5-mgfc-cxvv), `97acf3df`, `2877fa64`, `12a8bda8`, `020f6332` (GHSA-8hw3-rc4g-4gch) | ChaCha20-Poly1305 is not offered |
| `fcf83078`, `d0ca946d`, `7f28c290` (GHSA-m9rg-h9jv-9gvh), `1ac1ff44`, `926203ef`, `d837d563`, the `kex.c` part of `fe907ca4` | Finite-field Diffie-Hellman is not offered; the ML-KEM fixes concern code newer than 1.11.1 |
| `5a3462b1`, `d8ae40ba`, `d48eaede` | Need different ciphers per direction or zlib; both directions use AES-GCM and zlib is not built |
| `3bf32257` (GHSA-6wx3-wj58-jhw3) | The app sets no custom banner |
| `5d27ee28` (GHSA-vc97-vgww-qggv) | The bridge refuses more than 1024 bcrypt rounds before any key decoder runs |
| `4884fc61` (GHSA-p2v4-ghw2-mvq3, GHSA-v6rf-jr7x-9hhp) | SCP is not used |
| `b4e6761d` (GHSA-qwvp-xm4w-32m7), `a13bb6c7` (GHSA-w6g9-cpfp-22gc) | The publickey subsystem is not used |
| `44cd1c28` (GHSA-vcj4-mjh7-vqrr) | The known-hosts API is not used; the app compares host keys itself |
| `ce631aaf`, `59329f34` (GHSA-p6p8-66vc-3f24), `75b472cf` | Keyboard-interactive login is not used |
| `f66dfc4a`, `ff501d63` | X11 forwarding and listeners are not used |
| `2dae3024`, `4ed26f57`, `6125bfe5` | SFTP symlink and readlink calls are not used |
| `9136cc76`, `a6e07bc5`, `15ae3030`, `1a45da5a`, `db180247` | Agent code for other platforms, 32-bit builds or `libssh2_agent_sign`; the bridge does the agent I/O and caps replies |
| `00b17231`, `a173bd93`, `5efc68df`, `41d8bb69`, `6c8a243a`, `209522cb`, `ba116d0e` | Key files, the legacy PEM reader and separate public keys: the app passes only private keys from memory, read by OpenSSL or the OpenSSH decoder |
| `8e8e3fc6`, `262c97f7` | The bridge checks the frame of an OpenSSH key first; `0025` terminates the decrypted part |
| `c097c681`, `ff50682c`, `256d04b6`, `66d73ffe`, `338f4e50` | Overflows of sizes that come from the app, on 32-bit systems |
| `83072b0e` | Debug output is not compiled in |
| `0d275121`, `49837fd7`, `7dd4493b`, `34b45a08`, `815aaf82`, `87a0fb35`, `cdbda3cd`, `d69ee04e`, `1d98e9be`, `40b1d803` | Leaks on failure paths that end the operation or connection, or of a fixed small size; no advisory |
| `9e26c685`, `51b35d1b`, `698ff902`, `49d44ac8`, `826fdb28` | Out-of-memory checks and wiping of secrets: hardening, not a fixed vulnerability |

WinCNG, mbedTLS, libgcrypt, wolfSSL, OS/400 and FIDO key changes concern code
that is not built or not used. Remaining fixes change only error codes or
behaviour.

`SFTPMalformedPacketTests` sends a too short AES-GCM packet (0001, 0028) and a
pseudo key exchange method (0004, 0005) from a disposable server on 127.0.0.1.
The unpatched library ends the test process in both cases.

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

Built with Xcode 27.3 (27C47), Apple Clang 21.0.0 (clang-2100.5.3.3), macOS SDK 27.3.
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
