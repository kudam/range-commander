# Local development scripts

Debug builds use the name `Range Commander Dev`, wrapper `RangeCommanderDev.app`, and bundle identifier `com.milan.RangeCommander.debug`. The separate wrapper avoids Computer Use retaining the old Release identity for a reused bundle path. Select the running Debug copy by its bundle identifier or exact Xcode product path, rather than its display name. Release keeps `RangeCommander.app` and its existing identity. Test scripts use a temporary mirror-journal registry and remove it on exit. Tests never use the real Trash: they inject their own through `FileOperationCalls.trash` (`isolatedTrashCalls()`), and the test-only `TestTrashGuard` target (`Tests/TestTrashGuard`) stops the SwiftPM test process, before anything moves, if a test still calls the system Trash.

The scripts resolve the repository root from their own file path, so they can be invoked from any current directory as long as that path is reachable. The examples below assume the repository root as the current directory; from elsewhere, use the absolute path to the script. Scripts do not launch Range Commander, and only two of them publish: `publish-update.sh` creates a public release and commits the appcast to `kudam/app-downloads` through the GitHub API, never in this checkout, and `publish-source.sh` pushes one commit with the source of a release to the public `kudam/range-commander`. Manual GUI verification **must** use Xcode's project scheme **RangeCommander (RangeCommander project) / My Mac** Run action plus Computer Use, never a direct binary launch.

The Xcode builds in `build.sh` and `package-dmg.sh` use `-skipPackagePluginValidation` for unattended builds. This skips approval for all package plugins. Review plugins again whenever package pins change. The reviewed SwiftTerm 1.21.0 plugin generates build metadata from its own checkout.

| Command | Purpose | Cost / caveat |
| --- | --- | --- |
| `bash scripts/clean-test-preferences.sh` | Preview counts and up to ten names in `~/Library/Preferences`. Only the owner decides whether to run `--apply` to delete current-user regular files containing empty plist dictionaries with a known test prefix and uppercase UUID. | Python 3. Set `RC_TEST_PREFERENCES_DIR` only for disposable test fixtures. |
| `bash scripts/fetch-third-party-sources.sh OUTPUT_DIRECTORY` | Download the pinned libarchive, xz, curl, OpenSSL, libssh2 and Vectorscan source archives and check their SHA-256 | Network download; keep the output outside Git |
| `bash scripts/build-libarchive.sh SOURCES OUTPUT.xcframework` | Rebuild pinned static libarchive + liblzma for arm64/x86_64; bzip2 links the macOS system libbz2 | Sources from `fetch-third-party-sources.sh`; new output path, no app launch |
| `bash scripts/build-libssh2.sh SOURCES OUTPUT.xcframework` | Verify and apply security patches, then rebuild pinned static libssh2 + OpenSSL for arm64/x86_64 | Sources outside Git; macOS 26.0; FTP/FTPS unchanged |
| `bash scripts/prepare-sftp-test-server.sh` | Build the test-only OpenSSH server under `.build/sftp-test-sshd`, or reuse it | `test.sh` runs it. Only a hash check when the recipe is unchanged; a cold build downloads pinned sources and takes minutes |
| `bash scripts/build-sftp-test-server.sh SOURCES OUTPUT` | Check the hashes and build OpenSSH 10.3p1 with static OpenSSL 3.5.8 for the SFTP tests | Called by the preparation script; a test tool, never bundled |
| `bash scripts/prepare-ftp-test-server.sh` | Prepare the cached ProFTPD fixture in `.build/ftp-test-proftpd` | Run by `test.sh`, needs network access on a cold build |
| `bash scripts/build-ftp-test-server.sh SOURCES OUTPUT` | Verify hashes and build ProFTPD 1.3.9g with static OpenSSL 3.5.8 | Test tool only, never bundled |
| `bash scripts/doctor.sh` | Inspect macOS, Apple Silicon, selected full Xcode and required XCFrameworks | Preflight only, no build |
| `bash scripts/build.sh --swift` | SwiftPM Debug build | Fast feedback, not an Xcode app/signing check |
| `bash scripts/build.sh --xcode` | Xcode Debug build for arm64 Mac | Does not launch UI |
| `bash scripts/build.sh --xcode --release` | Xcode Release build | No DMG/signing/distribution guarantee |
| `bash scripts/test.sh --filter 'MyTests/testMethod'` | Focused XCTest run | SwiftPM builds its targets; filter is a regex |
| `bash scripts/test.sh --all` | Full SwiftPM XCTest suite | Network tests can require local fixtures |
| `bash scripts/test-disk-images.sh [TEST_REGEX]` | Opt-in copy, Replace, download, move, rename and archive quarantine tests on small disk images (APFS, case-sensitive APFS, exFAT, FAT32, HFS+), some of them full | Local only, stops after 15 minutes; refuses to run in CI. Creates only the images that the selected classes need (100 MB ones for Quarantine, the APFS one also for Copy, one smaller image of each type for Copy, Exchange and Rename, and more exFAT ones for Copy and Exchange) in a temporary folder, never under `/Volumes`, and detaches only its own. If a test process survives `KILL`, it only prints the folder: restart the Mac and do not touch that folder before. Other scripts skip these tests |
| `bash scripts/verify.sh quick` | Environment + SwiftPM build + Git whitespace checks | Default low-cost smoke |
| `bash scripts/verify.sh focused 'MyTests/testMethod'` | Environment + targeted tests + Git checks | For changed behavior |
| `bash scripts/verify.sh full` | Environment + Xcode build + complete tests + Git checks | Before risky handoff |
| `bash scripts/change-summary.sh` | Branch, dirty tree, diff stats and whitespace checks | Read-only, safe for any role |
| `bash scripts/failure-report.sh --log /path/to/build.log` | Bounded failure excerpt + Git state | Review/redact before sharing with another agent |
| `bash scripts/bump-release-version.sh [path/to/Info.plist] [major.minor.patch]` | Increment the patch component of `CFBundleShortVersionString`, or set the given higher version, and increment `CFBundleVersion` | Mutates the plist in place; defaults to `Resources/Info.plist` |
| `bash scripts/package-dmg.sh` | Archive the arm64 app and create a verified DMG | Writes under `build/release`; ad-hoc signed unless a certificate is supplied; not notarized; see release notes below |
| `bash scripts/generate-appcast.sh <path-to-dmg> [url-prefix]` | Sign a DMG with Sparkle EdDSA and write `appcast.xml` beside it | Requires Sparkle's `sign_update` and the EdDSA private key in macOS Keychain |
| `bash scripts/publish-update.sh v<VERSION> [--check] [--allow-feed-rollback]` | Validate and sign a private release, compare it with the live feed, then publish its DMG and appcast to `kudam/app-downloads` | Public and needs explicit owner authorization; `--check` publishes nothing. Needs `gh` and the Sparkle key in Keychain |
| `bash scripts/publish-source.sh v<VERSION> [--check]` | Publish the source of a released tag to the public `kudam/range-commander` as one new commit | Public and needs explicit owner authorization; `--check` publishes nothing. Never pushes this repository's history |
| `bash scripts/compare-appcast.sh LIVE.xml NEW.xml` | Compare the single item of two appcasts by build number and content | Local files only; exit 0 newer, 1 refused, 2 usage, 3 already published, 4 invalid feed |
| `bash scripts/test-release-scripts.sh` | Test the appcast comparison, `publish-update.sh` arguments, disk-image detach handling, the version bump and `publish-source.sh` | Local only, with stub `hdiutil`, `sign_update` and `gh` and local Git repositories in a temporary folder; no network, Keychain or real image |

## Release version and DMG scripts

`bump-release-version.sh` accepts an optional first argument naming the `Info.plist` to edit. With no argument it edits `Resources/Info.plist`. It requires a numeric `major.minor.patch` short version and a numeric build version, increments the patch number and build number by one, writes both values back to that plist, and prints the new values. An optional second argument sets an exact version instead of the next patch (for a new minor or major release); it must be higher than the current one. The Release workflow passes its optional `version` input here. Review the diff before committing; each invocation changes the file again.

`package-dmg.sh` takes no arguments. It runs an Xcode Release archive for the `RangeCommander` scheme targeting arm64, checks the app architecture and code signature, creates a compressed DMG, verifies it, mounts it read-only to check the app and `/Applications` shortcut, then detaches it. Swift packages are built only at the versions recorded in `RangeCommander.xcodeproj/project.xcworkspace/xcshareddata/swiftpm/Package.resolved`. If an image cannot be detached, even with one forced retry, the release scripts fail, print its mount point and keep the folder that contains it. The final file is named from the archived app's version and build, for example `RangeCommander-1.2.3-45-arm64.dmg`, and is written to `build/release/`. Xcode derived data is also kept in `build/release/DerivedData/`; a temporary working directory is removed on exit. If a DMG with the same version/build filename already exists, the script replaces it.

By default, the script creates an ad-hoc signature. With a certificate SHA-1 in `RANGE_COMMANDER_SIGNING_IDENTITY` (and optionally its keychain path in `RANGE_COMMANDER_SIGNING_KEYCHAIN`), it signs the Sparkle components from the inside out, then the app, and verifies the certificate on each. The Release workflow always does this, and `publish-update.sh` refuses any other certificate. The script does not notarize the app or DMG. Its signature and architecture checks confirm the packaged build's integrity, but do not establish that macOS Gatekeeper will approve it for distribution. Treat the generated DMG as a local packaging artifact, not a ready-to-distribute release.

`generate-appcast.sh <path-to-dmg> [download-url-prefix]` locates Sparkle's `sign_update` binary (under `.build/artifacts`, `build/release/DerivedData`, or Xcode DerivedData; overridable via `SPARKLE_SIGN_UPDATE`), reads `CFBundleShortVersionString`, `CFBundleVersion`, and `LSMinimumSystemVersion` from the `.app` inside the DMG, signs the DMG with the EdDSA private key stored in macOS Keychain, and writes a validated `appcast.xml` in the same directory as the DMG. When `download-url-prefix` is omitted, the enclosure URL defaults to `https://github.com/kudam/app-downloads/releases/download/range-commander-v<VERSION>/<DMG_NAME>`.

To release an update, run the **Release** workflow, pull its version commit, then run `bash scripts/publish-update.sh v<VERSION>` and `bash scripts/publish-source.sh v<VERSION>`. Development, its history and the releases built by the workflow stay in the private development repository (`kudam/range-commander-dev`); the DMG and appcast go to the public `kudam/app-downloads`, and the source of each release goes to the public `kudam/range-commander`.

`publish-update.sh` first reads the live feed through the GitHub API and stops if it cannot. Before publishing, it validates the feed URL, EdDSA signature and private data, and compares the new appcast with the live one using `compare-appcast.sh`; `--check` prints that comparison. It refuses a build (`sparkle:version`) that is not higher than the live one, unless the live item is identical apart from `pubDate`: then the feed is left as it is and only the DMG is checked. `--allow-feed-rollback` turns these refusals into warnings, for a deliberate rollback. The feed update carries the SHA from the first read, so it fails if the feed changed meanwhile. Finally the script downloads both files without signing in.

`publish-source.sh` makes one commit from the tag's tree, with the previous public commit as its only parent and a non-personal author, and pushes it with the tag to the public repository without force. It refuses a tag that contains local-only files (agent instructions, `docs/`), a tag that is already public, and a commit that would carry any other history. Never push a branch or a tag of the development repository to the public one in any other way: that would publish its whole history.

For logs, redirect a specific command deliberately, e.g. `bash scripts/build.sh --xcode > build.log 2>&1`. Store ephemeral logs outside the repository or under ignored `build/`. Do not add a network uploader or automatically send source/logs/screenshots to an external service.

## GUI app lifecycle and duplicate copies

To find duplicates and see which executable paths are running:

```sh
bash scripts/agent-apps.sh audit
```

For **every GUI verification** (developer or tester), protect the existing installed/user instance by taking a snapshot **before** clicking Run in Xcode. Keep the exact output path across tool calls or sessions; shell variables usually do not survive between independent terminal invocations:

```sh
bash scripts/agent-apps.sh snapshot
# Copy the printed snapshot path into the next command after testing in Xcode:
bash scripts/agent-apps.sh cleanup "/exact/printed/path/before.XXXXXXXX"          # dry-run
bash scripts/agent-apps.sh cleanup "/exact/printed/path/before.XXXXXXXX" --apply  # close only the agent's new Xcode build processes
bash scripts/agent-apps.sh audit
```

When several obsolete build products have accumulated, inspect the candidate list first:

```sh
bash scripts/agent-apps.sh prune          # dry-run
bash scripts/agent-apps.sh prune --apply  # delete ONLY non-running Xcode Build/Products/{RangeCommander,RangeCommanderDev}.app bundles
```

`cleanup` never targets any instance that predated the snapshot; it also refuses processes not launched from recognized project Xcode build locations. It sends graceful SIGTERM, never SIGKILL. `prune` may force Xcode to rebuild the app next time and therefore is **not a routine post-test step**. Both commands protect `/Applications`, `~/Applications`, and manually installed app copies. `audit` also lists common copies under Downloads/Desktop, but does not modify them. Copies elsewhere require manual identification: never delete a potentially user-installed app by name alone.

If process enumeration fails or returns no data, `audit`, `snapshot`, `cleanup`, and `prune` stop with an error. They never treat an unavailable process list as proof that no app is running.

For UI changes, the developer or tester must open the project in Xcode, run on **My Mac**, gather a focused screenshot with Computer Use, verify the specific interaction, and close **only** the app instance it started. A successful shell script is not proof that the GUI works.

For cross-app drags, raise the exact Xcode-launched window and the owned source window before sending pointer input. Computer Use can capture a window behind Xcode; that screenshot alone does not mean the window will receive the drop.

For file operations (copy/move/delete/rollback), do not trust only a green build: require focused safety tests and, when valuable, independent tester verification. Do not test destructively on actual user files.

## Disposable FTP server

`test.sh` downloads pinned sources into a temporary directory and builds ProFTPD
locally on first use. A cold build takes several minutes and fails if the
downloads are unavailable. Later runs reuse the executable while the build
script hash matches. Tests find it through `RC_FTP_TEST_PROFTPD` or
`.build/ftp-test-proftpd/proftpd`.

Run only with the disposable loopback configuration. Never install this daemon
or expose it to a network. Each fixture uses a generated virtual login and
certificate for FTP and explicit FTPS. It runs unprivileged, so directory
rules restrict access to the temporary remote folder without chroot.
The Python fixture still simulates missing commands and server failures.

## Disposable SFTP server

Every `test.sh` run prepares a cached test-only OpenSSH 10.3p1
under `.build/sftp-test-sshd`. The preparation script downloads pinned official
OpenSSH and OpenSSL 3.5.8 archives into a temporary directory, verifies hashes,
and builds locally. A cold build takes several minutes; later runs reuse it.
This is a test tool, not an application dependency or bundled executable.

The test recipe disables OS password lookup, PAM and BSM audit. It accepts
only the fixture's synthetic password for the current non-root UID, requires
`RC_SFTP_TEST_SERVER`, and must only run with the disposable loopback config.
The SDK no longer exposes the Darwin sandbox profile used by this OpenSSH
release; the unprivileged test daemon is built without that sandbox. Do not
install it, use it for real accounts, or expose it to a network.

Each test owns temporary host/user keys, authorized keys, payloads and daemon
processes. Tests never use the owner's SSH keys, known_hosts or Keychain.
Successful password authentication, RSA/Ed25519/ECDSA keys in OpenSSH, PEM and
PKCS#8 format, encrypted keys and SSH agent sign-in are verified against this
actual SSH/SFTP implementation. Agent tests start their own `/usr/bin/ssh-agent`
on a socket in a short `mkdtemp` folder (`/private/tmp/rc-agent-*`, because a
Unix socket path must fit in 104 bytes), add keys with `ssh-add` whose
environment alone names that socket, and stop the agent and remove the folder
in teardown. They never read or change `SSH_AUTH_SOCK` or use the owner's agent. Xcode test runs can use
the same prepared executable via `RC_SFTP_TEST_SSHD`; the default test lookup
also finds `.build/sftp-test-sshd/sshd`.

For rendered Debug acceptance, `RC_SFTP_ACCEPTANCE_DIRECTORY` opts into a
fixture directory named `/private/tmp/RangeCommander-SFTPAcceptance-*`.
It contains `fixture.json` (`port`, `username`, an owned `defaultsSuite` named
`RangeCommander.SFTPAcceptance.*`), `user` (temporary OpenSSH key), and `local` /
`remote` directories. The host is always loopback. Profiles use isolated
UserDefaults and all secrets stay in memory; Release ignores this hook.
Launch through Xcode with a temporary scheme environment setting, restore the
scheme afterwards, and delete the owned defaults suite and fixtures on cleanup.
