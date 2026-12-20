import Foundation
import XCTest
@testable import RangeCommander

final class PathCompletionTests: XCTestCase {
    private var root: URL!

    override func setUpWithError() throws {
        try super.setUpWithError()
        let directory = FileManager.default.temporaryDirectory
            .appendingPathComponent("RangeCommander-PathCompletionTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        root = directory
    }

    override func tearDownWithError() throws {
        if let root {
            try? FileManager.default.removeItem(at: root)
            self.root = nil
        }
        try super.tearDownWithError()
    }

    private func makeFolder(_ relativePath: String) throws -> URL {
        let url = root.appendingPathComponent(relativePath, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func makeFile(_ relativePath: String) throws -> URL {
        let url = root.appendingPathComponent(relativePath, isDirectory: false)
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try Data("fixture".utf8).write(to: url)
        return url
    }

    func testSingleMultipleAndNoMatchOutcomes() throws {
        _ = try makeFolder("Alpha")
        _ = try makeFolder("BetaOne")
        _ = try makeFolder("BetaTwo")
        _ = try makeFile("AlphaFile.txt")

        let single = PathCompletion.complete(
            path: root.path + "/Al",
            showHidden: false,
            homeDirectory: root,
            caseSensitive: true
        )
        XCTAssertEqual(single, .single(completedText: root.path + "/Alpha/"))

        let multiple = PathCompletion.complete(
            path: root.path + "/Be",
            showHidden: false,
            homeDirectory: root,
            caseSensitive: true
        )
        XCTAssertEqual(
            multiple,
            .multiple(
                displayPrefix: root.path + "/",
                commonPrefixText: root.path + "/Beta",
                candidates: ["BetaOne", "BetaTwo"],
                caseSensitive: true
            )
        )

        let none = PathCompletion.complete(
            path: root.path + "/Zzz",
            showHidden: false,
            homeDirectory: root,
            caseSensitive: true
        )
        XCTAssertEqual(none, .noMatch)

        let relative = PathCompletion.complete(
            path: "Alpha",
            showHidden: false,
            homeDirectory: root,
            caseSensitive: true
        )
        XCTAssertEqual(relative, .noMatch)
    }

    func testCaseSensitivityMatchesVolumeRuleAndComputesSensibleCommonPrefix() throws {
        _ = try makeFolder("documents")
        _ = try makeFolder("Downloads")

        // Case-insensitive finds "documents" for "Doc", case-sensitive does not.
        let insensitiveSingle = PathCompletion.complete(
            path: root.path + "/Doc",
            showHidden: false,
            homeDirectory: root,
            caseSensitive: false
        )
        XCTAssertEqual(insensitiveSingle, .single(completedText: root.path + "/documents/"))

        let sensitiveMiss = PathCompletion.complete(
            path: root.path + "/Doc",
            showHidden: false,
            homeDirectory: root,
            caseSensitive: true
        )
        XCTAssertEqual(sensitiveMiss, .noMatch)

        // Multiple case-insensitive matches with mixed initial case preserve user's prefix case
        // where candidates disagree and use shared letters cleanly.
        let mixedCaseMultiple = PathCompletion.complete(
            path: root.path + "/do",
            showHidden: false,
            homeDirectory: root,
            caseSensitive: false
        )
        XCTAssertEqual(
            mixedCaseMultiple,
            .multiple(
                displayPrefix: root.path + "/",
                commonPrefixText: root.path + "/do",
                candidates: ["documents", "Downloads"],
                caseSensitive: false
            )
        )

        // When all matching candidates agree on case, common prefix adopts their on-disk case.
        _ = try makeFolder("ProjectsAlpha")
        _ = try makeFolder("ProjectsBeta")
        let agreedCaseMultiple = PathCompletion.complete(
            path: root.path + "/pro",
            showHidden: false,
            homeDirectory: root,
            caseSensitive: false
        )
        XCTAssertEqual(
            agreedCaseMultiple,
            .multiple(
                displayPrefix: root.path + "/",
                commonPrefixText: root.path + "/Projects",
                candidates: ["ProjectsAlpha", "ProjectsBeta"],
                caseSensitive: false
            )
        )
    }

    func testTildeCompletionUsesInjectedHomeAndKeepsTildeInFieldText() throws {
        let fakeHome = try makeFolder("FakeHome")
        _ = try makeFolder("FakeHome/Documents")
        _ = try makeFolder("FakeHome/Desktop")
        _ = try makeFolder("FakeHome/Documents/Reports")

        XCTAssertEqual(
            PathCompletion.complete(path: "~", showHidden: false, homeDirectory: fakeHome, caseSensitive: false),
            .single(completedText: "~/")
        )

        XCTAssertEqual(
            PathCompletion.complete(path: "~/Doc", showHidden: false, homeDirectory: fakeHome, caseSensitive: false),
            .single(completedText: "~/Documents/")
        )

        XCTAssertEqual(
            PathCompletion.complete(path: "~/D", showHidden: false, homeDirectory: fakeHome, caseSensitive: false),
            .multiple(
                displayPrefix: "~/",
                commonPrefixText: "~/D",
                candidates: ["Desktop", "Documents"],
                caseSensitive: false
            )
        )

        XCTAssertEqual(
            PathCompletion.complete(path: "~/Documents/R", showHidden: false, homeDirectory: fakeHome, caseSensitive: false),
            .single(completedText: "~/Documents/Reports/")
        )

        // ~user is never expanded.
        XCTAssertEqual(
            PathCompletion.complete(path: "~otheruser/Doc", showHidden: false, homeDirectory: fakeHome, caseSensitive: false),
            .noMatch
        )
    }

    func testHiddenFoldersFilesSymlinksAndPackages() throws {
        _ = try makeFolder("VisibleFolder")
        _ = try makeFolder(".dotHidden")
        let flagHidden = try makeFolder("FlagHidden")
        var resourceValues = URLResourceValues()
        resourceValues.isHidden = true
        var mutableFlagHidden = flagHidden
        try mutableFlagHidden.setResourceValues(resourceValues)

        let regularFile = try makeFile("PlainFile")
        let targetFolder = try makeFolder("Targets/RealDir")
        let packageFolder = try makeFolder("Sample.app")
        _ = packageFolder

        let dirLink = root.appendingPathComponent("LinkToDir")
        try FileManager.default.createSymbolicLink(at: dirLink, withDestinationURL: targetFolder)

        let fileLink = root.appendingPathComponent("LinkToFile")
        try FileManager.default.createSymbolicLink(at: fileLink, withDestinationURL: regularFile)

        let brokenLink = root.appendingPathComponent("LinkBroken")
        try FileManager.default.createSymbolicLink(
            at: brokenLink,
            withDestinationURL: root.appendingPathComponent("DoesNotExist")
        )

        let loopA = root.appendingPathComponent("LinkLoopA")
        let loopB = root.appendingPathComponent("LinkLoopB")
        try FileManager.default.createSymbolicLink(at: loopA, withDestinationURL: loopB)
        try FileManager.default.createSymbolicLink(at: loopB, withDestinationURL: loopA)

        // Hidden folders are omitted when showHidden is false and prefix does not start with ".".
        XCTAssertEqual(
            PathCompletion.complete(path: root.path + "/Flag", showHidden: false, homeDirectory: root, caseSensitive: false),
            .noMatch
        )
        XCTAssertEqual(
            PathCompletion.complete(path: root.path + "/.", showHidden: false, homeDirectory: root, caseSensitive: false),
            .single(completedText: root.path + "/.dotHidden/")
        )

        // Hidden folders (both dot-prefixed and isHidden flag) appear when showHidden is true.
        XCTAssertEqual(
            PathCompletion.complete(path: root.path + "/Flag", showHidden: true, homeDirectory: root, caseSensitive: false),
            .single(completedText: root.path + "/FlagHidden/")
        )

        // Regular files are not offered.
        XCTAssertEqual(
            PathCompletion.complete(path: root.path + "/Plain", showHidden: true, homeDirectory: root, caseSensitive: false),
            .noMatch
        )

        // Symlink to directory is offered; symlink to file and broken symlink are not.
        XCTAssertEqual(
            PathCompletion.complete(path: root.path + "/Link", showHidden: false, homeDirectory: root, caseSensitive: false),
            .single(completedText: root.path + "/LinkToDir/")
        )

        // Packages (.app) are offered because the panel navigates into them as directories.
        XCTAssertEqual(
            PathCompletion.complete(path: root.path + "/Sample", showHidden: false, homeDirectory: root, caseSensitive: false),
            .single(completedText: root.path + "/Sample.app/")
        )

        // Parent path through a directory symlink resolves for listing while keeping display prefix.
        _ = try makeFolder("Targets/RealDir/Nested")
        XCTAssertEqual(
            PathCompletion.complete(path: root.path + "/LinkToDir/N", showHidden: false, homeDirectory: root, caseSensitive: false),
            .single(completedText: root.path + "/LinkToDir/Nested/")
        )
    }

    func testFolderNamesWithSpacesAndPartialWordRangeAdjustment() throws {
        _ = try makeFolder("My Folder A")
        _ = try makeFolder("My Folder B")
        _ = try makeFolder("Unique Space Folder")

        XCTAssertEqual(
            PathCompletion.complete(path: root.path + "/Unique ", showHidden: false, homeDirectory: root, caseSensitive: true),
            .single(completedText: root.path + "/Unique Space Folder/")
        )

        let multiple = PathCompletion.complete(
            path: root.path + "/My F",
            showHidden: false,
            homeDirectory: root,
            caseSensitive: true
        )
        XCTAssertEqual(
            multiple,
            .multiple(
                displayPrefix: root.path + "/",
                commonPrefixText: root.path + "/My Folder ",
                candidates: ["My Folder A", "My Folder B"],
                caseSensitive: true
            )
        )

        // Simulate AppKit's partial word range splitting on space, dot, and slash.
        let prefix = "/Users/test/"

        // Space in the typed component: field editor gives only "Fol" after "My ".
        let textWithSpace = prefix + "My Fol"
        let spaceRange = NSRange(location: (prefix + "My ").utf16.count, length: 3)
        let spaceCompletions = PathCompletion.completions(
            forPartialWordRange: spaceRange,
            in: textWithSpace,
            displayPrefix: prefix,
            candidates: ["My Folder A", "My Folder B"],
            caseSensitive: false
        )
        XCTAssertEqual(spaceCompletions, ["Folder A/", "Folder B/"])
        let replacedSpace = (textWithSpace as NSString).replacingCharacters(in: spaceRange, with: spaceCompletions[0])
        XCTAssertEqual(replacedSpace, prefix + "My Folder A/")

        // Trailing space after common prefix: field editor gives zero-length range at the end.
        let textTrailingSpace = prefix + "My Folder "
        let trailingSpaceRange = NSRange(location: textTrailingSpace.utf16.count, length: 0)
        let trailingSpaceCompletions = PathCompletion.completions(
            forPartialWordRange: trailingSpaceRange,
            in: textTrailingSpace,
            displayPrefix: prefix,
            candidates: ["My Folder A", "My Folder B"],
            caseSensitive: false
        )
        XCTAssertEqual(trailingSpaceCompletions, ["A/", "B/"])
        let replacedTrailingSpace = (textTrailingSpace as NSString).replacingCharacters(
            in: trailingSpaceRange,
            with: trailingSpaceCompletions[1]
        )
        XCTAssertEqual(replacedTrailingSpace, prefix + "My Folder B/")

        // Trailing slash: field editor's partial range can include the parent name ("test/").
        let trailingSlashRange = NSRange(location: "/Users/".utf16.count, length: "test/".utf16.count)
        let trailingSlashCompletions = PathCompletion.completions(
            forPartialWordRange: trailingSlashRange,
            in: prefix,
            displayPrefix: prefix,
            candidates: ["Desktop", "Documents"],
            caseSensitive: false
        )
        XCTAssertEqual(trailingSlashCompletions, ["test/Desktop/", "test/Documents/"])
        let replacedSlash = (prefix as NSString).replacingCharacters(
            in: trailingSlashRange,
            with: trailingSlashCompletions[1]
        )
        XCTAssertEqual(replacedSlash, prefix + "Documents/")

        // Leading dot: field editor gives only "con" after ".".
        let dotText = prefix + ".con"
        let dotRange = NSRange(location: (prefix + ".").utf16.count, length: 3)
        let dotCompletions = PathCompletion.completions(
            forPartialWordRange: dotRange,
            in: dotText,
            displayPrefix: prefix,
            candidates: [".config", ".console"],
            caseSensitive: false
        )
        XCTAssertEqual(dotCompletions, ["config/", "console/"])
        let replacedDot = (dotText as NSString).replacingCharacters(in: dotRange, with: dotCompletions[0])
        XCTAssertEqual(replacedDot, prefix + ".config/")
    }

    func testEntryCountAndDurationLimitsReturnPartialMatchesCollectedSoFar() throws {
        for index in 1...10 {
            _ = try makeFolder(String(format: "Folder%02d", index))
        }

        // Entry limit stops enumeration at 3 items and returns only what was visited.
        let countLimited = PathCompletion.complete(
            path: root.path + "/Folder",
            showHidden: false,
            homeDirectory: root,
            caseSensitive: true,
            limits: PathCompletionLimits(maxEntries: 3, maxDuration: 5)
        )
        switch countLimited {
        case .multiple(_, _, let candidates, _):
            XCTAssertEqual(candidates.count, 3)
        default:
            XCTFail("Expected multiple partial matches capped at 3 entries, got \(countLimited)")
        }

        // Duration limit stops enumeration via injected clock without real sleeping.
        var tick = 0
        let durationLimited = PathCompletion.complete(
            path: root.path + "/Folder",
            showHidden: false,
            homeDirectory: root,
            caseSensitive: true,
            limits: PathCompletionLimits(maxEntries: 5_000, maxDuration: 0.5),
            now: {
                defer { tick += 1 }
                // Call 0 sets deadline = 0.0 + 0.5 = 0.5.
                // Calls 1 and 2 are < 0.5 (2 entries visited); call 3 is 0.6 >= 0.5 (stops).
                return Double(tick) * 0.2
            }
        )
        switch durationLimited {
        case .multiple(_, _, let candidates, _):
            XCTAssertEqual(candidates.count, 2)
        default:
            XCTFail("Expected multiple partial matches stopped by deadline, got \(durationLimited)")
        }
    }

    func testStaleCompletionResultIsDiscardedOnNewerGenerationOrChangedTextOrSelection() {
        var session = PathCompletionSession()
        let first = session.beginRequest(text: "/tmp/Do", selection: NSRange(location: 7, length: 0))

        XCTAssertTrue(session.shouldApply(token: first, currentText: "/tmp/Do", currentSelection: NSRange(location: 7, length: 0)))
        // Changed text rejects the old result.
        XCTAssertFalse(session.shouldApply(token: first, currentText: "/tmp/Doc", currentSelection: NSRange(location: 8, length: 0)))
        // Moved caret rejects the old result.
        XCTAssertFalse(session.shouldApply(token: first, currentText: "/tmp/Do", currentSelection: NSRange(location: 5, length: 0)))

        // Newer Tab generation invalidates the earlier token.
        let second = session.beginRequest(text: "/tmp/Do", selection: NSRange(location: 7, length: 0))
        XCTAssertNotEqual(first, second)
        XCTAssertFalse(session.shouldApply(token: first, currentText: "/tmp/Do", currentSelection: NSRange(location: 7, length: 0)))
        XCTAssertTrue(session.shouldApply(token: second, currentText: "/tmp/Do", currentSelection: NSRange(location: 7, length: 0)))

        // Explicit invalidation discards any in-flight token.
        session.invalidate()
        XCTAssertFalse(session.shouldApply(token: second, currentText: "/tmp/Do", currentSelection: NSRange(location: 7, length: 0)))
    }

    func testSelectionAtEndEligibility() {
        XCTAssertTrue(PathCompletion.isSelectionAtEnd(NSRange(location: 10, length: 0), textLength: 10))
        // Full selection after Cmd+L ends at text end and counts as cursor at end.
        XCTAssertTrue(PathCompletion.isSelectionAtEnd(NSRange(location: 0, length: 10), textLength: 10))
        XCTAssertTrue(PathCompletion.isSelectionAtEnd(NSRange(location: 6, length: 4), textLength: 10))
        XCTAssertFalse(PathCompletion.isSelectionAtEnd(NSRange(location: 5, length: 0), textLength: 10))
        XCTAssertFalse(PathCompletion.isSelectionAtEnd(NSRange(location: 2, length: 4), textLength: 10))
        XCTAssertFalse(PathCompletion.isSelectionAtEnd(NSRange(location: NSNotFound, length: 0), textLength: 10))
    }

    func testExpandTildeOnSubmitForLocalPaths() {
        let fakeHome = root.appendingPathComponent("Home", isDirectory: true)
        XCTAssertEqual(PathCompletion.expandTilde(in: "~", homeDirectory: fakeHome), fakeHome.path)
        XCTAssertEqual(PathCompletion.expandTilde(in: "~/", homeDirectory: fakeHome), fakeHome.path)
        XCTAssertEqual(PathCompletion.expandTilde(in: "~/Documents", homeDirectory: fakeHome), fakeHome.path + "/Documents")
        XCTAssertEqual(PathCompletion.expandTilde(in: "~/Documents/", homeDirectory: fakeHome), fakeHome.path + "/Documents/")
        XCTAssertEqual(PathCompletion.expandTilde(in: "~other", homeDirectory: fakeHome), "~other")
        XCTAssertEqual(PathCompletion.expandTilde(in: "~other/Documents", homeDirectory: fakeHome), "~other/Documents")
        XCTAssertEqual(PathCompletion.expandTilde(in: "/tmp/example", homeDirectory: fakeHome), "/tmp/example")
    }

    @MainActor
    func testPanelNavigateFromPathExpandsTildeInLocalPanel() async throws {
        let fakeHome = try makeFolder("FakeHome")
        let sub = try makeFolder("FakeHome/Projects")
        let panel = PanelModel(directory: root)
        panel.load()
        for _ in 0..<200 where panel.isLoading {
            try await Task.sleep(for: .milliseconds(10))
        }

        panel.pathText = "~/Projects"
        panel.navigateFromPath(homeDirectory: fakeHome)
        for _ in 0..<200 where panel.isLoading {
            try await Task.sleep(for: .milliseconds(10))
        }

        XCTAssertNil(panel.loadError)
        XCTAssertEqual(panel.directory, sub.standardizedFileURL)
    }
}
