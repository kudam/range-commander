# Bundled liblzma (XZ Utils 5.8.4)

Only static liblzma is included, inside `../LibArchive/LibArchive.xcframework`.
No XZ executable, scripts, gettext library or other runtime dependency ships.
liblzma uses BSD Zero Clause (0BSD), permits commercial use and has no
third-party runtime dependencies beyond platform C/pthread facilities.
Complete upstream licensing summary and license: `COPYING`, `COPYING.0BSD`.
The app's bundled `ThirdPartyNotices.md` reproduces the 0BSD license.

## Pinned official source

- Stable release: **5.8.4**, published 2026-09-09; verified as current on
  2026-11-14 at https://tukaani.org/xz/ and
  https://github.com/tukaani-project/xz/releases/tag/v5.8.4.
- Source: https://github.com/tukaani-project/xz/releases/download/v5.8.4/xz-5.8.4.tar.gz
- SHA-256: `0014c7886930454fe8bd4228665b51af55eeae560ea135c9c4cd33f55b2591d9`
- Detached signature: same URL with `.sig` appended.
- Signing key: Lasse Collin, fingerprint
  `3690 C240 CE51 B467 0D30 AD1C 38EE 757D 6918 4620`.
- Official public key: https://tukaani.org/misc/lasse_collin_pubkey.txt.

The source tarball's detached signature was verified locally using GnuPG in
an isolated temporary keyring. GnuPG reported a good signature and `VALIDSIG`
for the full fingerprint above (signature dated 2026-09-09). The key was
obtained from the official Tukaani site; no web-of-trust certification is
claimed. The verified tarball's SHA-256 is pinned in both
`scripts/fetch-third-party-sources.sh` and `scripts/build-libarchive.sh`.
Source archives are downloaded on demand and never checked into Git.
Compromised releases 5.6.0 and 5.6.1 are not used.

The library targets macOS 13.0, arm64 and x86_64, retaining the existing
libarchive artifact's deployment target and architectures. App code keeps its
current Swift language mode and macOS target. Build flags, memory cap and
reproduction command are documented in `../LibArchive/README.md`; upstream
`INSTALL`, `COPYING` and `configure --help` were checked against this exact
release. Tools and their optional GNU getopt code are excluded. Static linking
requires no new entitlement, signing step or sandbox access.
