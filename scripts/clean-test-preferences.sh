#!/usr/bin/env bash
set -euo pipefail

if (( $# > 1 )) || { (( $# == 1 )) && [[ "$1" != --apply ]]; }; then
    echo "Usage: $0 [--apply]" >&2
    exit 2
fi

# Parse binary and XML plists in one process, including large historical collections.
python3 - "${RC_TEST_PREFERENCES_DIR:-$HOME/Library/Preferences}" "$@" <<'PY'
import os
import plistlib
import re
import stat
import sys

# Literal test suite prefixes from this repository's Git history found in Preferences.
prefixes = """
AppUpdaterTests- ArchiveCompressionTests- ArchiveTestCommandTests. ContentViewerWindows.
CopyFailureTests- FolderSynchronizationTests. MainWindowAccessibilityTests- NestedArchiveTests.
RC109- RC227- RC228- RCPaneWidth- RCProgress- RCReleaseTests- RCRowCopy- RCVolumeEjectTests-
RangeCommander.FileColumnLayoutCacheTests. RangeCommander.FileColumnsTests.
RangeCommander.IconTests. RangeCommander.Issue102. RangeCommander.PermanentDeletionProgressTests.
RangeCommander.RC126. RangeCommander.RemoteEditTests. RangeCommander.RemoteMoveTests.
RangeCommander.RemoteTransferTests. RangeCommander.RemoteViewerTests.
RangeCommanderArchiveNavigation- RangeCommanderArchiveParent- RangeCommanderArchiveViewer-
RangeCommanderExactGrantTests- RangeCommanderExactScopeTests- RangeCommanderFunctionKeyBarFocus-
RangeCommanderListFocus- RangeCommanderPermissionTests- RangeCommanderPreviewTests.
RangeCommanderSMBHiddenTests- RangeCommanderSMBTimeoutTests- RangeCommanderSearchOpen-
RangeCommanderTARCopyOut- RangeCommanderTests. RangeCommanderTests.ExternalOpen.
RangeCommanderTests.FolderSizes. RangeCommanderZIPBrowser- RangeCommanderZIPCopyOut-
RangeCommanderZIPCopyOutCollision- RangeCommanderZIPExtractionRow- RangeCommanderZIPMixedSelection-
RenameOffMainActorTests. SFTPAgentTests- SFTPAppMutationTests- SFTPChangedKeyTests-
SFTPKeyFormatTests- SFTPKeyPersistence- SFTPProfileTests- SFTPTests- archive-undo- rc71- viewer-path-
""".split()
uuid = r"[0-9A-F]{8}(?:-[0-9A-F]{4}){3}-[0-9A-F]{12}"
pattern = re.compile("(?:" + "|".join(map(re.escape, prefixes)) + ")" + uuid + r"\.plist")

apply = sys.argv[2:] == ["--apply"]
count = skipped = invalid = 0
directory = os.open(sys.argv[1], os.O_RDONLY | os.O_DIRECTORY | os.O_NOFOLLOW)
for name in os.listdir(directory):
    if not pattern.fullmatch(name):
        continue
    info = os.stat(name, dir_fd=directory, follow_symlinks=False)
    if not stat.S_ISREG(info.st_mode) or info.st_uid != os.getuid():
        continue
    try:
        with os.fdopen(os.open(name, os.O_RDONLY | os.O_NOFOLLOW, dir_fd=directory), "rb") as file:
            if not os.path.samestat(info, os.fstat(file.fileno())):
                invalid += 1
                continue
            value = plistlib.load(file)
    except Exception:
        invalid += 1
        continue
    if value != {}:
        skipped += 1
        continue
    if apply:
        current = os.stat(name, dir_fd=directory, follow_symlinks=False)
        if not os.path.samestat(info, current) or current.st_ctime_ns != info.st_ctime_ns:
            invalid += 1
            continue
        os.unlink(name, dir_fd=directory)
    if count < 10:
        print(name)
    count += 1
os.close(directory)
print("Deleted" if apply else "Would delete", count)
print("Skipped non-empty or non-dictionary:", skipped)
print("Skipped unreadable, invalid or changed:", invalid)
PY
