import AppKit
import Darwin
import Foundation
import XCTest
@testable import RangeCommander

/// A move to an occupied name. Nothing here can reach the real Trash, clipboard or a dialog.
@MainActor
final class MoveConflictTests: XCTestCase {
    /// Replace exchanges the source and the destination directly, so this must work for every kind.
    func testSwapWorksBetweenIndependentFolders() throws {
        let kinds = ["file", "folder", "link"]
        for first in kinds {
            for second in kinds {
                let root = fixtureParent.appendingPathComponent("RCMove-\(UUID())")
                addTeardownBlock { removeFixture(root) }
                // Neither folder contains the other one, and they have different parents.
                let items = ["a/source", "b/c/target"].map { root.appendingPathComponent($0).appendingPathComponent("item") }
                for (item, kind) in zip(items, [first, second]) {
                    try FileManager.default.createDirectory(at: item.deletingLastPathComponent(), withIntermediateDirectories: true)
                    switch kind {
                    case "file": try Data(item.path.utf8).write(to: item)
                    case "folder":
                        try FileManager.default.createDirectory(at: item, withIntermediateDirectories: false)
                        try Data(item.path.utf8).write(to: item.appendingPathComponent("child"))
                    default: XCTAssertEqual(symlink("missing " + item.path, item.path), 0)
                    }
                }
                func describe(_ item: URL) throws -> String {
                    var info = stat()
                    guard lstat(item.path, &info) == 0 else { throw POSIXError(.ENOENT) }
                    let contents = switch info.st_mode & S_IFMT {
                    case S_IFREG: try String(contentsOf: item, encoding: .utf8)
                    case S_IFDIR: try String(contentsOf: item.appendingPathComponent("child"), encoding: .utf8)
                        + "\(try listedNames(atPath: item.path))"
                    default: try FileManager.default.destinationOfSymbolicLink(atPath: item.path)
                    }
                    return "\(info.st_mode & S_IFMT) \(contents)"
                }
                let identities = try items.map { try FileObjectIdentity.capture(at: $0) }, before = try items.map(describe)
                XCTAssertEqual(FileOperationEngine.swap(items[0], items[1]), 0, "\(first) and \(second)")
                XCTAssertTrue(identities[0].matches(at: items[1]) && identities[1].matches(at: items[0]), "\(first) and \(second)")
                XCTAssertEqual(try items.map(describe), before.reversed(), "\(first) and \(second)")
                for item in items { XCTAssertEqual(try listedNames(atPath: item.deletingLastPathComponent().path), ["item"]) }
            }
        }
    }

    /// A copy also gets the lock, so afterwards neither the source nor the copy could be removed.
    func testLockedSourceWithoutExclusiveRenameStaysUnchanged() async throws {
        for choice in [CopyConflictChoice.replace, .keepBoth] {
            let f = try MoveFixture(in: base(), .copying)
            try f.put("source/item", .file, "moved")
            try f.put("target/item", .file, "original")
            XCTAssertEqual(lchflags(f.url("source/item").path, UInt32(UF_IMMUTABLE)), 0)
            let before = try f.state()
            let error = await f.error { try await f.move(["item"], choice) }
            XCTAssertEqual(text(error), text(FileManagerError.moveFailed(f.url("source/item"), EPERM)), "\(choice)")
            XCTAssertEqual(try f.state(), before, "\(choice)")
            XCTAssertFalse(f.history.canUndo)
            XCTAssertEqual(f.hooks.count("swap") + f.hooks.count("rename"), 1, "\(choice): \(f.hooks.log)")
        }
    }

    /// The copied M also keeps its lock in Undo, which must stop before anything changes.
    func testLockedItemIsRefusedBeforeAnythingChanges() async throws {
        for mode in [MoveMode.noExchange, .copying] {
            for choice in [CopyConflictChoice.replace, .keepBoth] {
                for flag in [UF_IMMUTABLE, UF_APPEND] {
                    let description = "\(mode) \(choice) \(flag)", place = choice == .replace ? "target/item" : "target/item (2)"
                    let f = try fixture(mode)
                    try await f.move(["item"], choice)
                    XCTAssertEqual(lchflags(f.url(place).path, UInt32(flag)), 0)
                    let before = try f.state()
                    f.hooks.reset()
                    let progress = UndoProgress(paths: [], total: 1, publish: { _, _ in }), item = try f.history.takeUndo()
                    let error = await f.error { try item.action(progress) }
                    XCTAssertEqual(text(error), text(FileManagerError.moveFailed(f.url(place), EPERM)), description)
                    XCTAssertNil(progress.attempted, "The item must stay untouched, so that Undo can be repeated")
                    XCTAssertEqual(try f.state(), before, description)
                    XCTAssertEqual(f.hooks.log, [], description)
                }
            }
            let f = try fixture(mode)
            XCTAssertEqual(lchflags(f.url("source/item").path, UInt32(UF_APPEND)), 0)
            let before = try f.state()
            let error = await f.error { try await f.move(["item"], .replace) }
            XCTAssertEqual(text(error), text(FileManagerError.moveFailed(f.url("source/item"), EPERM)), "\(mode)")
            XCTAssertEqual(try f.state(), before)
            XCTAssertEqual(f.hooks.log, ["exchangeStarting 1", "swap 1"])
        }
    }

    /// One locked item stops Undo of the whole batch before anything changes, so it can be repeated.
    func testLockedItemStopsUndoOfABatchBeforeItStarts() async throws {
        for mode in MoveMode.allCases {
            for (choice, place) in [(CopyConflictChoice.replace, "target/other"), (.replace, "trash/other"),
                                    (.keepBoth, "target/other (2)")] {
                let description = "\(mode) \(choice) \(place)", f = try batch(mode), before = try f.state()
                try await f.move(batchNames, choice)
                let afterMove = try f.state(), item = try f.history.takeUndo()
                XCTAssertEqual(lchflags(f.url(place).path, UInt32(UF_IMMUTABLE)), 0)
                let locked = try f.state()
                XCTAssertNotEqual(locked, afterMove, description)
                f.hooks.reset()
                let progress = UndoProgress(paths: item.paths, total: item.total, publish: { _, _ in })
                let error = await f.error { try item.action(progress) }
                let state = try f.state()
                XCTAssertEqual(text(error), text(FileManagerError.moveFailed(f.url(place), EPERM)), description)
                XCTAssertEqual(progress.completed, [], description)
                XCTAssertNil(progress.attempted, description)
                XCTAssertEqual(f.hooks.log, [], description)
                XCTAssertEqual(state, locked, description)
                // Without the fix, the items are no longer where the second Undo expects them.
                guard state == locked else { continue }
                XCTAssertEqual(lchflags(f.url(place).path, 0), 0)
                XCTAssertEqual(try f.state(), afterMove, description)
                f.history.restoreUndo(item)
                try f.history.undo()
                try f.assertState(before, description)
            }
        }
    }

    // MARK: Every choice

    func testReplaceKeepBothAndUndo() async throws {
        let kinds = [ExchangeItem.file, .emptyFile, .folder, .link]
        for mode in MoveMode.allCases {
            for old in kinds {
                for new in kinds {
                    try await verifyMoveAndUndo(.replace, in: base(), mode, old, new)
                }
                try await verifyMoveAndUndo(.keepBoth, in: base(), mode, .file, old)
            }
        }
    }

    /// A name in another letter case or Unicode form leads to the same item.
    func testNamesInAnotherForm() async throws {
        let name = "žluťoučký kůň"
        let forms = [name.precomposedStringWithCanonicalMapping, name.decomposedStringWithCanonicalMapping]
        for mode in MoveMode.allCases {
            for kind in [ExchangeItem.file, .emptyFile, .folder] {
                for (new, old) in [("ITEM", "Item"), (forms[0], forms[1]), (forms[1], forms[0])] {
                    let description = "\(mode) \(kind) \(new) \(new.utf8.count)"
                    let f = try MoveFixture(in: base(), mode)
                    XCTAssertEqual(pathconf(f.root.path, _PC_CASE_SENSITIVE), 0)
                    try f.put("source/" + new, kind, "moved")
                    try f.put("target/" + old, kind, "original")
                    func bytes(_ folder: String) throws -> [[UInt8]] { try listedNames(atPath: f.url(folder).path).map { Array($0.utf8) } }
                    let before = try f.state(), isASCII = new == "ITEM"
                    XCTAssertEqual(before.count, 2, "\(before)")
                    try await f.move([new], .replace)
                    XCTAssertEqual(try bytes("source"), [], description)
                    XCTAssertEqual(try bytes("target").count, 1, description)
                    // Swift compares names in both Unicode forms as equal, but the letter case must match.
                    XCTAssertEqual(try listedNames(atPath: f.url("target").path), [old], description)
                    if isASCII || mode == .real { XCTAssertEqual(try bytes("target"), [Array(old.utf8)], description) }
                    try f.history.undo()
                    XCTAssertEqual(try listedNames(atPath: f.url("source").path), [new], description)
                    XCTAssertEqual(try listedNames(atPath: f.url("target").path), [old], description)
                    if isASCII || mode == .real { XCTAssertEqual(try bytes("target"), [Array(old.utf8)], description) }
                    // Foundation paths use the decomposed form, so the source always returns in it.
                    XCTAssertEqual(try bytes("source"), [Array(isASCII ? new.utf8 : forms[1].utf8)], description)
                    func values(_ state: [String: String]) -> [String] {
                        state.values.map { mode == .copying ? $0.components(separatedBy: " inode ")[0] : $0 }.sorted()
                    }
                    XCTAssertEqual(try values(f.state()), values(before), description)
                }
            }
        }
    }

    func testEveryChoiceInABatch() async throws {
        let outcomes: [(CopyConflictChoice, CopyItemResult.Outcome)] = [(.skip, .skipped), (.keepBoth, .keptBoth), (.replace, .replaced)]
        for mode in MoveMode.allCases {
            for (choice, outcome) in outcomes {
                for applyToRemaining in [false, true] {
                    let description = "\(mode) \(choice) \(applyToRemaining)"
                    let f = try fixture(mode, also: "other")
                    let before = try f.state()
                    let questions = MoveQuestions(applyToRemaining ? [choice] : [choice, choice], applyToRemaining: applyToRemaining)
                    let results = try await f.move(["first", "item", "other"], resolve: questions.resolver)
                    let asked = ["item", "other"].map { name in ["source/", "target/"].map { physicalPath(f.url($0 + name)) } }
                    XCTAssertEqual(questions.asked, applyToRemaining ? [asked[0]] : asked, description)
                    XCTAssertEqual(results.map(\.outcome), [.moved, outcome, outcome], description)
                    XCTAssertEqual(results.map(\.source.lastPathComponent), ["first", "item", "other"], description)
                    XCTAssertEqual(results.map(\.destination.lastPathComponent),
                                   ["first"] + (choice == .keepBoth ? ["item (2)", "other (2)"] : ["item", "other"]), description)
                    var moved = ["source/first": "target/first"]
                    for name in ["item", "other"] where choice != .skip {
                        moved["source/" + name] = "target/" + name + (choice == .keepBoth ? " (2)" : "")
                        if choice == .replace { moved["target/" + name] = "trash/" + name }
                    }
                    try f.assertState(before, moved: moved, description)
                    XCTAssertEqual(f.hooks.count("trash"), choice == .replace ? 2 : 0, description)
                    try f.history.undo()
                    try f.assertState(before, description)
                }
            }
            let f = try fixture(mode, also: "other")
            let before = try f.state()
            let results = try await f.move(["item", "other"], .skip)
            XCTAssertEqual(results.map(\.outcome), [.skipped, .skipped])
            XCTAssertFalse(f.history.canUndo, "Nothing moved")
            try f.assertState(before, inodes: true)
        }
    }

    func testDifferentChoicesInOneBatch() async throws {
        let outcomes: [CopyConflictChoice: CopyItemResult.Outcome] = [.skip: .skipped, .keepBoth: .keptBoth, .replace: .replaced]
        for mode in MoveMode.allCases {
            for choices in [[CopyConflictChoice.replace, .keepBoth, .skip], [.keepBoth, .skip, .replace], [.skip, .replace, .keepBoth]] {
                let description = "\(mode) \(choices)", names = ["item", "other", "third"]
                let f = try fixture(mode, also: "other")
                try f.put("source/third", .folder, "third moved")
                try f.put("target/third", .folder, "third original")
                let before = try f.state(), questions = MoveQuestions(choices)
                let results = try await f.move(["first"] + names + ["next"], resolve: questions.resolver)
                XCTAssertEqual(questions.asked, names.map { name in ["source/", "target/"].map { physicalPath(f.url($0 + name)) } })
                XCTAssertEqual(results.map(\.outcome), [.moved] + choices.compactMap { outcomes[$0] } + [.moved], description)
                XCTAssertEqual(results.map(\.source.lastPathComponent), ["first"] + names + ["next"], description)
                var moved = ["source/first": "target/first", "source/next": "target/next"]
                for (name, choice) in zip(names, choices) where choice != .skip {
                    moved["source/" + name] = "target/" + name + (choice == .keepBoth ? " (2)" : "")
                    if choice == .replace { moved["target/" + name] = "trash/" + name }
                }
                try f.assertState(before, moved: moved, description)
                XCTAssertEqual(f.hooks.count("trash"), 1, description)
                try f.history.undo()
                try f.assertState(before, description)
            }
        }
    }

    /// The user pauses the move while the question is open. After the pause, both items are checked again.
    func testPausedMoveWaitsBeforeItsNextChange() async throws {
        for mode in MoveMode.allCases {
            for choice in [CopyConflictChoice.replace, .keepBoth] {
                for ending in ["resumed", "cancelled", "changed"] {
                    let description = "\(mode) \(choice) \(ending)", f = try fixture(mode)
                    let before = try f.state(), paused = expectation(description: description)
                    let control = LocalTransferControl { paused.fulfill() }
                    let task = Task {
                        try await LocalTransferControl.$current.withValue(control) {
                            try await f.move(["first", "item"], resolve: { _, _ in
                                control.pause()
                                return CopyConflictDecision(choice: choice)
                            })
                        }
                    }
                    defer { control.resume(); task.cancel() }
                    await fulfillment(of: [paused], timeout: 10)
                    try f.assertState(before, moved: ["source/first": "target/first"], "\(description): paused")
                    switch ending {
                    case "cancelled": task.cancel()
                    case "changed":
                        change(f.url("source/item"), replacing: true, in: f.root)
                        control.resume()
                    default: control.resume()
                    }
                    let error = await f.error { _ = try await task.value }
                    switch ending {
                    case "cancelled":
                        XCTAssertTrue(error is CancellationError, "\(description): \(text(error))")
                        try f.assertState(before, description)
                    case "changed":
                        XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(f.url("source/item"))), description)
                        try f.assertState(before, foreign: ["source/item": foreignContents], description)
                    default:
                        XCTAssertNil(error, "\(description): \(text(error))")
                        var moved = ["source/first": "target/first", "source/item": "target/item (2)"]
                        if choice == .replace { moved.merge(["source/item": "target/item", "target/item": "trash/item"]) { $1 } }
                        try f.assertState(before, moved: moved, description)
                        try f.history.undo()
                        try f.assertState(before, description)
                    }
                    XCTAssertEqual(f.hooks.count("trash"), ending == "resumed" && choice == .replace ? 1 : 0, description)
                    XCTAssertFalse(f.history.canUndo, description)
                }
            }
        }
    }

    func testComposedSourceName() async throws {
        for mode in MoveMode.allCases {
            for kind in [ExchangeItem.file, .emptyFile, .folder] {
                for choice in [CopyConflictChoice.replace, .keepBoth] {
                    try await verifyComposedSource(choice, in: base(), mode, kind)
                }
            }
        }
    }

    /// Cancel rolls back the whole operation, and its error stays a plain cancellation.
    func testCancelReturnsEverything() async throws {
        for mode in MoveMode.allCases {
            for choices in [[CopyConflictChoice.cancel], [.replace, .cancel], [.keepBoth, .cancel], [.skip, .cancel]] {
                let f = try fixture(mode, also: "other")
                let before = try f.state(), questions = MoveQuestions(choices)
                let error = await f.error { try await f.move(["first", "item", "other"], resolve: questions.resolver) }
                XCTAssertTrue(error is CancellationError, "\(mode) \(choices): \(text(error))")
                XCTAssertEqual(questions.asked.count, choices.count)
                try f.assertState(before, "\(mode) \(choices)")
                XCTAssertEqual(f.hooks.count("trash"), 0)
                XCTAssertFalse(f.history.canUndo)
            }
            let events = switch mode {
            case .real: ["exchangeStarting", "exchangePublished", "exchangeSetAside"]
            case .noExchange: ["exchangeStarting", "originalSetAside", "publishStarting", "publishPlaced"]
            case .copying: ["exchangeStarting", "originalSetAside", "publishStarting", "publishCopying", "publishPlaced", "sourceCopied"]
            }
            for event in events {
                let f = try fixture(mode)
                let before = try f.state()
                f.hooks.event = { name, _, _ in if name == event { withUnsafeCurrentTask { $0?.cancel() } } }
                let error = await f.error { try await f.move(["first", "item"], .replace) }
                XCTAssertTrue(error is CancellationError, "\(mode) \(event): \(text(error))")
                XCTAssertEqual(f.hooks.count(event) > 0, true, "\(mode) \(event)")
                // After the exchange, the cancellation waits until the item can be returned.
                XCTAssertEqual(f.hooks.count("exchangeReturned"), mode == .real && event != "exchangeStarting" ? 1 : 0, event)
                try f.assertState(before, "\(mode) \(event)")
                XCTAssertEqual(f.hooks.count("trash"), 0)
            }
        }
    }

    func testErrorsAndCancellationReturnBothItems() async throws {
        for mode in MoveMode.allCases {
            for kind in [ExchangeItem.file, .emptyFile, .folder] {
                for choice in [CopyConflictChoice.replace, .keepBoth] {
                    var points = ["beforeMove"]
                    if mode == .copying { points += ["publishStarting", "publishPlaced"] }
                    for point in points { try await verifyInterruptedMove(choice, in: base(), mode, kind, at: point) }
                }
            }
        }
    }

    // MARK: Changes by other apps

    func testItemChangedDuringTheQuestion() async throws {
        for bound in [true, false] {
            for choice in [CopyConflictChoice.skip, .keepBoth, .replace] {
                for (place, replacing) in [("source/item", true), ("source/item", false), ("target/item", true),
                                           ("target/item", false), ("source/next", true)] {
                    let description = "\(bound) \(choice) \(place) \(replacing)"
                    let f = try fixture(.real)
                    let before = try f.state(), once = OnceFlag()
                    let error = await f.error {
                        try await f.move(["first", "item", "next"], bound: bound) { _, _ in
                            if once.claim() { change(f.url(place), replacing: replacing, in: f.root) }
                            return CopyConflictDecision(choice: choice)
                        }
                    }
                    XCTAssertEqual(text(error), text(FileManagerError.itemChangedSinceOperation(f.url(place))), description)
                    try f.assertState(before, foreign: [place: foreignContents], description)
                    XCTAssertFalse(f.history.canUndo)
                }
            }
        }
    }

    /// The answer is already given. The change comes before the last check or even after it.
    func testItemChangedJustBeforeItMoves() async throws {
        for mode in MoveMode.allCases {
            for (place, replacing) in [("source/item", true), ("source/item", false), ("target/item", true), ("target/item", false)] {
                let description = "\(mode) \(place) \(replacing)", changed = FileManagerError.itemChangedSinceOperation
                let f = try fixture(mode)
                let before = try f.state()
                f.hooks.event = { event, _, _ in
                    if event == "exchangeStarting" { change(f.url(place), replacing: replacing, in: f.root) }
                }
                let early = await f.error { try await f.move(["first", "item"], .replace) }
                XCTAssertEqual(text(early), text(changed(f.url(place))), description)
                XCTAssertEqual(f.hooks.count("swap"), 0)
                try f.assertState(before, foreign: [place: foreignContents], description)

                let g = try fixture(mode)
                let start = try g.state()
                g.hooks.call = { step, _, _ in
                    if step == "swap 1" { change(g.url(place), replacing: replacing, in: g.root) }
                    return nil
                }
                let late = await g.error { try await g.move(["first", "item"], .replace) }
                XCTAssertEqual(g.hooks.count("swap"), mode == .real ? 2 : 1, description)
                switch (mode, place) {
                case (.noExchange, "source/item"):
                    // The changed item already has the name, so it stays there and is reported.
                    try g.assertState(start, moved: ["source/item": "target/item", "target/item": "target/hidden/item"],
                                      foreign: ["target/item": foreignContents], description)
                    g.assertReported(late, ["target/item", "target/hidden/item"], cause: changed(g.url("target/item")), description)
                default:
                    // Without an exclusive rename, the original is checked again just before its rename.
                    XCTAssertEqual(text(late), text(changed(g.url(place))), description)
                    try g.assertState(start, foreign: [place: foreignContents], description)
                }

                guard place == "source/item" else { continue }
                let h = try fixture(mode)
                let state = try h.state()
                h.hooks.call = { _, _, to in
                    if to.lastPathComponent == "item (2)" { change(h.url(place), replacing: replacing, in: h.root) }
                    return nil
                }
                let both = await h.error { try await h.move(["first", "item"], .keepBoth) }
                if mode == .copying {
                    XCTAssertEqual(text(both), text(changed(h.url(place))), description)
                    try h.assertState(state, foreign: [place: foreignContents], description)
                } else {
                    try h.assertState(state, moved: [place: "target/item (2)"], foreign: ["target/item (2)": foreignContents], description)
                    h.assertReported(both, ["target/item (2)"], cause: changed(h.url("target/item (2)")), description)
                }
            }
        }
    }

    /// The other app takes the name after every check, just before the system call.
    func testForeignItemIsNeverReplaced() async throws {
        for mode in MoveMode.allCases {
            for foreign in ForeignItem.allCases {
                let description = "\(mode) \(foreign)"
                let f = try fixture(mode)
                let before = try f.state(), once = OnceFlag()
                f.hooks.call = { _, _, to in
                    if to.lastPathComponent == "item (2)", once.claim() { foreign.put(at: to) }
                    return nil
                }
                let both = await f.error { try await f.move(["first", "item"], .keepBoth) }
                XCTAssertEqual(text(both), text(FileManagerError.destinationExists(f.url("target/item (2)"))), description)
                try f.assertState(before, foreign: ["target/item (2)": foreign.state(in: f)], description)

                let g = try fixture(mode)
                let start = try g.state(), taken = OnceFlag()
                g.hooks.call = { _, _, to in
                    if to.deletingLastPathComponent().lastPathComponent.hasPrefix(".range-commander-recovery-"), taken.claim() {
                        foreign.put(at: to)
                    }
                    return nil
                }
                let replace = await g.error { try await g.move(["first", "item"], .replace) }
                XCTAssertTrue(taken.isClaimed, description)
                try g.assertState(start, foreign: ["target/hidden/item": foreign.state(in: g)], description)
                let notMoved = FileManagerError.moveFailed(g.url("target/item"), EEXIST)
                if mode == .real {
                    XCTAssertEqual(g.hooks.count("swap"), 2, "The items are exchanged back")
                    g.assertReported(replace, ["target/hidden"], disposition: .partialUncertain, cause: nil, description)
                    XCTAssertEqual((replace as? LocalCopyExecutionFailure)?.message.hasSuffix("(File exists)"), true, text(replace))
                } else {
                    let changed = FileManagerError.itemChangedSinceOperation(g.url("target/item"))
                    g.assertReported(replace, ["source/item", "target/item", "target/hidden/item"],
                                     cause: mode == .copying ? changed : notMoved, description)
                }
            }
        }
    }

    func testForeignItemAtTheNameOfTheOriginalIsNeverReplaced() async throws {
        for mode in [MoveMode.noExchange, .copying] {
            for kind in [ExchangeItem.file, .folder] {
                for foreign in ForeignItem.allCases { try await verifyForeignBeforeReplace(foreign, in: base(), mode, kind) }
            }
        }
    }

    /// A move to a free name, its rollback and its Undo, without any question.
    func testOrdinaryMoveNeverReplacesAForeignItem() async throws {
        for foreign in ForeignItem.allCases {
            for bound in [true, false] {
                for step in ["move", "rollback", "undo"] {
                    let description = "\(foreign) \(bound) \(step)", taken = step == "move" ? "target/first" : "source/first"
                    let f = try fixture(.real)
                    let before = try f.state(), hooks = f.hooks
                    func move(_ names: [String]) async throws {
                        let sources = names.map { f.url("source/" + $0) }
                        guard bound else { return try await f.operations.moveAsync(sources, to: f.url("target"), progress: { _ in }) }
                        try await f.operations.moveAsync(
                            sources, to: f.url("target"),
                            expectedSourceIdentities: try sources.map { try FileObjectIdentity.capture(at: $0) },
                            expectedTargetIdentity: try FileObjectIdentity.capture(at: f.url("target")), progress: { _ in })
                    }
                    let take: @Sendable () -> Void = {
                        hooks.call = { step, _, to in
                            if step == "rename 1" { foreign.put(at: to) }
                            return nil
                        }
                    }
                    let error: Error?
                    switch step {
                    case "move":
                        take()
                        error = await f.error { try await move(["first"]) }
                    case "undo":
                        try await move(["first"])
                        hooks.reset()
                        take()
                        error = await f.error { try f.history.undo() }
                    default:
                        hooks.event = { event, source, _ in
                            guard event == "beforeMove", source.lastPathComponent == "next" else { return }
                            hooks.reset()
                            take()
                            throw Injected()
                        }
                        error = await f.error { try await move(["first", "next"]) }
                    }
                    XCTAssertEqual(hooks.count("rename"), 1, "\(description): the exclusive rename was not used")
                    XCTAssertEqual(text(error), text(step == "rollback" ? FileManagerError.rollbackFailed(f.url("target/first"))
                        : FileManagerError.destinationExists(f.url(taken))), description)
                    try f.assertState(before, moved: step == "move" ? [:] : ["source/first": "target/first"],
                                      foreign: [taken: foreign.state(in: f)], description)
                }
            }
        }
    }

    /// Another app replaces an item that the batch has already renamed, and a later item fails or is
    /// cancelled. The rollback returns only the item that the move renamed and leaves the foreign one,
    /// with or without fixed identities. The other items get back (#176).
    func testRollbackNeverReturnsAForeignItemAtAMovedName() async throws {
        enum Call: CaseIterable { case plain, resolver, fixed, fixedResolver }
        let names = ["first", "second", "third"]
        for call in Call.allCases {
            for point in ["afterMove", "beforeMove"] {
                for cancels in [false, true] {
                    for foreign in ForeignItem.allCases {
                        let description = "\(call) \(point) cancelled: \(cancels) \(foreign)"
                        let f = try MoveFixture(in: base(), .real)
                        for name in names { try f.put("source/" + name, .file, name) }
                        let aside = f.url("aside/second"), moved = f.url("target/second")
                        try FileManager.default.createDirectory(at: f.url("aside"), withIntermediateDirectories: false)
                        let sources = names.map { f.url("source/" + $0) }
                        let identities = try sources.map { try FileObjectIdentity.capture(at: $0) }
                        let target = try FileObjectIdentity.capture(at: f.url("target"))
                        let before = try f.state(), replaced = OnceFlag()
                        // `point` of "second" or of "third" moves our item away and puts a foreign one in its place.
                        f.hooks.event = { event, source, _ in
                            if event == point, source.lastPathComponent == (point == "afterMove" ? "second" : "third"),
                               replaced.claim() {
                                XCTAssertEqual(rename(moved.path, aside.path), 0, description)
                                foreign.put(at: moved)
                            }
                            guard event == "beforeMove", source.lastPathComponent == "third" else { return }
                            guard cancels else { throw Injected() }
                            withUnsafeCurrentTask { $0?.cancel() }
                        }
                        func run() async throws {
                            switch call {
                            case .plain: try await f.operations.moveAsync(sources, to: f.url("target"), progress: { _ in })
                            case .resolver: _ = try await f.move(names, bound: false, .replace)
                            case .fixed:
                                try await f.operations.moveAsync(
                                    sources, to: f.url("target"), expectedSourceIdentities: identities,
                                    expectedTargetIdentity: target, progress: { _ in })
                            case .fixedResolver: _ = try await f.move(names, .replace)
                            }
                        }
                        let error = await f.error { try await run() }
                        XCTAssertTrue(replaced.isClaimed, description)
                        // The foreign item stays, our item stays where the other app put it, the rest is back.
                        try f.assertState(before, moved: ["source/second": "target/second"],
                                          foreign: ["target/second": foreign.state(in: f)], description)
                        XCTAssertTrue(identities[1].matches(at: aside), description)
                        XCTAssertEqual(try? String(contentsOf: aside, encoding: .utf8), "second", description)
                        XCTAssertFalse(f.history.canUndo, description)
                        // With fixed identities, the check after the rename already finds the foreign item.
                        let isBound = call == .fixed || call == .fixedResolver
                        let cause: Error? = isBound && point == "afterMove" ? FileManagerError.itemChangedSinceOperation(moved)
                            : cancels ? nil : Injected()
                        f.assertReported(error, ["target/second", "source/second"], uncertain: ["source/second"],
                                         cause: cause, description)
                    }
                }
            }
        }
    }

    // MARK: Errors of the system calls

    func testOtherErrorsNeverUseTheFallback() async throws {
        for code in [EIO, EACCES, EPERM, ENOENT, EINVAL] {
            for choice in [CopyConflictChoice.replace, .keepBoth] {
                let f = try fixture(.real)
                let before = try f.state()
                f.hooks.call = { _, _, _ in code }
                let error = await f.error { try await f.move(["item"], choice) }
                XCTAssertEqual(text(error), text(FileManagerError.moveFailed(f.url("source/item"), code)), "\(choice)")
                try f.assertState(before, "\(choice) \(code)")
                XCTAssertEqual(f.hooks.log, choice == .replace ? ["exchangeStarting 1", "swap 1"] : ["rename 1"], "\(code)")
            }
        }
        // The exchange reports an error, but it was really done.
        let f = try fixture(.real)
        let before = try f.state()
        f.hooks.call = { step, first, second in
            XCTAssertEqual(FileOperationEngine.swap(first, second), 0, step)
            return EIO
        }
        let error = await f.error { try await f.move(["item"], .replace) }
        XCTAssertEqual(f.hooks.log, ["exchangeStarting 1", "swap 1"])
        try f.assertState(before, moved: ["source/item": "target/item", "target/item": "source/item"])
        f.assertReported(error, ["source/item", "target/item"], cause: FileManagerError.moveFailed(f.url("source/item"), EIO))
    }

    func testFailureAfterTheExchangeReturnsBothItems() async throws {
        for (failing, renames) in [("exchangePublished 1", 0), ("rename 1", 1), ("exchangeSetAside 1", 2)] {
            for failingReturn in [nil, "swap 2"] + (renames == 2 ? ["rename 2"] : []) {
                let description = "\(failing), \(failingReturn ?? "returned")"
                let f = try fixture(.real)
                let before = try f.state()
                f.hooks.call = { step, _, _ in step == failing || step == failingReturn ? EIO : nil }
                f.hooks.event = { event, _, _ in if event + " 1" == failing { throw Injected() } }
                let error = await f.error { try await f.move(["item"], .replace) }
                let cause: Error = failing == "rename 1" ? FileManagerError.moveFailed(f.url("target/item"), EIO) : Injected()
                XCTAssertEqual(f.hooks.count("rename"), renames, description)
                XCTAssertEqual(f.hooks.count("swap"), failingReturn == "rename 2" ? 1 : 2, description)
                switch failingReturn {
                case "swap 2":
                    try f.assertState(before, moved: ["source/item": "target/item", "target/item": "source/item"],
                                      emptyHidden: true, description)
                    f.assertReported(error, ["source/item", "target/item", "target/hidden"], cause: cause, description)
                case "rename 2":
                    try f.assertState(before, moved: ["source/item": "target/item", "target/item": "target/hidden/item"], description)
                    f.assertReported(error, ["source/item", "target/item", "target/hidden/item"], uncertain: ["source/item"],
                                     cause: cause, description)
                default:
                    XCTAssertEqual(text(error), text(cause), description)
                    try f.assertState(before, description)
                }
            }
        }
        // Another app replaced the moved item, so the items are back but not both are known.
        let f = try fixture(.real)
        var before = try f.state()
        f.hooks.event = { event, _, _ in
            if event == "exchangePublished" { change(f.url("target/item"), replacing: true, in: f.root) }
        }
        let error = await f.error { try await f.move(["item"], .replace) }
        before["source/item"] = nil
        try f.assertState(before, foreign: ["source/item": foreignContents], emptyHidden: true)
        f.assertReported(error, ["source/item", "target/item", "target/hidden"],
                         cause: FileManagerError.itemChangedSinceOperation(f.url("source/item")))
    }

    // MARK: Rollback and Undo

    /// Nothing moves back if any of the three places is not as the move left it.
    func testChangedPlaceStopsTheReturnBeforeItStarts() async throws {
        for mode in MoveMode.allCases {
            for byUndo in [true, false] {
                let aside = byUndo ? "trash/item" : "target/hidden/item"
                for place in ["source/item", "target/item", aside] {
                    let description = "\(mode) \(byUndo) \(place)"
                    let f = try fixture(mode)
                    let before = try f.state()
                    let error = await f.moveAndReturn(byUndo: byUndo) { _ in
                        switch place {
                        case "source/item": ForeignItem.file.put(at: f.url(place))
                        case "target/item": change(f.url(place), replacing: true, in: f.root)
                        default: change(f.original(isTrashed: byUndo), replacing: true, in: f.root)
                        }
                    }
                    try f.assertState(before, moved: ["source/item": "target/item", "target/item": aside],
                                      foreign: [place: foreignContents], description)
                    XCTAssertEqual(f.hooks.log, [], description)
                    if byUndo {
                        XCTAssertEqual(text(error), text(place == "source/item" ? FileManagerError.destinationExists(f.url(place))
                            : FileManagerError.itemChangedSinceOperation(f.url(place))), description)
                    } else {
                        f.assertReported(error, ["target/item", aside], cause: Injected(), description)
                    }
                }
            }
        }
    }

    func testForeignItemDuringTheReturnIsNeverReplaced() async throws {
        for mode in MoveMode.allCases {
            for byUndo in [true, false] {
                for foreign in ForeignItem.allCases {
                    for place in mode == .real ? ["source/item"] : ["source/item", "target/item"] {
                        try await verifyForeignDuringReturn(foreign, at: place, byUndo: byUndo, in: base(), mode)
                    }
                }
                let f = try fixture(mode)
                let before = try f.state()
                let error = await f.moveAndReturn(byUndo: byUndo, .keepBoth) { hooks in
                    hooks.call = { step, _, to in
                        if step == "rename 1" { ForeignItem.file.put(at: to) }
                        return nil
                    }
                }
                try f.assertState(before, moved: ["source/item": "target/item (2)"], foreign: ["source/item": foreignContents])
                f.assertReported(error, ["target/item (2)"],
                                 cause: byUndo ? FileManagerError.destinationExists(f.url("source/item")) : Injected())
            }
        }
    }

    /// Undo can be cancelled only before its first change. After that, the item returns completely.
    func testCancelledUndoNeverStopsInTheMiddle() async throws {
        for mode in MoveMode.allCases {
            for point in ["before", mode == .real ? "exchangeReturned" : "rename 1"] {
                let f = try fixture(mode)
                let before = try f.state(), once = OnceFlag()
                try await f.move(["item"], .replace)
                f.hooks.reset()
                let cancel: @Sendable (String) -> Void = { step in
                    if step == point, once.claim() { withUnsafeCurrentTask { $0?.cancel() } }
                }
                f.hooks.event = { event, _, _ in cancel(event) }
                f.hooks.call = { step, _, _ in cancel(step); return nil }
                let task = Task { @MainActor in
                    cancel("before")
                    try f.history.undo()
                }
                let error = await f.error { try await task.value }
                XCTAssertTrue(once.isClaimed && error is CancellationError, "\(mode) \(point): \(text(error))")
                try f.assertState(before, moved: point == "before" ? ["source/item": "target/item", "target/item": "trash/item"] : [:],
                                  "\(mode) \(point)")
                if point == "before" { XCTAssertEqual(f.hooks.log, []) }
            }
        }
    }

    func testFailedStepOfTheReturnReportsBothItems() async throws {
        for byUndo in [true, false] {
            let aside = byUndo ? "trash/item" : "target/hidden/item"
            let afterMove = ["source/item": "target/item", "target/item": aside]
            func cause(_ error: Error) -> Error { byUndo ? error : Injected() }
            func verify(_ mode: MoveMode, _ failing: [String], moved: [String: String], emptyHidden: Bool = false,
                        _ places: Set<String>, uncertain: Set<String> = [], steps: [Int],
                        _ failure: (MoveFixture) -> Error) async throws {
                let description = "\(mode) \(byUndo) \(failing)"
                let f = try fixture(mode)
                let before = try f.state()
                let error = await f.moveAndReturn(byUndo: byUndo) { hooks in
                    hooks.call = { step, _, _ in failing.contains(step) ? EIO : nil }
                    hooks.event = { event, _, _ in if failing.contains(event) { throw Injected() } }
                }
                try f.assertState(before, moved: moved, emptyHidden: emptyHidden, description)
                f.assertReported(error, places, uncertain: uncertain, cause: cause(failure(f)), description)
                XCTAssertEqual([f.hooks.count("rename"), f.hooks.count("swap")], steps, "\(description): \(f.hooks.log)")
            }
            func original(_ f: MoveFixture) -> Error { FileManagerError.moveFailed(f.url(aside), EIO) }
            func target(_ f: MoveFixture) -> Error { FileManagerError.moveFailed(f.url("target/item"), EIO) }
            let all: Set = ["source/item", "target/item", aside]

            try await verify(.real, ["rename 1"], moved: afterMove, ["target/item", aside], steps: [1, 0], original)
            try await verify(.real, ["swap 1"], moved: afterMove, ["target/item", aside], steps: [2, 1], target)
            try await verify(.real, ["swap 1", "rename 2"], moved: ["source/item": "target/item", "target/item": "source/item"],
                             emptyHidden: !byUndo, all, uncertain: [aside], steps: [2, 1], target)
            try await verify(.real, ["exchangeReturned"], moved: afterMove, ["target/item", aside], steps: [2, 2]) { _ in Injected() }
            try await verify(.real, ["exchangeReturned", "swap 2"], moved: [:], emptyHidden: !byUndo, all, uncertain: [aside],
                             steps: [1, 2]) { _ in Injected() }
            for mode in [MoveMode.noExchange, .copying] {
                try await verify(mode, ["rename 1"], moved: afterMove, ["target/item", aside], steps: [1, 0], target)
                // Undo returns the item to the target. A rollback leaves it in the source.
                try await verify(mode, ["rename 2"], moved: byUndo ? afterMove : ["target/item": aside],
                                 [byUndo ? "target/item" : "source/item", aside], steps: [byUndo ? 3 : 2, 0], original)
            }

            // The copy is complete, but the item cannot be removed. Nothing is deleted.
            let f = try fixture(.copying)
            var before = try f.state()
            let error = await f.moveAndReturn(byUndo: byUndo) { hooks in
                hooks.event = { event, _, _ in
                    if event == "returnPlaced" { XCTAssertEqual(chmod(f.url("target").path, 0o555), 0) }
                }
            }
            XCTAssertEqual(chmod(f.url("target").path, 0o755), 0)
            before["copy"] = before["source/item"]
            try f.assertState(before, moved: ["source/item": "target/item", "copy": "source/item", "target/item": aside])
            f.assertReported(error, all, cause: cause(FileManagerError.moveFailed(f.url("target/item"), EACCES)))
        }
    }

    // MARK: Trash

    func testTrashFailureReturnsEverything() async throws {
        for mode in MoveMode.allCases {
            for failing in 1...2 {
                let f = try fixture(mode, also: "other")
                let before = try f.state()
                f.hooks.trash = { step, _ in if step == "trash \(failing)" { throw Injected() } }
                let error = await f.error { try await f.move(["first", "item", "other"], .replace) }
                XCTAssertTrue(error is Injected, "\(mode) \(failing): \(text(error))")
                XCTAssertEqual(f.hooks.count("trash"), failing)
                try f.assertState(before, "\(mode) \(failing)")
                XCTAssertFalse(f.history.canUndo)
            }

            // The item reached the Trash, but nobody knows where.
            let f = try fixture(mode, also: "other")
            let before = try f.state()
            f.hooks.trash = { _, item in
                XCTAssertEqual(rename(item.path, f.url("trash/item").path), 0)
                throw Injected()
            }
            let error = await f.error { try await f.move(["first", "item", "other"], .replace) }
            try f.assertState(before, moved: ["source/item": "target/item", "target/item": "trash/item"], emptyHidden: true, "\(mode)")
            f.assertReported(error, ["target/item", "target/hidden/item"], uncertain: ["target/hidden/item"], cause: Injected(), "\(mode)")

            for replacing in [true, false] {
                let f = try fixture(mode, also: "other")
                let before = try f.state()
                f.hooks.trash = { _, _ in change(f.url("target/other"), replacing: replacing, in: f.root) }
                let error = await f.error { try await f.move(["first", "item", "other"], .replace) }
                XCTAssertEqual(f.hooks.count("trash"), 1, "\(mode)")
                try f.assertState(before, moved: ["source/other": "target/other", "target/other": "target/hidden/other"],
                                  foreign: ["target/other": foreignContents], "\(mode) \(replacing)")
                f.assertReported(error, ["target/other", "target/hidden/other"],
                                 cause: FileManagerError.itemChangedSinceOperation(f.url("target/other")), "\(mode) \(replacing)")

                let g = try fixture(mode)
                let start = try g.state()
                g.hooks.event = { event, source, _ in
                    guard event == "afterMove", source.lastPathComponent == "next" else { return }
                    change(g.url("target/item"), replacing: replacing, in: g.root)
                }
                let early = await g.error { try await g.move(["item", "next"], .replace) }
                XCTAssertEqual(g.hooks.count("trash"), 0, "\(mode)")
                try g.assertState(start, moved: ["source/item": "target/item", "target/item": "target/hidden/item"],
                                  foreign: ["target/item": foreignContents], "\(mode) \(replacing)")
                g.assertReported(early, ["target/item", "target/hidden/item"],
                                 cause: FileManagerError.itemChangedSinceOperation(g.url("target/item")), "\(mode) \(replacing)")
            }
        }
    }

    /// Undo would not be possible, so nothing goes to the Trash.
    func testFailedSnapshotReturnsEverythingBeforeTheTrash() async throws {
        for mode in MoveMode.allCases {
            let f = try fixture(mode)
            try f.put("source/folder", .folder, "folder")
            XCTAssertEqual(mkdir(f.url("source/folder/sub").path, 0o755), 0)
            let before = try f.state()
            f.hooks.event = { event, source, destination in
                guard event == "afterMove", source.lastPathComponent == "folder" else { return }
                XCTAssertEqual(chmod(destination.appendingPathComponent("sub").path, 0), 0)
            }
            let error = await f.error { try await f.move(["item", "folder"], .replace) }
            XCTAssertEqual(chmod(f.url("source/folder/sub").path, 0o755), 0)
            guard case FileManagerError.readFailed(let url, EACCES)? = error, url.lastPathComponent == "sub" else {
                return XCTFail("\(mode): \(text(error))")
            }
            try f.assertState(before, "\(mode)")
            XCTAssertEqual(f.hooks.count("trash"), 0)
        }
    }

    // MARK: Copied files

    /// The copy is complete. Only then can the source be removed, and only if it is still the same.
    func testSourceChangedAfterItsCopy() async throws {
        for choice in [CopyConflictChoice.replace, .keepBoth] {
            let place = choice == .replace ? "target/item" : "target/item (2)"
            for problem in ["edited", "locked", "folder", "replaced", "both edited"] {
                let description = "\(choice) \(problem)"
                let f = try fixture(.copying)
                let before = try f.state(), source = f.url("source/item")
                f.hooks.event = { event, _, _ in
                    guard event == "sourceCopied" else { return }
                    switch problem {
                    case "locked": XCTAssertEqual(lchflags(source.path, UInt32(UF_IMMUTABLE)), 0)
                    case "folder": XCTAssertEqual(chmod(f.url("source").path, 0o555), 0)
                    default: change(source, replacing: problem == "replaced", in: f.root)
                    }
                    if problem == "both edited" { change(f.url(place), replacing: false, in: f.root) }
                }
                let error = await f.error { try await f.move(["item"], choice) }
                XCTAssertEqual(f.hooks.count("sourceCopied"), 1, description)
                XCTAssertEqual(f.hooks.count("trash"), 0, description)
                let changed = FileManagerError.itemChangedSinceOperation(source)
                switch problem {
                case "replaced", "both edited":
                    // The source may be gone, or the copy is not ours anymore. So nothing is deleted.
                    var moved = ["source/item": place]
                    if choice == .replace { moved["target/item"] = "target/hidden/item" }
                    var foreign = ["source/item": foreignContents]
                    if problem == "both edited" { foreign[place] = foreignContents }
                    try f.assertState(before, moved: moved, foreign: foreign, description)
                    f.assertReported(error, Set(["source/item", place] + (choice == .replace ? ["target/hidden/item"] : [])),
                                     cause: changed, description)
                case "edited":
                    XCTAssertEqual(text(error), text(changed), description)
                    try f.assertState(before, foreign: ["source/item": foreignContents], description)
                case "locked":
                    var info = stat()
                    XCTAssertEqual(lstat(source.path, &info), 0)
                    XCTAssertEqual(info.st_flags, UInt32(UF_IMMUTABLE), "The lock must stay")
                    XCTAssertEqual(lchflags(source.path, 0), 0)
                    XCTAssertEqual(text(error), text(changed), description)
                    try f.assertState(before, description)
                default:
                    XCTAssertEqual(chmod(f.url("source").path, 0o755), 0)
                    XCTAssertEqual(text(error), text(FileManagerError.moveFailed(source, EACCES)), description)
                    try f.assertState(before, description)
                }
            }
        }
    }

    func testCopiedFileKeepsItsAttributes() async throws {
        for choice in [CopyConflictChoice.replace, .keepBoth] { try await verifyAttributes(choice, in: base(), .copying) }
    }

    /// Without its attributes, a copy must never replace its source.
    func testFailedAttributeKeepsTheSource() async throws {
        for choice in [CopyConflictChoice.replace, .keepBoth] {
            let f = try fixture(.copying)
            let before = try f.state()
            f.hooks.event = { event, _, _ in
                // Only the new file gets this entry, not the returned original.
                if event == "publishStarting" { setACL("deny,file_inherit,only_inherit:writeextattr", at: f.url("target")) }
                if event == "returnStarting" { setACL(nil, at: f.url("target")) }
            }
            let error = await f.error { try await f.move(["item"], choice) }
            setACL(nil, at: f.url("target"))
            XCTAssertEqual(f.hooks.count("publishStarting"), 1)
            XCTAssertEqual(text(error), text(FileManagerError.copyFailed(f.url("source/item"), EACCES)), "\(choice)")
            try f.assertState(before, "\(choice)")
        }
    }

    // MARK: Refusals

    func testReplaceIsRefusedWhereItCouldLoseTheOnlyCopy() async throws {
        for mode in MoveMode.allCases {
            // The second item wants the name that the first one got.
            for first in [nil, CopyConflictChoice.replace, .keepBoth] {
                let name = first == .keepBoth ? "item (2)" : "item"
                for second in [CopyConflictChoice.replace, .keepBoth, .skip] where first != second || second == .replace {
                    let description = "\(mode) \(first.map { "\($0)" } ?? "free") \(second)"
                    let f = try fixture(mode)
                    if first == nil { XCTAssertEqual(unlink(f.url("target/item").path), 0) }
                    XCTAssertEqual(mkdir(f.url("source/sub").path, 0o755), 0)
                    try f.put("source/sub/" + name, .file, "second")
                    let before = try f.state()
                    // Here the first answer is also used for the second item.
                    let usesStored = first == .replace && second == .replace
                    let questions = MoveQuestions(usesStored ? [.replace] : [first, second].compactMap { $0 },
                                                  applyToRemaining: usesStored)
                    var results: [CopyItemResult] = []
                    let error = await f.error {
                        results = try await f.move(["item", "source/sub/" + name], resolve: questions.resolver)
                    }
                    if second == .replace {
                        XCTAssertEqual(text(error), text(FileManagerError.unsafeDestination(f.url("target/" + name))), description)
                        try f.assertState(before, description)
                        XCTAssertEqual(f.hooks.count("trash"), 0)
                    } else {
                        XCTAssertNil(error, "\(description): \(text(error))")
                        XCTAssertEqual(results.last?.outcome, second == .skip ? .skipped : .keptBoth, description)
                        try f.history.undo()
                        try f.assertState(before, description)
                    }
                }
            }

            for (relation, source) in [("the same file", "source/link"), ("inside", "target/item/item")] {
                for choice in [CopyConflictChoice.replace, .keepBoth, .skip] {
                    let description = "\(mode) \(relation) \(choice)"
                    let f = try MoveFixture(in: base(), mode)
                    if relation == "inside" {
                        XCTAssertEqual(mkdir(f.url("target/item").path, 0o755), 0)
                        try f.put(source, .file, "moved")
                    } else {
                        try f.put("target/link", .file, "original")
                        XCTAssertEqual(link(f.url("target/link").path, f.url(source).path), 0)
                    }
                    let before = try f.state()
                    var results: [CopyItemResult] = []
                    let error = await f.error { results = try await f.move([source], choice) }
                    if choice == .replace {
                        XCTAssertEqual(text(error), text(FileManagerError.unsafeDestination(
                            f.url(relation == "inside" ? "target/item" : "target/link"))), description)
                        XCTAssertEqual(f.hooks.log, [], description)
                    } else {
                        XCTAssertNil(error, "\(description): \(text(error))")
                        XCTAssertEqual(results.map(\.outcome), [choice == .skip ? .skipped : .keptBoth], description)
                        if choice == .keepBoth { try f.history.undo() }
                    }
                    try f.assertState(before, description)
                }
            }
        }
    }

    /// The check of the paths refuses this before any question. If it ever misses a path, the
    /// identities of the real folders still refuse Replace, so that is tested on its own too.
    func testReplaceOfAnItemInsideItsSourceIsRefused() async throws {
        let f = try MoveFixture(in: base(), .real)
        XCTAssertEqual(pathconf(f.root.path, _PC_CASE_SENSITIVE), 0)
        try FileManager.default.createDirectory(at: f.url("source/box/in"), withIntermediateDirectories: true)
        try f.put("source/box/in/box", .file, "original")
        let before = try f.state(), source = f.url("source/box")
        for path in ["/source/box/in", "/SOURCE/BOX/in"] {
            let target = URL(exactPath: f.root.path + path), questions = MoveQuestions([])
            let error = await f.error {
                try await f.operations.moveAsync([source], to: target, progress: { _ in }, resolveConflict: questions.resolver)
            }
            XCTAssertEqual(text(error), text(FileManagerError.unsafeDestination(target.appendingPathComponent("box"))))
            XCTAssertEqual(questions.asked, [])
        }
        let target = f.url("source/box/in"), destination = target.appendingPathComponent("box"), questions = MoveQuestions([.replace])
        let error = await f.error {
            var batch = MoveBatch()
            _ = try await FileOperationEngine.moveToOccupied(
                source, try FileObjectIdentity.capture(at: source), to: destination, in: target, expectedTargetIdentity: nil,
                batch: &batch, resolveConflict: questions.resolver, calls: f.calls, fault: nil, checkPaths: {})
        }
        XCTAssertEqual(questions.asked, [[physicalPath(source), physicalPath(destination)]])
        XCTAssertEqual(text(error), text(FileManagerError.unsafeDestination(destination)))
        try f.assertState(before)
        XCTAssertEqual(f.hooks.log, [])
    }

    func testMissingPermissionAndUnknownDestinationChangeNothing() async throws {
        for (folder, choice) in [("source", CopyConflictChoice.replace), ("source", .keepBoth), ("target", .replace), ("target", .keepBoth)] {
            for mode in MoveMode.allCases {
                let description = "\(folder) \(choice) \(mode)"
                let f = try fixture(mode)
                let before = try f.state()
                XCTAssertEqual(chmod(f.url(folder).path, 0o555), 0)
                let error = await f.error { try await f.move(["item"], choice) }
                XCTAssertEqual(chmod(f.url(folder).path, 0o755), 0)
                try f.assertState(before, description)
                // Only a new item in the target is blamed on the target.
                let newItem = choice == .replace ? "target/item" : (mode == .copying ? "target/item (2)" : nil)
                let expected = folder == "target" ? newItem.map { FileManagerError.writeFailed(f.url($0), EACCES) } : nil
                XCTAssertEqual(text(error), text(expected ?? .moveFailed(f.url("source/item"), EACCES)), description)
            }
        }
        let f = try fixture(.real)
        let before = try f.state(), questions = MoveQuestions([])
        XCTAssertEqual(chmod(f.url("target").path, 0o600), 0)
        let unknown = await f.error { try await f.move(["item"], bound: false, resolve: questions.resolver) }
        XCTAssertEqual(chmod(f.url("target").path, 0o755), 0)
        XCTAssertEqual(text(unknown), text(FileManagerError.checkFailed(f.url("target/item"), EACCES)))
        XCTAssertEqual(questions.asked, [])
        try f.assertState(before)

        let occupied = await f.error { try await f.operations.moveAsync([f.url("source/item")], to: f.url("target"), progress: { _ in }) }
        XCTAssertEqual(text(occupied), text(FileManagerError.destinationExists(f.url("target/item"))), "Without a resolver")
        try f.assertState(before)
        XCTAssertEqual(f.hooks.log, [])
    }

    // MARK: Through the app model

    private enum Entry: CaseIterable { case f6, f6WithLinks, drop, paste }

    func testSkipThroughF6MovesTheRest() async throws { try await verifyModel(.f6, .skip) }

    func testEveryWayToMoveAsksAndReportsTheResult() async throws {
        for entry in Entry.allCases {
            for choice in [CopyConflictChoice.skip, .keepBoth, .replace] { try await verifyModel(entry, choice) }
        }
    }

    func testSkippingEverythingLeavesNoUndo() async throws { try await verifyModel(.f6, .skip, names: ["item"]) }

    private func verifyModel(_ entry: Entry, _ choice: CopyConflictChoice, names: [String] = ["first", "item"]) async throws {
        failOnPrompt()
        let description = "\(entry) \(choice)"
        let defaults = try isolatedTestDefaults().defaults
        defaults.set(false, forKey: "confirmCopyAndMove")
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("RCMove-\(UUID())"))
        defer { pasteboard.releaseGlobally() }
        let f = try MoveFixture(in: base(), .real)
        // F6 uses the call without identities if one of the items is a link.
        for name in names { try f.put("source/" + name, entry == .f6WithLinks ? .link : .file, name + " moved") }
        try f.put("target/item", .file, "original")
        let before = try f.state(), questions = MoveQuestions([choice])
        let sources = names.map { f.url("source/" + $0) }, target = f.url("target")
        XCTAssertEqual(AppModel.captureTransferIdentitiesIfEligible(sources: sources, targetDirectory: target) == nil, entry == .f6WithLinks)
        let model = AppModel(previewService: InertPreviewService(), userDefaults: defaults, fileOperationRunner: f.operations,
                             fileClipboardPasteboard: pasteboard, copyConflictResolver: questions.resolver)
        model.leftPanel.navigate(to: f.url("source"))
        model.rightPanel.navigate(to: target)
        try await waitUntil("panels") { !model.leftPanel.isLoading && !model.rightPanel.isLoading }
        let endpoint = FileTableDropEndpoint(panelID: .right, tabID: model.rightPanel.id, directory: target, capability: .localFilesystem)
        switch entry {
        case .f6, .f6WithLinks:
            model.activate(.left)
            model.leftPanel.selection = Set(model.leftPanel.entries.filter { names.contains($0.name) }.map(\.id))
            XCTAssertEqual(model.leftPanel.selectedURLs.map(\.lastPathComponent), names, description)
            model.moveSelection()
        case .drop:
            let dragged = try sources.map {
                InternalFileDropSource(panelID: .left, tabID: model.leftPanel.id, directory: f.url("source"),
                                       capability: .localFilesystem, url: $0, identity: try FileObjectIdentity.capture(at: $0))
            }
            let request = try XCTUnwrap(FileDropPlanner.makeRequest(
                sources: dragged, target: endpoint, targetDirectory: target, modifiers: FileDropModifiers(),
                sourceOperationMask: [.copy, .move]))
            XCTAssertEqual(request.action, .move)
            XCTAssertTrue(model.submitInternalFileDrop(request))
        case .paste:
            try FileClipboard.copy(sources, to: pasteboard)
            XCTAssertTrue(model.submitClipboardFileOperation(
                try FileClipboard.request(from: pasteboard, target: endpoint, operation: .move)))
        }
        XCTAssertNotNil(model.mutationState, "The move did not start")
        try await waitUntil("the move") { model.mutationState == nil }

        XCTAssertNil(model.errorMessage, description)
        XCTAssertEqual(questions.asked, [["source/item", "target/item"].map { physicalPath(f.url($0)) }], description)
        let outcome: CopyItemResult.Outcome = choice == .skip ? .skipped : (choice == .replace ? .replaced : .keptBoth)
        let row = try XCTUnwrap(model.completedTransfers.first, description)
        XCTAssertEqual(model.completedTransfers.count, 1, description)
        XCTAssertEqual(row.outcome, .completed, description)
        XCTAssertEqual(row.copyResults.map(\.outcome), (names.count == 2 ? [.moved] : []) + [outcome], description)
        XCTAssertEqual(row.detail, row.copyResults.map(\.detail).joined(separator: "\n"), description)
        XCTAssertEqual(row.copySummary, L10n.string("transfers.moveSummary", names.count - 1 + (choice == .keepBoth ? 1 : 0),
                                                    choice == .skip ? 1 : 0, choice == .replace ? 1 : 0), description)
        var moved = names.count == 2 ? ["source/first": "target/first"] : [:]
        if choice != .skip { moved["source/item"] = choice == .replace ? "target/item" : "target/item (2)" }
        if choice == .replace { moved["target/item"] = "trash/item" }
        try f.assertState(before, moved: moved, description)
        if entry == .paste {
            // Only the skipped item can be pasted again.
            let again = Result { try FileClipboard.request(from: pasteboard, target: endpoint, operation: .move) }
            if choice == .skip {
                XCTAssertEqual(try again.get().sourceURLs.map(physicalPath), [physicalPath(f.url("source/item"))])
            } else {
                XCTAssertThrowsError(try again.get(), description)
            }
        }

        XCTAssertFalse(model.history.canUndo, "The runner has its own history")
        guard !moved.isEmpty else { return XCTAssertFalse(f.history.canUndo, "Nothing moved") }
        // This runs the Undo of the app, and its action still uses the Trash of the fixture.
        model.history.restoreUndo(try f.history.takeUndo())
        XCTAssertTrue(row.canUndo(in: model.history), description)
        model.undo()
        try await waitUntil("Undo") { model.mutationState == nil }
        XCTAssertNil(model.errorMessage, description)
        try f.assertState(before, description)
        XCTAssertEqual(f.hooks.count("trash"), choice == .replace ? 1 : 0, description)
    }

    /// Only a locked item stops Undo before it starts. After a cancellation or another error, some
    /// items are already back, and the app says which ones.
    func testUndoOfABatchReportsWhatWasReturned() async throws {
        failOnPrompt()
        for mode in MoveMode.allCases {
            for problem in ["locked", "cancelled", "failed"] {
                let description = "\(mode) \(problem)"
                let defaults = try isolatedTestDefaults().defaults
                let pasteboard = NSPasteboard(name: NSPasteboard.Name("RCMove-\(UUID())"))
                defer { pasteboard.releaseGlobally() }
                let f = try batch(mode), before = try f.state()
                try await f.move(batchNames, .replace)
                let model = AppModel(previewService: InertPreviewService(), userDefaults: defaults, fileOperationRunner: f.operations,
                                     fileClipboardPasteboard: pasteboard, copyConflictResolver: MoveQuestions([]).resolver)
                let item = try f.history.takeUndo()
                model.history.restoreUndo(item)
                XCTAssertEqual(item.paths.map(physicalPath), batchNames.map { physicalPath(f.url("target/" + $0)) })
                func path(_ index: Int) -> String { item.paths[index].path }
                func detail(_ reason: String?, _ returned: String, _ notReturned: String, _ uncertain: String) -> String {
                    L10n.string("undo.result", reason ?? "no error", returned, notReturned, uncertain)
                }
                if problem == "locked" { XCTAssertEqual(lchflags(f.url("target/other").path, UInt32(UF_IMMUTABLE)), 0) }
                let afterMove = try f.state(), once = OnceFlag()
                f.hooks.reset()
                // The first call for "third" returns it. The next call for another item is the first one for "other".
                f.hooks.call = { _, from, _ in
                    let name = from.lastPathComponent
                    if problem == "cancelled", name == "third", once.claim() {
                        DispatchQueue.main.sync { MainActor.assumeIsolated { model.cancelMutation() } }
                    }
                    return problem == "failed" && name == "other" && once.claim() ? EIO : nil
                }
                model.undo()
                try await waitUntil("Undo") { model.mutationState == nil }
                XCTAssertEqual(once.isClaimed, problem != "locked", description)
                let row = try XCTUnwrap(model.completedTransfers.first, description)
                XCTAssertEqual(model.completedTransfers.count, 1, description)
                // Only "third" and its original are back.
                var partial = afterMove
                partial["trash/third"] = nil
                for place in ["source/third", "target/third"] { partial[place] = before[place] }
                switch problem {
                case "locked":
                    let error = FileManagerError.moveFailed(item.paths[1], EPERM).localizedDescription
                    XCTAssertEqual(row.outcome, .failed, description)
                    XCTAssertEqual(model.errorMessage, error, description)
                    XCTAssertEqual(row.detail, detail(error, "—", [path(0), path(1), path(2)].joined(separator: ", "), "—"), description)
                    let state = try f.state()
                    XCTAssertEqual(state, afterMove, description)
                    XCTAssertTrue(model.history.canUndo, description)
                    guard state == afterMove, model.history.canUndo else { continue }
                    XCTAssertEqual(lchflags(f.url("target/other").path, 0), 0)
                    model.errorMessage = nil
                    model.undo()
                    try await waitUntil("the second Undo") { model.mutationState == nil }
                    XCTAssertNil(model.errorMessage, description)
                    try f.assertState(before, description)
                case "cancelled":
                    XCTAssertEqual(row.outcome, .cancelled, description)
                    XCTAssertNil(model.errorMessage, description)
                    XCTAssertEqual(row.detail, detail(L10n.string("transfers.cancelled"), path(2), [path(0), path(1)].joined(separator: ", "), "—"),
                                   description)
                    try f.assertState(partial, description)
                default:
                    let message = try XCTUnwrap(model.errorMessage, description)
                    XCTAssertEqual(row.outcome, .failed, description)
                    XCTAssertTrue(message.contains(path(1)), "\(description): \(message)")
                    // The list of places writes /private/var as /var. Both lead to the same item.
                    func plain(_ text: String) -> String { text.replacingOccurrences(of: "/private/var/", with: "/var/") }
                    let places = [f.url("target/other"), f.url("trash/other")].map { plain($0.path) }
                    XCTAssertTrue(plain(message).hasSuffix(" — " + places[0] + ", " + places[1]), "\(description): \(message)")
                    XCTAssertEqual(row.detail, detail(message, path(2), path(0), path(1)), description)
                    try f.assertState(partial, description)
                }
                XCTAssertFalse(model.history.canUndo, description)
                XCTAssertFalse(f.history.canUndo, description)
            }
        }
    }

    /// If the results do not match the request, every item is used up as before.
    func testClipboardUsesOnlyMatchingResults() throws {
        for count in 1...2 {
            let f = try fixture(.real)
            let pasteboard = NSPasteboard(name: NSPasteboard.Name("RCMove-\(UUID())"))
            defer { pasteboard.releaseGlobally() }
            try FileClipboard.copy([f.url("source/first"), f.url("source/item")], to: pasteboard)
            let endpoint = FileTableDropEndpoint(panelID: .right, tabID: UUID(), directory: f.url("target"), capability: .localFilesystem)
            let request = try FileClipboard.request(from: pasteboard, target: endpoint, operation: .move)
            let reserved = try XCTUnwrap(FileClipboard.reserveMove(request, pasteboard: pasteboard))
            let results = reserved.sourceURLs.prefix(count).map { CopyItemResult(source: $0, destination: $0, outcome: .skipped) }
            FileClipboard.completeReservation(reserved, results: Array(results))
            let again = Result { try FileClipboard.request(from: pasteboard, target: endpoint, operation: .move) }
            if count == 2 { XCTAssertEqual(try again.get().sourceURLs.count, 2) } else { XCTAssertThrowsError(try again.get()) }
        }
    }

    /// Three items without a collision and one with it. `also` adds another collision.
    private func fixture(_ mode: MoveMode, also name: String? = nil) throws -> MoveFixture {
        let f = try MoveFixture(in: base(), mode)
        for free in ["first", "next"] { try f.put("source/" + free, .file, free) }
        try f.put("source/item", .file, "moved")
        try f.put("target/item", .file, "original")
        if let name {
            try f.put("source/" + name, .file, "other moved")
            try f.put("target/" + name, .file, "other original")
        }
        return f
    }

    private let batchNames = ["item", "other", "third"]

    /// Three items, each with a collision.
    private func batch(_ mode: MoveMode) throws -> MoveFixture {
        let f = try MoveFixture(in: base(), mode)
        for name in batchNames {
            try f.put("source/" + name, .file, name + " moved")
            try f.put("target/" + name, .file, name + " original")
        }
        return f
    }

    private func base() throws -> URL {
        let base = fixtureParent.appendingPathComponent("RCMove-\(UUID())")
        addTeardownBlock { removeFixture(base) }
        return base
    }
}

// MARK: - Support shared with the disk images

/// What the calls of a volume can do. `real` uses them as they are. Without the exchange, APFS works
/// like HFS+. Without the exclusive rename too, it works like exFAT and FAT32, which have to copy files.
enum MoveMode: CaseIterable { case real, noExchange, copying }

/// Counts every step of a move. A hook runs just before its step and gets its name and number, for
/// example "rename 2". Change the hooks only between two operations.
final class MoveHooks: @unchecked Sendable {
    /// Returns a code to use instead of the system call, or nil to really call it.
    var call: @Sendable (_ step: String, _ from: URL, _ to: URL) -> Int32? = { _, _, _ in nil }
    var event: FileOperationFault = { _, _, _ in }
    var trash: @Sendable (_ step: String, _ item: URL) throws -> Void = { _, _ in }
    private let lock = NSLock()
    private var steps: [String] = []

    var log: [String] { lock.withLock { steps } }
    func count(_ name: String) -> Int { log.filter { $0.hasPrefix(name + " ") }.count }
    func reset() {
        lock.withLock { steps = [] }
        call = { _, _, _ in nil }
        event = { _, _, _ in }
        trash = { _, _ in }
    }
    func next(_ name: String) -> String {
        lock.withLock {
            steps.append("\(name) \(steps.filter { $0.hasPrefix(name + " ") }.count + 1)")
            return steps.last!
        }
    }
}

/// Both folders and the Trash are on the tested volume. Every move here uses `calls`, which has its
/// own Trash, so no test can reach the real one.
@MainActor
final class MoveFixture {
    let root: URL, mode: MoveMode, like: MoveMode
    let hooks = MoveHooks(), history = OperationHistory()

    /// A disk image uses the real calls, so there `like` says what they can do.
    init(in base: URL, _ mode: MoveMode, like: MoveMode? = nil) throws {
        root = FileDropPlanner.physicalSystemAliasURL(base)
        self.mode = mode
        self.like = like ?? mode
        for folder in ["source", "target", "trash"] {
            try FileManager.default.createDirectory(at: url(folder), withIntermediateDirectories: true)
        }
    }

    var isFAT: Bool { mode == .real && like == .copying }

    nonisolated func url(_ path: String) -> URL { root.appendingPathComponent(path) }

    /// Keeps the exact bytes of the name. A link leads nowhere.
    func put(_ path: String, _ kind: ExchangeItem, _ text: String) throws {
        guard kind == .link else { return try kind.create(at: root.path + "/" + path, text) }
        guard symlink("missing " + text, root.path + "/" + path) == 0 else { throw POSIXError(.EIO) }
    }

    var operations: SafeFileOperations {
        let hooks = hooks
        return SafeFileOperations(history: history, copyFault: { event, source, destination in
            _ = hooks.next(event)
            try hooks.event(event, source, destination)
        }, calls: calls)
    }

    var calls: FileOperationCalls {
        let hooks = hooks, mode = mode, trash = url("trash")
        return FileOperationCalls(swap: { first, second in
            if let code = hooks.call(hooks.next("swap"), first, second) { return code }
            return mode == .real ? FileOperationEngine.swap(first, second) : ENOTSUP
        }, renameExclusively: { folder, name, newFolder, newName in
            let step = hooks.next("rename")
            if let code = hooks.call(step, location(of: name, in: folder), location(of: newName, in: newFolder)) { return code }
            return mode == .copying ? ENOTSUP : FileOperationCalls().renameExclusively(folder, name, newFolder, newName)
        }, trash: { item in
            try hooks.trash(hooks.next("trash"), item)
            let trashed = trash.appendingPathComponent(item.lastPathComponent)
            try FileManager.default.moveItem(at: item, to: trashed)
            return trashed
        })
    }

    /// Moves items to the target. A name without a folder is in the source. F6, drag and paste use
    /// the call with identities, which does not accept links.
    @discardableResult
    func move(_ names: [String], bound: Bool = true, resolve: @escaping CopyConflictResolver) async throws -> [CopyItemResult] {
        let sources = names.map { url($0.contains("/") ? $0 : "source/" + $0) }
        guard bound else {
            return try await operations.moveAsync(sources, to: url("target"), progress: { _ in }, resolveConflict: resolve)
        }
        return try await operations.moveAsync(
            sources, to: url("target"), expectedSourceIdentities: try sources.map { try FileObjectIdentity.capture(at: $0) },
            expectedTargetIdentity: try FileObjectIdentity.capture(at: url("target")),
            progress: { _ in }, resolveConflict: resolve)
    }

    @discardableResult
    func move(_ names: [String], bound: Bool = true, _ choice: CopyConflictChoice) async throws -> [CopyItemResult] {
        try await move(names, bound: bound) { _, _ in CopyConflictDecision(choice: choice) }
    }

    func error(_ body: () async throws -> Void) async -> Error? {
        do { try await body(); return nil } catch { return error }
    }

    /// Every item in the three folders by its exact name, with its contents, attribute, mode, lock
    /// and inode. A copied file has a new inode, so then the inode can be left out. "hidden" is our
    /// folder with a random name, and it also counts when it is empty. Without `exactNames`, a name
    /// is the same in both Unicode forms.
    func state(exactNames: Bool = true) throws -> [String: String] {
        var result: [String: String] = [:]
        func visit(_ folder: String, _ key: String) throws {
            for name in try listedNames(atPath: root.path + "/" + folder) where !name.hasPrefix("._") {
                let item = URL(exactPath: root.path + "/" + folder + "/" + name)
                var info = stat()
                guard lstat(item.path, &info) == 0 else { throw POSIXError(.EIO) }
                if name.hasPrefix(".range-commander-recovery-") {
                    result[key + "/hidden"] = "folder"
                    try visit(folder + "/" + name, key + "/hidden")
                } else {
                    let shown = exactNames ? name.unicodeScalars.map { $0.escaped(asASCII: true) }.joined() : name
                    // Without exact names, the name of one item could hide another item.
                    XCTAssertNil(result[key + "/" + shown], "Two items have the same name: \(key)/\(shown)")
                    result[key + "/" + shown] = "\(contents(item)) mode \(String(info.st_mode, radix: 8)) flags \(info.st_flags)"
                        + " inode \(info.st_ino)"
                }
            }
        }
        for folder in ["source", "target", "trash"] { try visit(folder, folder) }
        return result
    }

    /// Everything must be as `before`, except that the `moved` items are in other places and that
    /// the state of `foreign` places starts like this. So nothing else may be left or missing.
    func assertState(_ before: [String: String], moved: [String: String] = [:], foreign: [String: String] = [:],
                     emptyHidden: Bool = false, inodes: Bool? = nil, modes: Bool = true, exactNames: Bool = true,
                     _ description: String = "",
                     file: StaticString = #filePath, line: UInt = #line) throws {
        func compared(_ state: [String: String]) -> [String: String] {
            let end = !modes ? " mode " : ((inodes ?? (like != .copying)) ? nil : " inode ")
            return end.map { end in state.mapValues { $0.components(separatedBy: end)[0] } } ?? state
        }
        var expected = before, now = try state(exactNames: exactNames)
        for place in moved.keys { expected[place] = nil }
        for (place, newPlace) in moved { expected[newPlace] = try XCTUnwrap(before[place], place, file: file, line: line) }
        for (place, start) in foreign {
            expected[place] = nil
            let found = now.removeValue(forKey: place)
            XCTAssertTrue(found?.hasPrefix(start) == true, "\(description): \(place) is \(found ?? "missing")", file: file, line: line)
        }
        if emptyHidden || (Array(expected.keys) + foreign.keys).contains(where: { $0.hasPrefix("target/hidden/") }) {
            expected["target/hidden"] = "folder"
        }
        XCTAssertEqual(compared(now), compared(expected), description, file: file, line: line)
    }

    /// The error must report exactly these places, in the form that `state` uses.
    func assertReported(_ error: Error?, _ places: Set<String>, uncertain: Set<String> = [],
                        disposition: LocalCopyFailureDisposition = .rollbackFailed, cause: Error?, _ description: String = "",
                        file: StaticString = #filePath, line: UInt = #line) {
        func place(_ url: URL) -> String {
            physicalPath(url).replacingOccurrences(of: physicalPath(root) + "/", with: "")
                .replacingOccurrences(of: #"\.range-commander-recovery-[0-9A-F-]+"#, with: "hidden", options: .regularExpression)
        }
        func plain(_ text: String?) -> String? { text?.replacingOccurrences(of: "/private/var/", with: "/var/") }
        guard let failure = error as? LocalCopyExecutionFailure else {
            return XCTFail("\(description): \(text(error))", file: file, line: line)
        }
        XCTAssertEqual(failure.disposition, disposition, description, file: file, line: line)
        XCTAssertEqual(Set(failure.affectedPaths.map(place)), places, description, file: file, line: line)
        XCTAssertEqual(Set(failure.uncertainPaths.map(place)), uncertain, description, file: file, line: line)
        XCTAssertEqual(plain(failure.cause), plain(cause?.localizedDescription), description, file: file, line: line)
        for path in failure.affectedPaths.map(\.path) {
            XCTAssertTrue(failure.localizedDescription.contains(path), "\(description): \(path)", file: file, line: line)
        }
        XCTAssertEqual(CompletedTransferOutcome.resolve(error: failure, isCancelling: true), .failed, file: file, line: line)
    }

    /// Where the original of "item" is after the move or, before the Trash, during it.
    nonisolated func original(isTrashed: Bool) -> URL {
        if isTrashed { return url("trash/item") }
        let hidden = ((try? listedNames(atPath: url("target").path)) ?? []).filter { $0.hasPrefix(".range-commander-recovery-") }
        XCTAssertEqual(hidden.count, 1)
        return url("target/\(hidden.first ?? "missing")/item")
    }

    /// Moves "item" and returns it, by Undo or by the rollback when "next" fails. `prepare` runs
    /// between the two, and the steps are counted from there.
    func moveAndReturn(byUndo: Bool, _ choice: CopyConflictChoice = .replace,
                       prepare: @escaping @Sendable (MoveHooks) -> Void) async -> Error? {
        let hooks = hooks
        if byUndo {
            let failure = await error { try await move(["item"], choice) }
            XCTAssertNil(failure, text(failure))
            hooks.reset()
            prepare(hooks)
            return await error { try history.undo() }
        }
        hooks.event = { event, source, _ in
            guard event == "beforeMove", source.lastPathComponent == "next" else { return }
            hooks.reset()
            prepare(hooks)
            throw Injected()
        }
        return await error { try await move(["item", "next"], choice) }
    }
}

/// Answers each question with the next choice and records it. One more question fails the test.
final class MoveQuestions: @unchecked Sendable {
    private let lock = NSLock()
    private var answers: [CopyConflictDecision]
    private var questions: [[String]] = []
    var asked: [[String]] { lock.withLock { questions } }

    init(_ choices: [CopyConflictChoice], applyToRemaining: Bool = false) {
        answers = choices.map { CopyConflictDecision(choice: $0, applyToRemaining: applyToRemaining) }
    }

    var resolver: CopyConflictResolver {
        { source, destination in
            self.lock.withLock {
                self.questions.append([physicalPath(source), physicalPath(destination)])
                guard !self.answers.isEmpty else {
                    XCTFail("One more question about \(destination.path)")
                    return CopyConflictDecision(choice: .cancel)
                }
                return self.answers.removeFirst()
            }
        }
    }
}

extension XCTestCase {
    /// A dialog fails the test. The real one is never restored, because a late task could open it.
    @MainActor func failOnPrompt() {
        AppModel.runPrompt = { alert in
            XCTFail("A dialog would open: \(alert.messageText)")
            return .cancel
        }
        addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }
    }
}

/// The exact error with its path and code. The same path can be written in several ways.
func text(_ error: Error?) -> String {
    [("file:///", "file:/"), ("/private/var/", "/var/"), ("/,", ","), ("/)", ")")].reduce(error.map { "\($0)" } ?? "no error") {
        $0.replacingOccurrences(of: $1.0, with: $1.1)
    }
}

/// Acts like another app that replaces a file, or that changes the contents of the same file.
func change(_ url: URL, replacing: Bool, in root: URL) {
    if replacing { return replaceFile(at: url, with: "foreign", temporary: root) }
    let descriptor = open(url.path, O_WRONLY | O_TRUNC | O_NOFOLLOW)
    XCTAssertEqual(write(descriptor, "foreign", 7), 7, url.path)
    close(descriptor)
}

/// An item of another app. It only takes a free name.
enum ForeignItem: CaseIterable {
    case file, link, folder

    func put(at url: URL) {
        switch self {
        case .file:
            let descriptor = open(url.path, O_WRONLY | O_CREAT | O_EXCL, 0o644)
            XCTAssertEqual(write(descriptor, "foreign", 7), 7, url.path)
            close(descriptor)
        case .link: XCTAssertEqual(symlink("foreign", url.path), 0, url.path)
        case .folder: XCTAssertEqual(mkdir(url.path, 0o755), 0, url.path)
        }
    }

    /// How its state starts. exFAT and FAT do not store permissions.
    @MainActor func state(in f: MoveFixture) -> String {
        switch self {
        case .file: foreignContents + " mode 100" + (f.isFAT ? "" : "644")
        case .link: "link foreign mode 12"
        case .folder: " mode 40" + (f.isFAT ? "" : "755")
        }
    }
}

/// Moves one item and undoes it. The counted steps prove that the expected way was used.
@MainActor
func verifyMoveAndUndo(_ choice: CopyConflictChoice, in base: URL, _ mode: MoveMode, _ old: ExchangeItem, _ new: ExchangeItem,
                       like: MoveMode? = nil) async throws {
    let like = like ?? mode, description = "\(choice) \(like) \(old) ← \(new)", replaces = choice == .replace
    let f = try MoveFixture(in: base, mode, like: like)
    try f.put("source/item", new, "moved")
    try f.put("target/item", old, "original")
    let before = try f.state(), isFile = new != .folder && new != .link
    // Links cannot be copied safely, so nothing changes.
    let isRefused = like == .copying && (new == .link || (replaces && old == .link))
    var results: [CopyItemResult] = []
    let error = await f.error { results = try await f.move(["item"], bound: new != .link, choice) }
    guard !isRefused else {
        XCTAssertEqual(text(error), text(FileManagerError.moveFailed(f.url("source/item"), ENOTSUP)), description)
        XCTAssertEqual(try f.state(), before, description)
        return XCTAssertFalse(f.history.canUndo, description)
    }
    XCTAssertNil(error, "\(description): \(text(error))")
    XCTAssertEqual(results.map(\.outcome), [replaces ? .replaced : .keptBoth], description)
    XCTAssertEqual(f.hooks.count("exchangeSetAside"), replaces && like == .real ? 1 : 0, description)
    XCTAssertEqual(f.hooks.count("originalSetAside"), replaces && like != .real ? 1 : 0, description)
    XCTAssertEqual(f.hooks.count("sourceCopied"), like == .copying && isFile ? 1 : 0, description)
    try f.assertState(before, moved: replaces ? ["source/item": "target/item", "target/item": "trash/item"]
        : ["source/item": "target/item (2)"], description)
    f.hooks.reset()
    let undoError = await f.error { try f.history.undo() }
    XCTAssertNil(undoError, "\(description): \(text(undoError))")
    XCTAssertEqual(f.hooks.count("exchangeReturned"), replaces && like == .real ? 1 : 0, description)
    XCTAssertEqual(f.hooks.count("returnStarting"), like == .copying ? (replaces ? 2 : 1) : 0, description)
    try f.assertState(before, description)
    XCTAssertFalse(f.history.canUndo, description)
}

/// Fails, or is cancelled, at one exact point. Both items return, and the Trash is not used.
@MainActor
func verifyInterruptedMove(_ choice: CopyConflictChoice, in base: URL, _ mode: MoveMode, _ kind: ExchangeItem, at point: String,
                           like: MoveMode? = nil) async throws {
    for cancels in [true, false] {
        let f = try MoveFixture(in: base.appendingPathComponent("\(cancels)"), mode, like: like)
        let description = "\(choice) \(f.like) \(kind) \(point), cancelled: \(cancels)"
        try f.put("source/item", kind, "moved")
        try f.put("target/item", kind, "original")
        try f.put("source/next", .file, "next")
        let before = try f.state(), once = OnceFlag()
        f.hooks.event = { event, source, _ in
            guard event == point, event != "beforeMove" || source.lastPathComponent == "next", once.claim() else { return }
            guard cancels else { throw Injected() }
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let error = await f.error { try await f.move(["item", "next"], choice) }
        XCTAssertTrue(once.isClaimed, description)
        XCTAssertTrue(cancels ? error is CancellationError : error is Injected, "\(description): \(text(error))")
        try f.assertState(before, description)
        XCTAssertEqual(f.hooks.count("trash"), 0, description)
        XCTAssertFalse(f.history.canUndo, description)
    }
}

/// The original is set aside, and then another app takes its name before the moved item gets it.
@MainActor
func verifyForeignBeforeReplace(_ foreign: ForeignItem, in base: URL, _ mode: MoveMode, _ kind: ExchangeItem,
                                like: MoveMode? = nil) async throws {
    let f = try MoveFixture(in: base, mode, like: like), description = "\(f.like) \(kind) \(foreign)"
    try f.put("source/item", kind, "moved")
    try f.put("target/item", kind, "original")
    let before = try f.state()
    f.hooks.event = { event, _, _ in if event == "publishStarting" { foreign.put(at: f.url("target/item")) } }
    let error = await f.error { try await f.move(["item"], .replace) }
    XCTAssertEqual(f.hooks.count("publishStarting"), 1, description)
    try f.assertState(before, moved: ["target/item": "target/hidden/item"], foreign: ["target/item": foreign.state(in: f)], description)
    f.assertReported(error, ["source/item", "target/item", "target/hidden/item"],
                     cause: FileManagerError.destinationExists(f.url("target/item")), description)
}

/// Another app takes the place just before an item returns there.
@MainActor
func verifyForeignDuringReturn(_ foreign: ForeignItem, at place: String, byUndo: Bool, in base: URL, _ mode: MoveMode,
                               _ kind: ExchangeItem = .file, like: MoveMode? = nil) async throws {
    let f = try MoveFixture(in: base, mode, like: like), aside = byUndo ? "trash/item" : "target/hidden/item"
    let description = "\(f.like) \(kind) \(byUndo) \(foreign) \(place)"
    try f.put("source/item", kind, "moved")
    try f.put("target/item", kind, "original")
    try f.put("source/next", .file, "next")
    let before = try f.state()
    let error = await f.moveAndReturn(byUndo: byUndo) { hooks in
        hooks.call = { step, _, to in
            if step == (place == "source/item" ? "rename 1" : "rename 2") {
                XCTAssertEqual(physicalPath(to), physicalPath(f.url(place)))
                foreign.put(at: to)
            }
            return nil
        }
    }
    let cause: Error = byUndo ? FileManagerError.destinationExists(f.url(place)) : Injected()
    if place == "source/item" {
        try f.assertState(before, moved: ["source/item": "target/item", "target/item": aside],
                          foreign: [place: foreign.state(in: f)], description)
        f.assertReported(error, ["target/item", aside], cause: cause, description)
        XCTAssertEqual(f.hooks.count("rename"), 1, description)
    } else {
        // Undo also tries once to return the item to the target.
        try f.assertState(before, moved: ["target/item": aside], foreign: [place: foreign.state(in: f)], description)
        f.assertReported(error, ["source/item", aside], cause: cause, description)
        XCTAssertEqual(f.hooks.count("rename"), byUndo ? 3 : 2, description)
    }
    XCTAssertEqual(f.hooks.count("swap"), 0, description)
}

/// The resource fork, the test attribute and the date of a copied file, after the move and after Undo.
@MainActor
func verifyAttributes(_ choice: CopyConflictChoice, in base: URL, _ mode: MoveMode, like: MoveMode? = nil) async throws {
    let fork = Data(repeating: 0x52, count: 5_000), date = Date(timeIntervalSince1970: 1_700_000_000)
    func attributes(_ url: URL) throws -> [String] {
        var value = [UInt8](repeating: 0, count: 10_000)
        let length = getxattr(url.path, XATTR_RESOURCEFORK_NAME, &value, value.count, 0, XATTR_NOFOLLOW)
        let modified = try FileManager.default.attributesOfItem(atPath: url.path)[.modificationDate] as? Date
        return [contents(url), "\(length) \(value.prefix(max(length, 0)).allSatisfy { $0 == 0x52 })", "\(String(describing: modified))"]
    }
    let f = try MoveFixture(in: base, mode, like: like), source = f.url("source/item")
    try f.put("source/item", .file, "moved")
    try f.put("target/item", .file, "original")
    XCTAssertEqual(fork.withUnsafeBytes { setxattr(source.path, XATTR_RESOURCEFORK_NAME, $0.baseAddress, $0.count, 0, 0) }, 0)
    try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: source.path)
    let before = try attributes(source), identity = try FileObjectIdentity.capture(at: source)
    XCTAssertEqual(Array(before.dropFirst()), ["5000 true", String(describing: Optional(date))])
    XCTAssertTrue(before[0].hasSuffix(" moved"))
    try await f.move(["item"], choice)
    let moved = f.url(choice == .replace ? "target/item" : "target/item (2)")
    XCTAssertEqual(f.hooks.count("sourceCopied"), 1, "It was not copied")
    XCTAssertFalse(identity.matches(at: moved), "It was not copied")
    XCTAssertEqual(try attributes(moved), before, "\(choice)")
    try f.history.undo()
    XCTAssertEqual(try attributes(source), before, "\(choice)")
}

/// Foundation paths use the decomposed form, so exFAT and FAT may refuse to move an item with a
/// composed name. Then nothing may change. Otherwise, the move and its Undo must work.
@MainActor
func verifyComposedSource(_ choice: CopyConflictChoice, in base: URL, _ mode: MoveMode, _ kind: ExchangeItem,
                          like: MoveMode? = nil, volume: String = "local") async throws {
    let name = "žluťoučký kůň", composed = name.precomposedStringWithCanonicalMapping
    let f = try MoveFixture(in: base, mode, like: like), description = "\(volume) \(f.like) \(kind) \(choice)"
    try f.put("source/" + composed, kind, "moved")
    try f.put("target/" + name.decomposedStringWithCanonicalMapping, kind, "original")
    let exact = try f.state(), before = try f.state(exactNames: false)
    let error = await f.error { try await f.move([composed], choice) }
    print("Composed source, \(description): \(text(error))")
    guard error == nil else {
        XCTAssertTrue(f.isFAT, "\(description): \(text(error))")
        XCTAssertNil(error as? LocalCopyExecutionFailure, "\(description): \(text(error))")
        XCTAssertFalse(f.history.canUndo, description)
        return try f.assertState(exact, description)
    }
    let target = "target/" + name
    try f.assertState(before, moved: choice == .replace ? ["source/" + name: target, target: "trash/" + name]
        : ["source/" + name: target + " (2)"], exactNames: false, description)
    let undoError = await f.error { try f.history.undo() }
    XCTAssertNil(undoError, "\(description): \(text(undoError))")
    try f.assertState(before, exactNames: false, description)
}

/// Sets one entry for everyone, or removes the whole list.
private func setACL(_ entry: String?, at url: URL) {
    let everyone = "!#acl 1\ngroup:ABCDEFAB-CDEF-ABCD-EFAB-CDEF0000000C:everyone:12:"
    guard let acl = entry.map({ acl_from_text(everyone + $0 + "\n") }) ?? acl_init(1) else {
        return XCTFail("The access list is not valid: \(errno)")
    }
    XCTAssertEqual(acl_set_file(url.path, ACL_TYPE_EXTENDED, acl), 0, "\(errno)")
    acl_free(UnsafeMutableRawPointer(acl))
}

private func location(of name: String, in folder: Int32) -> URL {
    if name.hasPrefix("/") { return URL(exactPath: name) }
    var path = [CChar](repeating: 0, count: Int(PATH_MAX))
    XCTAssertEqual(fcntl(folder, F_GETPATH, &path), 0)
    return URL(exactPath: path.withUnsafeBufferPointer { String(cString: $0.baseAddress!) } + "/" + name)
}
