import Darwin
import Foundation
import XCTest
@testable import RangeCommander

/// #278: a copy, move or paste checks each source a constant number of times, however many items are
/// selected, and still refuses a source or a target that is replaced while it runs. Only disposable
/// folders and an isolated Trash are used. A move to another volume is simulated by `EXDEV`.
@MainActor
final class LargeSelectionTests: XCTestCase {
    private enum Mode: CaseIterable, Sendable {
        case copy, copyReplace, copyMarked, move, moveReplace, volumeMove, volumeReplace

        var isMove: Bool { [.move, .moveReplace, .volumeMove, .volumeReplace].contains(self) }
        var isVolumeMove: Bool { self == .volumeMove || self == .volumeReplace }
        var replaces: Bool { [.copyReplace, .moveReplace, .volumeReplace].contains(self) }
        /// Reported for the first item before anything else happens to the second one.
        var event: String {
            switch self {
            case .copy: "afterCopyData"
            case .copyReplace, .copyMarked: "stagingPrepared"
            case .move: "afterMove"
            case .moveReplace: "exchangePublished"
            case .volumeMove, .volumeReplace: "beforeVolumeCopy"
            }
        }
    }

    // MARK: The number of checks

    func testIdentityChecksGrowLinearlyWithTheSelection() async throws {
        for mode in Mode.allCases {
            for bindsSources in [true, false] {
                var totals: [Int] = []
                for count in [60, 120] {
                    let f = try fixture(files: count, occupied: mode.replaces)
                    let checked = Log<String>(), events = Log<String>()
                    let failure = await run(mode, f, bindsSources: bindsSources, events: events,
                                            prepare: { $0.sourceChecked = { checked.add($0.path) } })
                    XCTAssertNil(failure, "\(mode)")
                    XCTAssertEqual(try f.contents(of: f.target), f.newContents, "\(mode)")
                    XCTAssertEqual(events.values.filter { $0 == mode.event }.count, count, "\(mode)")
                    let perSource = Dictionary(grouping: checked.values, by: { $0 }).mapValues(\.count)
                    XCTAssertEqual(perSource.count, count, "\(mode): every source is checked")
                    XCTAssertEqual(Set(perSource.values).count, 1, "\(mode): every source is checked equally often")
                    totals.append(checked.values.count)
                }
                XCTAssertEqual(totals[1], 2 * totals[0], "\(mode): twice as many sources need twice as many checks")
            }
        }
    }

    func testOverlapCheckOfAPasteGrowsLinearlyWithTheSelection() {
        let counts = [500, 1_000].map { count in
            var compared = 0
            let paths = (0..<count).map { "/Users/someone/Documents/folder/file \($0)" }
            XCTAssertFalse(paths.containsPathBelowAnother { compared += 1 })
            return compared
        }
        XCTAssertGreaterThan(counts[0], 0)
        XCTAssertEqual(counts[1], 2 * counts[0])
    }

    // MARK: The same overlaps as before

    func testOverlapsAreTheSameAsOfEveryPair() {
        let paths = [
            "", "/", "//", "/a", "/a/", "/ab", "/a/b", "/a/b/", "/a//b", "/a/b/c", "/A", "/A/b", "relative", "relative/x",
            "/\u{301}x", "/a/\u{301}b", "/a/\u{301}b/c", "/a\u{301}", "/a\u{301}/b", "/\u{E1}/b",
            // One name in both Unicode forms, also twice in one path.
            "/caf\u{E9}", "/cafe\u{301}", "/caf\u{E9}/x", "/cafe\u{301}/x", "/caf\u{E9}/cafe\u{301}", "/cafe\u{301}/caf\u{E9}/x",
            // The mark U+0600 joins the slash after it, so only the same scalars match there.
            "/x\u{600}", "/x\u{600}/y", "/\u{E9}\u{600}", "/e\u{301}\u{600}", "/\u{E9}\u{600}/y", "/e\u{301}\u{600}/y",
        ]
        func everyPair(_ paths: [String]) -> Bool {
            paths.indices.contains { first in
                paths.indices.contains { $0 != first && paths[$0].isPath(below: paths[first]) }
            }
        }
        var overlaps = 0, different: [[String]] = []
        func compare(_ selection: [String]) {
            let expected = everyPair(selection)
            if expected { overlaps += 1 }
            if selection.containsPathBelowAnother() != expected { different.append(selection) }
        }
        compare([])
        for first in paths {
            compare([first])
            for second in paths {
                compare([first, second])
                for third in paths { compare([first, second, third]) }
            }
        }
        XCTAssertGreaterThan(overlaps, 0)
        XCTAssertEqual(different.count, 0, "\(different.prefix(5))")

        XCTAssertFalse(["/a", "/ab"].containsPathBelowAnother())
        XCTAssertFalse(["/a", "/A/b"].containsPathBelowAnother(), "Case is significant")
        XCTAssertFalse(["/a", "/a"].containsPathBelowAnother(), "Equal paths are not below each other")
        XCTAssertTrue(["/caf\u{E9}", "/cafe\u{301}/x"].containsPathBelowAnother())
        XCTAssertFalse(["/\u{E9}\u{600}", "/e\u{301}\u{600}/y"].containsPathBelowAnother())
    }

    /// Paste and drop refuse a folder with an item inside it, and name the same item as before.
    func testPasteAndDropNameTheFirstItemInsideASelectedFolder() throws {
        let f = try fixture(files: 2)
        let folders = ["outer", "outer2"].map { f.source.appendingPathComponent($0, isDirectory: true) }
        let inner = folders.map { $0.appendingPathComponent("inner") }
        for (folder, item) in zip(folders, inner) {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            try Data().write(to: item)
        }
        let endpoint = FileTableDropEndpoint(panelID: .right, tabID: UUID(), directory: f.target, capability: .localFilesystem)
        for (urls, name) in [(f.sources + folders, nil), (folders + [inner[1]], "inner"), ([inner[0]] + f.sources + folders, "inner")] {
            let refusal = FileDropPlanner.transferRefusal(urls: urls, identities: try identities(urls),
                                                          targetDirectory: f.target, allowSameParent: false)
            XCTAssertEqual(refusal, name.map { .overlapping($0) })
            XCTAssertEqual(ExternalFileDropPlanner.makeRequest(urls: urls, target: endpoint, targetDirectory: f.target) == nil,
                           name != nil)
        }
    }

    // MARK: Items that are replaced during the operation

    func testSourceReplacedBeforeItsTurnIsRefused() async throws {
        for mode in Mode.allCases {
            for change in Change.allCases {
                let f = try fixture(files: 3, occupied: mode.replaces, separatesLast: true), before = try f.tree()
                let once = Once(), last = f.sources[2]
                // The third source changes while the first one is processed.
                let replace: @Sendable () -> Void = { if once.claim() { change.apply(to: last, in: f) } }
                let failure = await run(mode, f, atEvent: mode.event, replace)
                XCTAssertTrue(once.isClaimed, "\(mode) \(change)")
                assertChanged(failure, last, "\(mode) \(change)")
                change.revert(last, in: f)
                XCTAssertEqual(try f.tree(), before, "\(mode) \(change): everything is back")
            }
        }
    }

    /// The question belongs to the item itself, so its source is checked again after the answer.
    func testSourceReplacedWhileItsQuestionIsOpenIsRefused() async throws {
        for mode in Mode.allCases where mode.replaces {
            let f = try fixture(files: 1, occupied: true), before = try f.tree(), source = f.sources[0]
            let failure = await run(mode, f, whileAsking: { Change.otherItem.apply(to: source, in: f) })
            assertChanged(failure, source, "\(mode)")
            Change.otherItem.revert(source, in: f)
            XCTAssertEqual(try f.tree(), before, "\(mode)")
        }
    }

    func testReplacedTargetFolderIsRefused() async throws {
        for mode in Mode.allCases {
            let f = try fixture(files: 3, occupied: mode.replaces), once = Once()
            let replace: @Sendable () -> Void = {
                guard once.claim() else { return }
                XCTAssertEqual(rename(f.target.path, f.aside.path), 0)
                XCTAssertEqual(mkdir(f.target.path, 0o755), 0)
            }
            let failure = await run(mode, f, atEvent: mode.event, replace, whileAsking: mode == .moveReplace ? replace : nil)
            XCTAssertTrue(once.isClaimed, "\(mode)")
            XCTAssertNotNil(failure, "\(mode)")
            XCTAssertEqual(try f.contents(of: f.target), [:], "\(mode): nothing is written to the other folder")
            // A renamed item may stay in the folder that was moved away, but it is never lost.
            for (index, source) in f.sources.enumerated() {
                let places = [source, f.aside.appendingPathComponent(source.lastPathComponent)]
                XCTAssertTrue(places.contains { (try? String(contentsOf: $0, encoding: .utf8)) == "new \(index)" }, "\(mode) \(index)")
                if index > 0 || mode != .move { XCTAssertEqual(try String(contentsOf: source, encoding: .utf8), "new \(index)", "\(mode)") }
            }
        }
    }

    /// Skipped items are not among the copied ones, so the source of each replaced original has to be
    /// found by the item and not by its position.
    func testSourceIsCheckedBeforeItsReplacedOriginalGoesToTheTrash() async throws {
        let f = try fixture(files: 4, occupied: true), before = try f.tree()
        let sources = f.sources, once = Once(), events = Log<String>()
        let failure = await run(.copyReplace, f, skipping: [0], events: events, prepare: { calls in
            let trash = calls.trash
            calls.trash = {
                if once.claim() { Change.otherItem.apply(to: sources[3], in: f) }
                return try trash($0)
            }
        })
        XCTAssertTrue(once.isClaimed)
        XCTAssertEqual(events.values.filter { $0 == "skipped" }.count, 1)
        // The last one: a check by position would never reach it.
        assertChanged(failure, sources[3], "The last source changed after the first original went to the Trash")
        Change.otherItem.revert(sources[3], in: f)
        XCTAssertEqual(try f.tree(), before, "The original is back from the Trash too")
    }

    func testSourceReplacedBeforeTheStartChangesNothing() async throws {
        for mode in Mode.allCases {
            let f = try fixture(files: 3, occupied: mode.replaces), last = f.sources[2]
            let expected = try identities(f.sources), events = Log<String>()
            Change.otherItem.apply(to: last, in: f)
            let before = try f.tree()
            let failure = await run(mode, f, expected: expected, events: events, whileAsking: { events.add("question") })
            assertChanged(failure, last, "\(mode)")
            XCTAssertEqual(events.values, [], "\(mode): refused before the first item")
            XCTAssertEqual(try f.tree(), before, "\(mode)")
        }
    }

    // MARK: Helpers

    private struct Fixture: Sendable {
        let root: URL, sources: [URL]
        var source: URL { root.appendingPathComponent("source", isDirectory: true) }
        /// The last source is here if a test asks for it.
        var other: URL { root.appendingPathComponent("other", isDirectory: true) }
        var target: URL { root.appendingPathComponent("target", isDirectory: true) }
        /// Where a test moves what it replaces.
        var aside: URL { root.appendingPathComponent("aside") }
        var newContents: [String: String] {
            Dictionary(uniqueKeysWithValues: sources.enumerated().map { ($1.lastPathComponent, "new \($0)") })
        }

        func contents(of folder: URL) throws -> [String: String] {
            let names = try FileManager.default.contentsOfDirectory(atPath: folder.path)
            return try Dictionary(uniqueKeysWithValues: names.map {
                ($0, try String(contentsOf: folder.appendingPathComponent($0), encoding: .utf8))
            })
        }

        /// The contents and identity of every file in these folders, also of hidden ones.
        func tree() throws -> [String: String] {
            var tree: [String: String] = [:]
            for folder in [source, other, target] {
                for (name, text) in try contents(of: folder) {
                    let item = folder.appendingPathComponent(name)
                    // A move to another volume copies, but it never replaces a source before it succeeds.
                    tree[folder.lastPathComponent + "/" + name] = "\(try FileObjectIdentity.capture(at: item).inode) \(text)"
                }
            }
            return tree
        }
    }

    private enum Change: CaseIterable, Sendable {
        /// Another file gets the name of the source.
        case otherItem
        /// The source stays the same file, but its folder becomes a link. It has to be in its own folder.
        case linkInPath

        func apply(to source: URL, in f: Fixture) {
            let folder = source.deletingLastPathComponent().path
            switch self {
            case .otherItem:
                XCTAssertEqual(rename(source.path, f.aside.path), 0)
                XCTAssertNoThrow(try Data("foreign".utf8).write(to: source, options: .withoutOverwriting))
            case .linkInPath:
                XCTAssertEqual(rename(folder, f.aside.path), 0)
                XCTAssertEqual(symlink(f.aside.path, folder), 0)
            }
        }

        /// Also proves that the foreign item stayed as it was.
        func revert(_ source: URL, in f: Fixture) {
            let folder = source.deletingLastPathComponent().path
            switch self {
            case .otherItem:
                XCTAssertEqual(try? String(contentsOf: source, encoding: .utf8), "foreign")
                XCTAssertEqual(rename(f.aside.path, source.path), 0)
            case .linkInPath:
                XCTAssertEqual(unlink(folder), 0)
                XCTAssertEqual(rename(f.aside.path, folder), 0)
            }
        }
    }

    private func fixture(files: Int, occupied: Bool = false, separatesLast: Bool = false) throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RangeCommanderLargeSelection-\(UUID().uuidString)", isDirectory: true)
        let physical = FileDropPlanner.physicalSystemAliasURL(root)
        addTeardownBlock { try? FileManager.default.removeItem(at: physical) }
        let source = physical.appendingPathComponent("source", isDirectory: true)
        let other = physical.appendingPathComponent("other", isDirectory: true)
        let f = Fixture(root: physical, sources: (0..<files).map {
            (separatesLast && $0 == files - 1 ? other : source).appendingPathComponent("file \($0)")
        })
        for folder in [f.source, f.other, f.target] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        for (index, url) in f.sources.enumerated() {
            try Data("new \(index)".utf8).write(to: url)
            if occupied { try Data("old \(index)".utf8).write(to: f.target.appendingPathComponent(url.lastPathComponent)) }
        }
        return f
    }

    private func identities(_ urls: [URL]) throws -> [FileObjectIdentity] { try urls.map { try .capture(at: $0) } }

    /// Runs the engine on all sources with the identities that they have now, and returns its error.
    private func run(_ mode: Mode, _ f: Fixture, bindsSources: Bool = true, expected: [FileObjectIdentity]? = nil,
                     skipping skipped: Set<Int> = [], events: Log<String>? = nil,
                     atEvent event: String = "", _ action: (@Sendable () -> Void)? = nil,
                     whileAsking: (@Sendable () -> Void)? = nil,
                     prepare: (inout FileOperationCalls) -> Void = { _ in }) async -> Error? {
        var calls = isolatedTrashCalls()
        if mode.isVolumeMove {
            // The engine passes "/var" or "/private/var".
            @Sendable func isIn(_ folder: URL, _ path: String) -> Bool {
                FileDropPlanner.physicalSystemAliasURL(URL(exactPath: path)).path.isPath(below: folder.path)
            }
            let isSource: @Sendable (String) -> Bool = { isIn(f.source, $0) || isIn(f.other, $0) }
            // Only between the two folders, so that hidden folders inside the target still work.
            calls.renameExclusively = { from, name, to, newName in
                if isSource(name), isIn(f.target, newName) { return EXDEV }
                return renameatx_np(from, name, to, newName, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
            }
            calls.swap = { isSource($0.path) ? EXDEV : FileOperationEngine.swap($0, $1) }
            calls.flush = { _, _ in 0 }
        }
        prepare(&calls)
        // By name, because the engine passes "/var" or "/private/var".
        let skippedNames = Set(skipped.map { f.sources[$0].lastPathComponent })
        let resolver: CopyConflictResolver = { source, _ in
            whileAsking?()
            let isSkipped = skippedNames.contains(source.lastPathComponent)
            if isSkipped { events?.add("skipped") }
            return CopyConflictDecision(choice: isSkipped ? .skip : .replace)
        }
        let fault: FileOperationFault = { name, _, _ in
            events?.add(name)
            if name == event { action?() }
        }
        do {
            let sources = bindsSources ? try expected ?? identities(f.sources) : nil
            let target = try FileObjectIdentity.capture(at: f.target)
            if mode.isMove {
                _ = try await FileOperationEngine.move(
                    f.sources, to: f.target, progress: { _ in }, resolveConflict: mode.replaces ? resolver : nil,
                    expectedSourceIdentities: sources, expectedTargetIdentity: target, calls: calls, fault: fault)
            } else {
                let quarantine = mode == .copyMarked ? FileQuarantine(value: Data("0083;00000000;RangeCommanderTests;".utf8)) : nil
                _ = try await FileOperationEngine.copy(
                    f.sources, to: f.target, quarantine: quarantine, progress: { _ in },
                    resolveConflict: mode.replaces ? resolver : nil,
                    expectedTargetIdentity: target, expectedSourceIdentities: sources, calls: calls, fault: fault)
            }
            return nil
        } catch { return error }
    }

    private func assertChanged(_ error: Error?, _ item: URL, _ message: String, line: UInt = #line) {
        XCTAssertEqual(error?.localizedDescription, FileManagerError.itemChangedSinceOperation(item).localizedDescription,
                       message, line: line)
        if let failure = error as? LocalCopyExecutionFailure { XCTAssertEqual(failure.disposition, .clean, message, line: line) }
    }

    private final class Log<Value: Sendable>: @unchecked Sendable {
        private let lock = NSLock()
        private var storage: [Value] = []
        var values: [Value] { lock.withLock { storage } }
        func add(_ value: Value) { lock.withLock { storage.append(value) } }
    }

    private final class Once: @unchecked Sendable {
        private let lock = NSLock()
        private var claimed = false
        var isClaimed: Bool { lock.withLock { claimed } }
        func claim() -> Bool { lock.withLock { defer { claimed = true }; return !claimed } }
    }
}
