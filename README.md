# Range Commander

A native dual-pane file manager for macOS in the Total Commander tradition, with
Finder conventions. It works with local files, archives, FTP, FTPS, SFTP and SMB.

![Range Commander in light mode with a detailed file list on the left and an icon grid on the right](screenshots/dual-pane.png)

*Keep two folders open side by side. Each tab remembers its own location, history and view.*

Range Commander needs macOS 26 or later on Apple silicon. It is written in Swift with
SwiftUI and AppKit and is still before version 1.0: expect rough edges and read the
[known limits](#known-limits) before trusting it with important data.

> **This code was written by AI.** The app, its tests, scripts and documentation were
> written by AI coding agents (large language models) working under the owner's
> direction, and the interface translations are machine translations. The software is
> provided as it is, without warranty of any kind, as the [license](LICENSE) says. Judge
> it yourself before you rely on it, especially for operations on files you cannot
> afford to lose.

## Features

- Two independent panels with tabs, navigation history, favourites, sorting, a details
  list and an icon view.
- Keyboard-first work with the classic function keys (F3 view, F4 edit, F5 copy,
  F6 move, F7 new folder, F8 delete) and customizable shortcuts.
- Copy and move through a transfer queue with progress, cancellation and conflict
  handling; delete to the Trash; Undo for supported operations.
- Batch rename with a regular-expression preview.
- In-panel filter with wildcards, recursive file search and streaming content search
  with regular expressions.
- Archives open like folders: browse, extract and test many formats through the bundled
  libarchive, and create ZIP, TAR and TAR.GZ archives. Which formats can be read
  depends on the bundled build, and not every variant of every format works.
- FTP and explicit FTPS (libcurl), SFTP (libssh2) and SMB shares mounted by macOS, with
  saved connections and passwords kept in the Keychain.
- A text-first viewer with a hex mode, Quick Look, and editing of remote files through
  a private local copy.
- Checksums, tags and permissions, a built-in terminal, and the System, Light and Dark
  appearance.

### Compare folders

See which files are missing on either side and which have changed in size or
modification time. Turn on **Compare file contents** for a closer check, then
choose what to copy or skip.

![Folder Comparison in dark mode showing files unique to each folder and files with different metadata](screenshots/folder-comparison.png)

## Install

Download the latest disk image from the
[releases of kudam/app-downloads](https://github.com/kudam/app-downloads/releases),
open it and drag Range Commander to Applications. The app updates itself with
[Sparkle](https://sparkle-project.org).

Releases are signed with a stable self-signed certificate (**Range Commander Release
Signing**, SHA-1 `DE181B319AA085EF5B7C3109501234AEA376ABE9`), not with an Apple
Developer ID, and they are not notarized. macOS Gatekeeper therefore blocks the first
launch; allow the app in System Settings > Privacy & Security if you decide to trust
it. macOS ties privacy permissions (Full Disk Access, network volumes, Documents and
Downloads) to this signature, so they survive updates.

## Languages

The interface comes in 50 languages and follows the language order set in macOS:

Arabic, Bengali, Bulgarian, Catalan, Chinese (Simplified and Traditional), Croatian,
Czech, Danish, Dutch, English, Estonian, Filipino, Finnish, French, German, Greek,
Hebrew, Hindi, Hungarian, Indonesian, Italian, Japanese, Kazakh, Korean, Latvian,
Lithuanian, Malay, Marathi, Norwegian Bokmål, Persian, Polish, Portuguese (Brazil and
Portugal), Punjabi, Romanian, Russian, Serbian, Slovak, Slovenian, Spanish, Swahili,
Swedish, Tamil, Telugu, Thai, Turkish, Ukrainian, Urdu and Vietnamese.

English and Czech are the maintained originals. The other 48 are machine translations.
Automated checks cover their placeholders, plural forms and completeness, but no native
speaker has reviewed them, so expect awkward or wrong wording in places. Corrections are
welcome: each language is one folder,
`Sources/RangeCommander/Resources/<code>.lproj`.

Arabic, Hebrew, Persian and Urdu are meant to get a right-to-left layout in which the
left and right panels keep their sides. That layout was checked only with the
right-to-left test mode of macOS, not on a Mac that runs in one of these languages;
choosing such a language for the app alone translated the texts and left the layout
left-to-right. Windows that macOS itself provides, such as file dialogs, appear in a
language macOS supports.

## Known limits

- Undo and rollback use conservative receipts and identity checks. They are not atomic
  locks: another program that changes the same files at the same time can still
  interfere.
- Editing a remote file (F4) works on a private copy and asks before uploading. A change
  made by someone else can go unnoticed when the server does not report modification
  times reliably. The built-in help describes the exact checks.
- A move between two servers is a copy followed by a delete, not a single server-side
  operation.
- The automated tests run against local disposable servers. They do not prove that a
  particular NAS or public server works.

## Build from source

You need a Mac with Apple silicon, macOS 26 and the full Xcode.

Open `RangeCommander.xcodeproj`, select the `RangeCommander` scheme and `My Mac`, and
run. Debug builds are a separate app named **Range Commander Dev** with their own
settings, so they do not disturb an installed release. Launch the app from Xcode, not
with `swift run` or the bare executable: only the Xcode build has the standard signing
and permission context.

```sh
bash scripts/verify.sh quick                      # environment, SwiftPM build, whitespace checks
bash scripts/verify.sh focused 'Suite/testName'   # selected tests
bash scripts/verify.sh full                       # Xcode build and the whole test suite
```

Run tests through `scripts/verify.sh` or `scripts/test.sh` rather than a plain
`swift test`: the scripts isolate the app's state and prepare the disposable FTP and
SFTP test servers (the first run downloads and builds them). Tests never use the real
Trash, the Keychain, saved connections or foreign servers. All scripts are described in
[scripts/README.md](scripts/README.md), including packaging a local disk image with
`scripts/package-dmg.sh`.

There is no continuous integration on macOS runners. The only GitHub workflow is the
manually started **Release**, which bumps the version, builds and signs the disk image
and creates a release; `scripts/publish-update.sh` then publishes the disk image and
the update feed to `kudam/app-downloads`.

## Architecture

`AppModel` owns the state of the app and its panels; SwiftUI views and an AppKit file
table present it. Services handle file operations, archives, search, viewing and the
remote protocols, and keep their safety and cancellation checks outside the user
interface.

The bundled libraries (libarchive with liblzma, libcurl with OpenSSL, libssh2,
Vectorscan) are prebuilt static frameworks under `ThirdParty/`, each with its build
record; Sparkle, SwiftTerm and KeyboardShortcuts come through Swift Package Manager.
ZIPFoundation is used only by tests.

The development scripts are described in [scripts/README.md](scripts/README.md). The
project is developed with AI coding agents; their working rules and working records are
kept outside this repository.

This repository holds the source of each released version: it receives one commit per
release, and day-to-day development happens elsewhere.

## Contributing

Bug reports and suggestions are welcome as issues. For a bug, please include the
version of the app and of macOS, the steps, and what you expected. Never attach real
passwords, private keys or personal files. Because each release replaces the source
here with a new commit, a pull request cannot be merged directly; describe a proposed
change in an issue, or open a pull request to show it.

A change to file operations, archives or transfers needs a regression test that fails
without the change and works only on disposable files it creates: never on the real
Trash, Keychain, saved connections or servers.

## License

Copyright © 2026 kudam

Range Commander is licensed under the [Mozilla Public License 2.0](LICENSE):

> This Source Code Form is subject to the terms of the Mozilla Public License, v. 2.0.
> If a copy of the MPL was not distributed with this file, You can obtain one at
> https://mozilla.org/MPL/2.0/.

This notice applies to every file in this repository except the third-party components
under `ThirdParty/` and the license texts bundled for them, which keep their own
licenses. See the [third-party notices](ThirdPartyNotices.md).

The app icon (`Resources/AppIcon.svg` and the `AppIcon.icns` made from it) was drawn for
Range Commander in this repository. It contains no third-party artwork and is covered by
the same license.
