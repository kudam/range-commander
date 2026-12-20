import Darwin
import Foundation
import XCTest
@testable import RangeCommander

// The simple mode of the batch rename (#225): counter, letter case and file date. Fixtures live in
// their own folder below $TMPDIR and are removed after each test. Nothing here can reach the Trash
// or AppModel.

@MainActor
final class BatchRenameOptionsTests: XCTestCase {
    /// A rename that changes only the letter case goes through the plan as `ready` and its Undo
    /// gives the old spelling back. The volume of $TMPDIR ignores letter case on this Mac.
    func testCaseOnlyRenameThroughThePlanAndUndo() throws {
        let folder = try base()
        let source = folder.appendingPathComponent("A.TXT")
        try Data("alpha".utf8).write(to: source)
        let inode = try inodeNumber(source)
        let history = OperationHistory()
        let service = BatchRenameService(history: history)

        let plan = try service.preview(sources: [source], pattern: "^A\\.TXT$", replacement: "a.txt")
        XCTAssertEqual(plan.map(\.candidate.lastPathComponent), ["a.txt"])
        XCTAssertEqual(plan.map(\.status), [.ready])

        XCTAssertEqual(try service.apply(plan), 1)
        XCTAssertEqual(exactNames(in: folder), ["a.txt"])
        XCTAssertEqual(try inodeNumber(folder.appendingPathComponent("a.txt")), inode)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("a.txt")), Data("alpha".utf8))

        try history.undo()
        XCTAssertEqual(exactNames(in: folder), ["A.TXT"])
        XCTAssertEqual(try inodeNumber(source), inode)
    }

    // MARK: - Planner

    private let utc = TimeZone(identifier: "UTC")!
    private let english = Locale(identifier: "en_US")

    /// Without any new option the simple mode gives exactly the plan of the old affix mode.
    func testDefaultOptionsMatchTheAffixPlan() throws {
        let folder = try base()
        let sources = try make(["one.txt", "two.jpg", "archive.tar.gz", "no-extension", ".hidden"], in: folder)
        let service = BatchRenameService(history: OperationHistory())
        var options = BatchRenameOptions()
        options.prefix = "$1\\."
        options.suffix = "_$2"

        let simple = try service.previewSimple(sources: sources, options: options, locale: english, timeZone: utc)
        let affixes = try service.previewAffixes(sources: sources, prefix: "$1\\.", suffix: "_$2")
        XCTAssertEqual(simple, affixes)
        XCTAssertEqual(simple.map(\.candidate.lastPathComponent),
                       ["$1\\.one_$2.txt", "$1\\.two_$2.jpg", "$1\\.archive.tar_$2.gz", "$1\\.no-extension_$2", "$1\\._$2.hidden"])
    }

    /// The counter follows the order of the sources (the panel's order), not the names.
    func testCounterUsesSourceOrderStartStepAndDigits() throws {
        let folder = try base()
        let sources = try make(["c.txt", "a.txt", "b.txt"], in: folder)
        let service = BatchRenameService(history: OperationHistory())
        var options = BatchRenameOptions()
        options.counterPlacement = .beforeName
        options.counterStart = 8
        options.counterStep = 2
        options.counterDigits = 3

        var plan = try service.previewSimple(sources: sources, options: options, locale: english, timeZone: utc)
        XCTAssertEqual(plan.map(\.candidate.lastPathComponent), ["008 c.txt", "010 a.txt", "012 b.txt"])
        XCTAssertEqual(plan.map(\.status), [.ready, .ready, .ready])

        options.counterPlacement = .afterName
        plan = try service.previewSimple(sources: sources, options: options, locale: english, timeZone: utc)
        XCTAssertEqual(plan.map(\.candidate.lastPathComponent), ["c 008.txt", "a 010.txt", "b 012.txt"])

        // Digits only pad; a longer number is never cut.
        options.counterStart = 98
        options.counterStep = 1
        options.counterDigits = 2
        plan = try service.previewSimple(sources: sources, options: options, locale: english, timeZone: utc)
        XCTAssertEqual(plan.map(\.candidate.lastPathComponent), ["c 98.txt", "a 99.txt", "b 100.txt"])

        options.counterPlacement = .off
        plan = try service.previewSimple(sources: sources, options: options, locale: english, timeZone: utc)
        XCTAssertEqual(plan.map(\.status), [.unchanged, .unchanged, .unchanged])
    }

    /// Letter case changes the name without its extension; the typed prefix and suffix stay as typed.
    func testNameCaseOptions() throws {
        let folder = try base()
        let sources = try make(["hello wORLD.TXT", "archive.Tar.GZ"], in: folder)
        let service = BatchRenameService(history: OperationHistory())
        var options = BatchRenameOptions()
        let expected: [(BatchRenameOptions.NameCase, [String])] = [
            (.unchanged, ["hello wORLD.TXT", "archive.Tar.GZ"]),
            (.lowercase, ["hello world.TXT", "archive.tar.GZ"]),
            (.uppercase, ["HELLO WORLD.TXT", "ARCHIVE.TAR.GZ"]),
            // `capitalized(with:)` also starts a word after a dot.
            (.capitalized, ["Hello World.TXT", "Archive.Tar.GZ"])
        ]
        for (nameCase, names) in expected {
            options.nameCase = nameCase
            let plan = try service.previewSimple(sources: sources, options: options, locale: english, timeZone: utc)
            XCTAssertEqual(plan.map(\.candidate.lastPathComponent), names, "\(nameCase)")
        }

        options.nameCase = .uppercase
        options.prefix = "x-"
        options.suffix = "-y"
        let plan = try service.previewSimple(sources: sources, options: options, locale: english, timeZone: utc)
        XCTAssertEqual(plan.map(\.candidate.lastPathComponent), ["x-HELLO WORLD-y.TXT", "x-ARCHIVE.TAR-y.GZ"])
    }

    func testExtensionCaseOptions() throws {
        let folder = try base()
        let sources = try make(["Photo.JPG", "archive.TAR.GZ", "README", ".Hidden"], in: folder)
        let service = BatchRenameService(history: OperationHistory())
        var options = BatchRenameOptions()

        options.extensionCase = .lowercase
        var plan = try service.previewSimple(sources: sources, options: options, locale: english, timeZone: utc)
        XCTAssertEqual(plan.map(\.candidate.lastPathComponent), ["Photo.jpg", "archive.TAR.gz", "README", ".hidden"])
        XCTAssertEqual(plan.map(\.status), [.ready, .ready, .unchanged, .ready])

        options.extensionCase = .unchanged
        plan = try service.previewSimple(sources: sources, options: options, locale: english, timeZone: utc)
        XCTAssertEqual(plan.map(\.status), [.unchanged, .unchanged, .unchanged, .unchanged])
    }

    /// The case follows the given locale, not the settings of this Mac.
    func testLetterCaseUsesTheGivenLocale() throws {
        let folder = try base()
        let sources = try make(["istanbul.txt"], in: folder)
        let service = BatchRenameService(history: OperationHistory())
        var options = BatchRenameOptions()
        options.nameCase = .uppercase

        let turkish = Locale(identifier: "tr_TR")
        XCTAssertEqual(try service.previewSimple(sources: sources, options: options, locale: turkish, timeZone: utc)
            .map(\.candidate.lastPathComponent), ["İSTANBUL.txt"])
        XCTAssertEqual(try service.previewSimple(sources: sources, options: options, locale: english, timeZone: utc)
            .map(\.candidate.lastPathComponent), ["ISTANBUL.txt"])

        let upper = try make(["ISPARTA.TXT"], in: folder)
        options.nameCase = .lowercase
        XCTAssertEqual(try service.previewSimple(sources: upper, options: options, locale: turkish, timeZone: utc)
            .map(\.candidate.lastPathComponent), ["ısparta.TXT"])
    }

    /// The modification date of each file, as yyyy-MM-dd in the given time zone.
    func testModificationDateUsesTheGivenTimeZone() throws {
        let folder = try base()
        let sources = try make(["report.pdf", "notes.txt"], in: folder)
        // 2026-03-01 00:30 UTC is still 2026-02-28 in New York.
        try setModificationDate(Date(timeIntervalSince1970: 1_772_325_000), of: sources[0])
        try setModificationDate(Date(timeIntervalSince1970: 1_767_225_600), of: sources[1]) // 2026-01-01 00:00 UTC
        let service = BatchRenameService(history: OperationHistory())
        var options = BatchRenameOptions()
        options.datePlacement = .beforeName

        var plan = try service.previewSimple(sources: sources, options: options, locale: english, timeZone: utc)
        XCTAssertEqual(plan.map(\.candidate.lastPathComponent), ["2026-03-01 report.pdf", "2026-01-01 notes.txt"])

        let newYork = TimeZone(identifier: "America/New_York")!
        options.datePlacement = .afterName
        plan = try service.previewSimple(sources: sources, options: options, locale: english, timeZone: newYork)
        XCTAssertEqual(plan.map(\.candidate.lastPathComponent), ["report 2026-02-28.pdf", "notes 2025-12-31.txt"])
        XCTAssertEqual(plan.map(\.status), [.ready, .ready])
    }

    /// All options together, in their fixed order: counter, date, prefix, name, suffix, date, counter.
    func testAllOptionsTogether() throws {
        let folder = try base()
        let sources = try make(["Second Report.PDF", "first.Txt"], in: folder)
        try setModificationDate(Date(timeIntervalSince1970: 1_772_325_000), of: sources[0])
        try setModificationDate(Date(timeIntervalSince1970: 1_767_225_600), of: sources[1])
        let service = BatchRenameService(history: OperationHistory())
        var options = BatchRenameOptions()
        options.prefix = "x-"
        options.suffix = "-y"
        options.counterPlacement = .beforeName
        options.counterDigits = 2
        options.datePlacement = .beforeName
        options.nameCase = .capitalized
        options.extensionCase = .lowercase

        var plan = try service.previewSimple(sources: sources, options: options, locale: english, timeZone: utc)
        XCTAssertEqual(plan.map(\.candidate.lastPathComponent),
                       ["01 2026-03-01 x-Second Report-y.pdf", "02 2026-01-01 x-First-y.txt"])

        options.counterPlacement = .afterName
        options.datePlacement = .afterName
        plan = try service.previewSimple(sources: sources, options: options, locale: english, timeZone: utc)
        XCTAssertEqual(plan.map(\.candidate.lastPathComponent),
                       ["x-Second Report-y 2026-03-01 01.pdf", "x-First-y 2026-01-01 02.txt"])
        XCTAssertEqual(plan.map(\.status), [.ready, .ready])
    }

    /// Ready, unchanged, conflict and invalid keep their meaning in the simple mode.
    func testStatesInTheSimpleMode() throws {
        let folder = try base()
        let sources = try make(["a.txt", "B.txt"], in: folder)
        try make(["2 a.txt"], in: folder)
        let service = BatchRenameService(history: OperationHistory())
        var options = BatchRenameOptions()

        options.nameCase = .lowercase
        XCTAssertEqual(try service.previewSimple(sources: sources, options: options, locale: english, timeZone: utc)
            .map(\.status), [.unchanged, .ready])

        // "2 a.txt" belongs to a file that is not renamed.
        options.nameCase = .unchanged
        options.counterPlacement = .beforeName
        options.counterStart = 2
        XCTAssertEqual(try service.previewSimple(sources: sources, options: options, locale: english, timeZone: utc)
            .map(\.status), [.conflict, .ready])

        options.counterPlacement = .off
        options.prefix = "bad/"
        XCTAssertEqual(try service.previewSimple(sources: sources, options: options, locale: english, timeZone: utc)
            .map(\.status), [.invalid, .invalid])
    }

    /// Only the letter case changes, so on this volume the new name leads to the item itself.
    func testSimpleModeCaseOnlyRenameAndUndo() throws {
        let folder = try base()
        XCTAssertEqual(pathconf(folder.path, _PC_CASE_SENSITIVE), 0, "$TMPDIR is expected on a volume that ignores letter case")
        let sources = try make(["A.TXT", "Mixed Case.JPG"], in: folder)
        let inodes = try sources.map(inodeNumber)
        let history = OperationHistory()
        let service = BatchRenameService(history: history)
        var options = BatchRenameOptions()
        options.nameCase = .lowercase
        options.extensionCase = .lowercase

        let plan = try service.previewSimple(sources: sources, options: options, locale: english, timeZone: utc)
        XCTAssertEqual(plan.map(\.candidate.lastPathComponent), ["a.txt", "mixed case.jpg"])
        XCTAssertEqual(plan.map(\.status), [.ready, .ready])
        XCTAssertEqual(try service.apply(plan), 2)
        XCTAssertEqual(exactNames(in: folder), ["a.txt", "mixed case.jpg"])
        XCTAssertEqual(try ["a.txt", "mixed case.jpg"].map { try inodeNumber(folder.appendingPathComponent($0)) }, inodes)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("a.txt")), Data("A.TXT".utf8))

        try history.undo()
        XCTAssertEqual(exactNames(in: folder), ["A.TXT", "Mixed Case.JPG"])
        XCTAssertEqual(try sources.map(inodeNumber), inodes)
    }

    /// A new name that this volume finds as another file stays a conflict; nothing is overwritten.
    func testNameOfAnotherFileThatDiffersInCaseIsAConflict() throws {
        let folder = try base()
        let sources = try make(["a.TXT"], in: folder)
        let other = try make(["A 1.TXT"], in: folder)[0]
        let history = OperationHistory()
        let service = BatchRenameService(history: history)
        var options = BatchRenameOptions()
        options.extensionCase = .lowercase
        options.counterPlacement = .afterName

        let plan = try service.previewSimple(sources: sources, options: options, locale: english, timeZone: utc)
        XCTAssertEqual(plan.map(\.candidate.lastPathComponent), ["a 1.txt"])
        XCTAssertEqual(plan.map(\.status), [.conflict])
        XCTAssertThrowsError(try service.apply(plan))
        XCTAssertEqual(exactNames(in: folder), ["A 1.TXT", "a.TXT"])
        XCTAssertEqual(try Data(contentsOf: other), Data("A 1.TXT".utf8))
        XCTAssertEqual(try Data(contentsOf: sources[0]), Data("a.TXT".utf8))
        XCTAssertFalse(history.canUndo)
    }

    /// Date reads each item's own lstat mtime (never following symlinks) and marks unreadable items invalid.
    func testModificationDateUsesSymlinkOwnTimeAndMarksMissingInvalid() throws {
        let folder = try base()
        let target = try make(["target.txt"], in: folder)[0]
        try setModificationDate(Date(timeIntervalSince1970: 1_714_521_600), of: target) // 2024-05-01 00:00 UTC

        let liveLink = folder.appendingPathComponent("live-link.txt")
        try FileManager.default.createSymbolicLink(at: liveLink, withDestinationURL: target)
        try setOwnModificationTime(seconds: 1_783_123_200, of: liveLink) // 2026-07-04 00:00 UTC

        let brokenLink = folder.appendingPathComponent("broken-link.txt")
        try FileManager.default.createSymbolicLink(atPath: brokenLink.path, withDestinationPath: "does-not-exist")
        try setOwnModificationTime(seconds: 1_763_596_800, of: brokenLink) // 2025-11-20 00:00 UTC

        let missing = folder.appendingPathComponent("missing.txt")
        let service = BatchRenameService(history: OperationHistory())
        var options = BatchRenameOptions()
        options.datePlacement = .beforeName

        let plan = try service.previewSimple(
            sources: [liveLink, brokenLink, missing],
            options: options,
            locale: english,
            timeZone: utc
        )
        XCTAssertEqual(plan.map(\.candidate.lastPathComponent), [
            "2026-07-04 live-link.txt",
            "2025-11-20 broken-link.txt",
            "missing.txt"
        ])
        XCTAssertEqual(plan.map(\.status), [.ready, .ready, .invalid])
    }

    /// Empty stems such as dotfiles omit the empty core part without adding a stray space before the extension.
    func testDotfileWithCounterAndDateHasNoStraySpaces() throws {
        let folder = try base()
        let dotfile = try make([".hidden"], in: folder)[0]
        try setModificationDate(Date(timeIntervalSince1970: 1_772_325_000), of: dotfile) // 2026-03-01 00:30 UTC
        let service = BatchRenameService(history: OperationHistory())
        var options = BatchRenameOptions()
        options.counterPlacement = .beforeName
        options.counterDigits = 2
        options.datePlacement = .beforeName

        var plan = try service.previewSimple(sources: [dotfile], options: options, locale: english, timeZone: utc)
        XCTAssertEqual(plan.map(\.candidate.lastPathComponent), ["01 2026-03-01.hidden"])
        XCTAssertEqual(plan.map(\.status), [.ready])

        options.counterPlacement = .afterName
        options.datePlacement = .afterName
        plan = try service.previewSimple(sources: [dotfile], options: options, locale: english, timeZone: utc)
        XCTAssertEqual(plan.map(\.candidate.lastPathComponent), ["2026-03-01 01.hidden"])
        XCTAssertEqual(plan.map(\.status), [.ready])
    }

    /// Counter edge values (zero start, zero digits, overflow) never crash; overflow yields invalid.
    func testCounterZeroStartAndOverflowDoNotCrash() throws {
        let folder = try base()
        let sources = try make(["a.txt", "b.txt"], in: folder)
        let service = BatchRenameService(history: OperationHistory())
        var options = BatchRenameOptions()
        options.counterPlacement = .beforeName
        options.counterStart = 0
        options.counterStep = 1
        options.counterDigits = 0

        var plan = try service.previewSimple(sources: sources, options: options, locale: english, timeZone: utc)
        XCTAssertEqual(plan.map(\.candidate.lastPathComponent), ["0 a.txt", "1 b.txt"])
        XCTAssertEqual(plan.map(\.status), [.ready, .ready])

        options.counterStart = Int.max
        options.counterStep = 1
        options.counterDigits = 1
        plan = try service.previewSimple(sources: sources, options: options, locale: english, timeZone: utc)
        XCTAssertEqual(plan.map(\.status), [.ready, .invalid])
        XCTAssertEqual(plan[1].candidate.lastPathComponent, "b.txt")
    }

    /// Applying a combined simple-mode plan renames on disk and Undo restores original names, inodes and contents.
    func testSimpleModeFullOptionsApplyAndUndo() throws {
        let folder = try base()
        let sources = try make(["Second Report.PDF", "first.Txt"], in: folder)
        try setModificationDate(Date(timeIntervalSince1970: 1_772_325_000), of: sources[0])
        try setModificationDate(Date(timeIntervalSince1970: 1_767_225_600), of: sources[1])
        let inodes = try sources.map(inodeNumber)
        let history = OperationHistory()
        let service = BatchRenameService(history: history)
        var options = BatchRenameOptions()
        options.prefix = "x-"
        options.suffix = "-y"
        options.counterPlacement = .beforeName
        options.counterDigits = 2
        options.datePlacement = .beforeName
        options.nameCase = .capitalized
        options.extensionCase = .lowercase

        let plan = try service.previewSimple(sources: sources, options: options, locale: english, timeZone: utc)
        XCTAssertEqual(try service.apply(plan), 2)
        let renamed = ["01 2026-03-01 x-Second Report-y.pdf", "02 2026-01-01 x-First-y.txt"]
        XCTAssertEqual(exactNames(in: folder), renamed.sorted())
        XCTAssertEqual(try renamed.map { try inodeNumber(folder.appendingPathComponent($0)) }, inodes)
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(renamed[0])), Data("Second Report.PDF".utf8))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent(renamed[1])), Data("first.Txt".utf8))

        try history.undo()
        XCTAssertEqual(exactNames(in: folder), ["Second Report.PDF", "first.Txt"])
        XCTAssertEqual(try sources.map(inodeNumber), inodes)
        XCTAssertEqual(try Data(contentsOf: sources[0]), Data("Second Report.PDF".utf8))
        XCTAssertEqual(try Data(contentsOf: sources[1]), Data("first.Txt".utf8))
    }

    // MARK: - Helpers

    private func setOwnModificationTime(seconds: Int, of url: URL) throws {
        var times = [timespec(tv_sec: seconds, tv_nsec: 0), timespec(tv_sec: seconds, tv_nsec: 0)]
        guard utimensat(AT_FDCWD, url.path, &times, AT_SYMLINK_NOFOLLOW) == 0 else {
            throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
        }
    }

    /// Files with their own name as content, in the given order.
    @discardableResult
    private func make(_ names: [String], in folder: URL) throws -> [URL] {
        try names.map { name in
            let url = folder.appendingPathComponent(name)
            try Data(name.utf8).write(to: url, options: .withoutOverwriting)
            return url
        }
    }

    private func setModificationDate(_ date: Date, of url: URL) throws {
        try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: url.path)
    }

    private func base() throws -> URL {
        let base = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RCBatchRenameOptions-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: base, withIntermediateDirectories: false)
        addTeardownBlock { removeFixture(base) }
        return base
    }

    /// The exact names on disk, sorted, without anything a lookup by name could fold.
    private func exactNames(in folder: URL) -> [String] {
        ((try? FileManager.default.contentsOfDirectory(atPath: folder.path)) ?? []).sorted()
    }

    private func inodeNumber(_ url: URL) throws -> UInt64 {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return UInt64(info.st_ino)
    }
}
