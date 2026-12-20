#!/usr/bin/env bash
# Local tests for the release helper scripts: appcast comparison and disk-image
# detach handling, the version bump and source publishing. Uses only synthetic files
# and local Git repositories in a temporary folder, stub
# `hdiutil` and `sign_update` executables, no network, no `gh` and no Keychain.
set -uo pipefail

if [[ "$#" -ne 0 ]]; then
	echo "Usage: scripts/test-release-scripts.sh" >&2
	exit 2
fi

# RELEASE_SCRIPTS_DIR lets the same tests run against another copy of the scripts.
SCRIPTS_DIR="${RELEASE_SCRIPTS_DIR:-$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)}"
TEST_DIR="$(mktemp -d "${TMPDIR:-/tmp}/range-commander-release-tests.XXXXXX")"
trap 'rm -rf "$TEST_DIR"' EXIT

FAILURES=0
pass() { echo "ok - $*"; }
failure() {
	echo "not ok - $*"
	FAILURES=$((FAILURES + 1))
}
expect_status() { # NAME EXPECTED ACTUAL
	if [[ "$3" -eq "$2" ]]; then pass "$1"; else failure "$1 (exit $3, expected $2)"; fi
}

# ---------------------------------------------------------------------------
# Stubs. They refuse anything they do not model, so a real image is never used.
STUB_BIN="$TEST_DIR/bin"
mkdir -p "$STUB_BIN"
cat > "$STUB_BIN/hdiutil" <<'STUB'
#!/bin/bash
echo "$*" >> "$HDIUTIL_STUB_LOG"
case "$1" in
attach)
	mount_point="" previous=""
	for argument in "$@"; do
		[[ "$previous" == "-mountpoint" ]] && mount_point="$argument"
		previous="$argument"
	done
	[[ -n "$mount_point" && -d "$mount_point" && "$mount_point" == "$HDIUTIL_STUB_ROOT"/* ]] || exit 64
	mkdir -p "$mount_point/Range Commander.app/Contents"
	cat > "$mount_point/Range Commander.app/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
	<key>CFBundleShortVersionString</key><string>0.3.8</string>
	<key>CFBundleVersion</key><string>16</string>
	<key>LSMinimumSystemVersion</key><string>26.0</string>
</dict>
</plist>
PLIST
	;;
detach)
	mount_point="$2" force=0
	for argument in "$@"; do [[ "$argument" == "-force" ]] && force=1; done
	[[ "$mount_point" == "$HDIUTIL_STUB_ROOT"/* ]] || exit 64
	case "${HDIUTIL_STUB_DETACH:-ok}" in
	ok) ;;
	force) [[ "$force" -eq 1 ]] || { echo "hdiutil: couldn't unmount - Resource busy" >&2; exit 16; } ;;
	*) echo "hdiutil: couldn't unmount - Resource busy" >&2; exit 16 ;;
	esac
	rm -rf "$mount_point/Range Commander.app"
	;;
*)
	exit 64
	;;
esac
STUB
cat > "$STUB_BIN/sign_update" <<'STUB'
#!/bin/bash
[[ "$1" == "-p" && -f "$2" ]] || exit 64
echo "c3R1Yi1zaWduYXR1cmU="
STUB
chmod +x "$STUB_BIN/hdiutil" "$STUB_BIN/sign_update"
export PATH="$STUB_BIN:$PATH"
export HDIUTIL_STUB_ROOT="$TEST_DIR"
if [[ "$(command -v hdiutil)" != "$STUB_BIN/hdiutil" ]]; then
	echo "error: the hdiutil stub is not first in PATH; refusing to continue" >&2
	exit 1
fi

# ---------------------------------------------------------------------------
# Appcast comparison on local files.
make_feed() { # FILE SHORT_VERSION BUILD [SIGNATURE] [PUB_DATE] [LENGTH]
	local signature="${4:-c2lnbmF0dXJl}" pub_date="${5:-Thu, 03 Dec 2026 18:34:13 +0000}" length="${6:-9887777}"
	cat > "$1" <<EOF
<?xml version="1.0" encoding="utf-8"?>
<rss version="2.0" xmlns:sparkle="http://www.andymatuschak.org/xml-namespaces/sparkle" xmlns:dc="http://purl.org/dc/elements/1.1/">
    <channel>
        <title>Range Commander</title>
        <item>
            <title>Version $2</title>
            <pubDate>$pub_date</pubDate>
            <sparkle:version>$3</sparkle:version>
            <sparkle:shortVersionString>$2</sparkle:shortVersionString>
            <sparkle:minimumSystemVersion>26.0</sparkle:minimumSystemVersion>
            <enclosure
                url="https://example.invalid/range-commander-v$2/RangeCommander-$2-$3-arm64.dmg"
                length="$length"
                type="application/octet-stream"
                sparkle:edSignature="$signature" />
        </item>
    </channel>
</rss>
EOF
}

compare_feeds() { # LIVE NEW -> exit status; output in $TEST_DIR/compare.out
	bash "$SCRIPTS_DIR/compare-appcast.sh" "$1" "$2" > "$TEST_DIR/compare.out" 2>&1
}

FEEDS="$TEST_DIR/feeds"
mkdir -p "$FEEDS"
make_feed "$FEEDS/live.xml" 0.3.7 15
make_feed "$FEEDS/newer.xml" 0.3.8 16
make_feed "$FEEDS/older.xml" 0.3.6 14
make_feed "$FEEDS/same-build-other-signature.xml" 0.3.7 15 b3RoZXI=
make_feed "$FEEDS/same-build-other-length.xml" 0.3.7 15 c2lnbmF0dXJl "Thu, 03 Dec 2026 18:34:13 +0000" 1
make_feed "$FEEDS/same-item-new-date.xml" 0.3.7 15 c2lnbmF0dXJl "Sun, 13 Dec 2026 09:00:00 +0000"
make_feed "$FEEDS/build-9.xml" 0.0.9 9
make_feed "$FEEDS/build-10.xml" 0.0.10 10
make_feed "$FEEDS/non-numeric.xml" 0.3.8 16a
echo "not xml" > "$FEEDS/invalid.xml"

compare_feeds "$FEEDS/live.xml" "$FEEDS/newer.xml"
expect_status "compare: a higher build is allowed" 0 $?
if grep -q "0.3.7" "$TEST_DIR/compare.out" && grep -q "0.3.8" "$TEST_DIR/compare.out"; then
	pass "compare: prints the live and the new version"
else
	failure "compare: prints the live and the new version"
fi
compare_feeds "$FEEDS/live.xml" "$FEEDS/older.xml"
expect_status "compare: a lower build is refused" 1 $?
compare_feeds "$FEEDS/live.xml" "$FEEDS/same-build-other-signature.xml"
expect_status "compare: the same build with another signature is refused" 1 $?
compare_feeds "$FEEDS/live.xml" "$FEEDS/same-build-other-length.xml"
expect_status "compare: the same build with another length is refused" 1 $?
compare_feeds "$FEEDS/live.xml" "$FEEDS/same-item-new-date.xml"
expect_status "compare: the same item with another pubDate is already published" 3 $?
compare_feeds "$FEEDS/build-9.xml" "$FEEDS/build-10.xml"
expect_status "compare: build 10 is newer than build 9" 0 $?
compare_feeds "$FEEDS/build-10.xml" "$FEEDS/build-9.xml"
expect_status "compare: build 9 is older than build 10" 1 $?
compare_feeds "$FEEDS/invalid.xml" "$FEEDS/newer.xml"
expect_status "compare: an invalid live feed is an error" 4 $?
compare_feeds "$FEEDS/missing.xml" "$FEEDS/newer.xml"
expect_status "compare: a missing live feed is an error" 4 $?
compare_feeds "$FEEDS/live.xml" "$FEEDS/non-numeric.xml"
expect_status "compare: a non-numeric build is an error" 4 $?
bash "$SCRIPTS_DIR/compare-appcast.sh" "$FEEDS/live.xml" > /dev/null 2>&1
expect_status "compare: a wrong argument count prints usage" 2 $?

# ---------------------------------------------------------------------------
# generate-appcast.sh end to end with stub hdiutil and sign_update.
run_generate() { # MODE -> exit status; sets CASE_DIR
	CASE_DIR="$TEST_DIR/generate-$1"
	mkdir -p "$CASE_DIR/tmp" "$CASE_DIR/out"
	: > "$CASE_DIR/out/RangeCommander-0.3.8-16-arm64.dmg"
	HDIUTIL_STUB_DETACH="$1" HDIUTIL_STUB_LOG="$CASE_DIR/hdiutil.log" TMPDIR="$CASE_DIR/tmp" \
		SPARKLE_SIGN_UPDATE="$STUB_BIN/sign_update" \
		bash "$SCRIPTS_DIR/generate-appcast.sh" "$CASE_DIR/out/RangeCommander-0.3.8-16-arm64.dmg" \
		> "$CASE_DIR/output.log" 2>&1
}
mount_points_left() { find "$CASE_DIR/tmp" -mindepth 1 -maxdepth 1 -name 'range-commander-appcast.*' | wc -l | tr -d ' '; }

run_generate ok
expect_status "generate-appcast: a normal detach succeeds" 0 $?
[[ -f "$CASE_DIR/out/appcast.xml" && "$(mount_points_left)" == 0 ]] \
	&& pass "generate-appcast: writes the appcast and removes the mount point" \
	|| failure "generate-appcast: writes the appcast and removes the mount point"
if [[ -f "$CASE_DIR/out/appcast.xml" && -f "$SCRIPTS_DIR/compare-appcast.sh" ]]; then
	compare_feeds "$FEEDS/live.xml" "$CASE_DIR/out/appcast.xml"
	expect_status "compare: accepts a feed written by generate-appcast" 0 $?
else
	failure "compare: accepts a feed written by generate-appcast (no feed or no compare script)"
fi

run_generate force
expect_status "generate-appcast: a forced second detach succeeds" 0 $?
grep -qE ' -force( |$)' "$CASE_DIR/hdiutil.log" \
	&& pass "generate-appcast: retries the detach with -force" \
	|| failure "generate-appcast: retries the detach with -force"
[[ -f "$CASE_DIR/out/appcast.xml" && "$(mount_points_left)" == 0 ]] \
	&& pass "generate-appcast: cleans up after the forced detach" \
	|| failure "generate-appcast: cleans up after the forced detach"

run_generate never
status=$?
[[ "$status" -ne 0 ]] && pass "generate-appcast: a failed detach fails the script" \
	|| failure "generate-appcast: a failed detach fails the script (exit $status)"
grep -q "still attached" "$CASE_DIR/output.log" \
	&& pass "generate-appcast: reports the attached image" \
	|| failure "generate-appcast: reports the attached image"
if [[ "$(mount_points_left)" == 1 ]] \
	&& [[ -f "$(find "$CASE_DIR/tmp" -path '*/range-commander-appcast.*/Range Commander.app/Contents/Info.plist' | head -n 1)" ]]; then
	pass "generate-appcast: keeps the folder of the attached image"
else
	failure "generate-appcast: keeps the folder of the attached image"
fi

# ---------------------------------------------------------------------------
# The shared EXIT trap helper, including a failure only in cleanup.
cat > "$TEST_DIR/trap-harness.sh" <<'HARNESS'
#!/bin/bash
set -euo pipefail
source "$1/lib/disk-image.sh"
MOUNTED=1
MOUNT_POINT="$2/mount"
WORK_DIR="$2"
trap 'cleanup_disk_image_and_exit "$?" "$MOUNTED" "$MOUNT_POINT" "$WORK_DIR"' EXIT
exit "$3"
HARNESS
run_harness() { # MODE MAIN_STATUS -> exit status; sets CASE_DIR
	CASE_DIR="$TEST_DIR/trap-$1-$2"
	mkdir -p "$CASE_DIR/mount"
	HDIUTIL_STUB_DETACH="$1" HDIUTIL_STUB_LOG="$TEST_DIR/trap.log" \
		/bin/bash "$TEST_DIR/trap-harness.sh" "$SCRIPTS_DIR" "$CASE_DIR" "$2" > "$TEST_DIR/trap.out" 2>&1
}

run_harness never 0
expect_status "cleanup: a failed detach turns a successful run into a failure" 1 $?
[[ -d "$CASE_DIR/mount" ]] && grep -q "$CASE_DIR/mount" "$TEST_DIR/trap.out" \
	&& pass "cleanup: keeps the work folder and names the mount point" \
	|| failure "cleanup: keeps the work folder and names the mount point"
run_harness never 7
expect_status "cleanup: a failed detach keeps an earlier failure status" 7 $?
run_harness force 0
expect_status "cleanup: a forced detach keeps the successful status" 0 $?
[[ ! -e "$CASE_DIR" ]] && pass "cleanup: removes the work folder after the forced detach" \
	|| failure "cleanup: removes the work folder after the forced detach"

# ---------------------------------------------------------------------------
# publish-update.sh arguments and the unreadable live feed, with a stub `gh`
# that fails every call, so nothing is read, downloaded or published.
cat > "$STUB_BIN/gh" <<'STUB'
#!/bin/bash
echo "$*" >> "$GH_STUB_LOG"
exit 1
STUB
chmod +x "$STUB_BIN/gh"
if [[ "$(command -v gh)" != "$STUB_BIN/gh" ]]; then
	echo "error: the gh stub is not first in PATH; refusing to continue" >&2
	exit 1
fi
run_publish() { # ARGUMENTS... -> exit status; log in $TEST_DIR/gh.log
	: > "$TEST_DIR/gh.log"
	GH_STUB_LOG="$TEST_DIR/gh.log" TMPDIR="$TEST_DIR" \
		bash "$SCRIPTS_DIR/publish-update.sh" "$@" > "$TEST_DIR/publish.out" 2>&1
}

run_publish --check
expect_status "publish-update: a missing tag prints usage" 2 $?
run_publish v1.2.3 --unknown
expect_status "publish-update: an unknown option prints usage" 2 $?
run_publish v1.2.3 v1.2.4
expect_status "publish-update: a second tag prints usage" 2 $?
run_publish v1.2.3 --check
status=$?
[[ "$status" -eq 1 ]] && grep -q "could not read the live feed" "$TEST_DIR/publish.out" \
	&& pass "publish-update: an unreadable live feed is refused" \
	|| failure "publish-update: an unreadable live feed is refused (exit $status)"
grep -q "release download" "$TEST_DIR/gh.log" \
	&& failure "publish-update: refuses before downloading the release" \
	|| pass "publish-update: refuses before downloading the release"
run_publish --allow-feed-rollback --check v1.2.3
status=$?
[[ "$status" -ne 0 ]] && grep -q "warning: could not read the live feed" "$TEST_DIR/publish.out" \
	&& grep -q "release download" "$TEST_DIR/gh.log" \
	&& pass "publish-update: --allow-feed-rollback only warns about the live feed" \
	|| failure "publish-update: --allow-feed-rollback only warns about the live feed"

# ---------------------------------------------------------------------------
# bump-release-version.sh on a copy of a minimal Info.plist.
BUMP_PLIST="$TEST_DIR/Info.plist"
write_plist() { # VERSION BUILD
	cat > "$BUMP_PLIST" <<PLIST
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0"><dict>
<key>CFBundleShortVersionString</key><string>$1</string>
<key>CFBundleVersion</key><string>$2</string>
</dict></plist>
PLIST
}
expect_bump() { # NAME EXPECTED_OUTPUT_OR_EMPTY_FOR_REFUSAL [REQUESTED]
	local output status=0
	write_plist 0.3.13 21
	output="$("$SCRIPTS_DIR/bump-release-version.sh" "$BUMP_PLIST" ${3+"$3"} 2>/dev/null | tr '\n' ' ')" || status=$?
	if [[ -n "$2" ]]; then
		[[ "$output" == "$2" ]] && pass "$1" || failure "$1 (printed '$output')"
	else
		[[ -z "$output" ]] && grep -q "<string>0.3.13</string>" "$BUMP_PLIST" \
			&& pass "$1" || failure "$1 (printed '$output')"
	fi
}
expect_bump "bump: no version releases the next patch" "version=0.3.14 build=22 "
expect_bump "bump: an empty version releases the next patch" "version=0.3.14 build=22 " ""
expect_bump "bump: an exact higher version is set" "version=0.4.0 build=22 " 0.4.0
expect_bump "bump: the current version is refused" "" 0.3.13
expect_bump "bump: a lower version is refused" "" 0.3.9
expect_bump "bump: a version without a patch number is refused" "" 0.4

# ---------------------------------------------------------------------------
# publish-source.sh between two local repositories: a private one with history and
# a bare one that stands for the public repository.
SOURCE_REPO_DIR="$TEST_DIR/private"
PUBLIC_BARE="$TEST_DIR/public.git"
private_git() { git -C "$SOURCE_REPO_DIR" -c user.name=Private -c user.email=private@example.invalid "$@"; }
public_git() { git --git-dir="$PUBLIC_BARE" "$@"; }
mkdir -p "$SOURCE_REPO_DIR/scripts"
git init --quiet -b main "$SOURCE_REPO_DIR"
git init --quiet --bare -b main "$PUBLIC_BARE"
cp "$SCRIPTS_DIR/publish-source.sh" "$SOURCE_REPO_DIR/scripts/"
for step in one two three; do
	echo "$step" > "$SOURCE_REPO_DIR/file.txt"
	private_git add file.txt scripts/publish-source.sh
	private_git commit --quiet -m "private $step"
done
private_git tag v1.2.3
run_source() {
	PUBLIC_SOURCE_URL_FOR_TESTS="$PUBLIC_BARE" bash "$SOURCE_REPO_DIR/scripts/publish-source.sh" "$@" \
		> "$TEST_DIR/source.out" 2>&1
}

run_source
expect_status "publish-source: no tag prints usage" 2 $?
run_source 1.2.3
expect_status "publish-source: a tag without v prints usage" 2 $?
run_source v1.2.3 --force
expect_status "publish-source: an unknown option prints usage" 2 $?
run_source v9.9.9
expect_status "publish-source: an unknown tag is refused" 1 $?
run_source v1.2.3 --check
status=$?
[[ "$status" -eq 0 && -z "$(public_git for-each-ref)" ]] \
	&& pass "publish-source: --check publishes nothing" \
	|| failure "publish-source: --check publishes nothing (exit $status)"

run_source v1.2.3
status=$?
[[ "$status" -eq 0 && "$(public_git rev-list --count main)" == "1" ]] \
	&& pass "publish-source: the first release is one commit without the private history" \
	|| failure "publish-source: the first release is one commit without the private history (exit $status)"
[[ "$(public_git rev-parse 'main^{tree}')" == "$(private_git rev-parse 'v1.2.3^{tree}')" \
	&& "$(public_git rev-parse 'refs/tags/v1.2.3^{commit}')" == "$(public_git rev-parse main)" ]] \
	&& pass "publish-source: the public commit and tag hold the tag's tree" \
	|| failure "publish-source: the public commit and tag hold the tag's tree"
[[ "$(public_git log --format='%an <%ae> %cn <%ce>' main | sort -u)" \
	== "kudam <22303335+kudam@users.noreply.github.com> kudam <22303335+kudam@users.noreply.github.com>" ]] \
	&& pass "publish-source: author and committer are the public identity" \
	|| failure "publish-source: author and committer are the public identity"

run_source v1.2.3
status=$?
[[ "$status" -eq 1 && "$(public_git rev-list --count main)" == "1" ]] \
	&& pass "publish-source: a published tag is refused" \
	|| failure "publish-source: a published tag is refused (exit $status)"

echo four > "$SOURCE_REPO_DIR/file.txt"
private_git commit --quiet -am "private four"
private_git tag v1.2.4
run_source v1.2.4
status=$?
[[ "$status" -eq 0 && "$(public_git rev-list --count main)" == "2" \
	&& "$(public_git show main:file.txt)" == "four" \
	&& -z "$(public_git log --format=%s main | grep private)" ]] \
	&& pass "publish-source: the next release adds one commit on top" \
	|| failure "publish-source: the next release adds one commit on top (exit $status)"

mkdir -p "$SOURCE_REPO_DIR/docs"
echo internal > "$SOURCE_REPO_DIR/docs/chain.md"
echo rules > "$SOURCE_REPO_DIR/AGENTS.md"
private_git add docs/chain.md AGENTS.md
private_git commit --quiet -m "private internal"
private_git tag v1.2.5
run_source v1.2.5
status=$?
[[ "$status" -eq 1 && "$(public_git rev-list --count main)" == "2" ]] \
	&& grep -q "docs/chain.md" "$TEST_DIR/source.out" && grep -q "AGENTS.md" "$TEST_DIR/source.out" \
	&& pass "publish-source: a tag with local-only files is refused" \
	|| failure "publish-source: a tag with local-only files is refused (exit $status)"

# ---------------------------------------------------------------------------
if [[ "$FAILURES" -ne 0 ]]; then
	echo "$FAILURES release script test(s) failed."
	exit 1
fi
echo "All release script tests passed."
