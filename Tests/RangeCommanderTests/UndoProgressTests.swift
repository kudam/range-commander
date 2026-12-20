import Foundation
import XCTest
@testable import RangeCommander

@MainActor
final class UndoProgressTests: XCTestCase {
    private func fixture() throws -> (URL, URL, URL) {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RCUndo-\(UUID())")
        let source = root.appendingPathComponent("source")
        let target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (root, source, target)
    }

    func testCancellationDuringVerificationLeavesCopiedTreeIntact() async throws {
        let (_, source, target) = try fixture()
        let folder = source.appendingPathComponent("folder")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for index in 0..<120 { try Data("\(index)".utf8).write(to: folder.appendingPathComponent("\(index)")) }
        let history = OperationHistory()
        try await SafeFileOperations(history: history).copyAsync([folder], to: target, progress: { _ in })
        let item = try history.takeUndo()
        let progress = UndoProgress(paths: item.paths, total: item.total) { _, _ in
            withUnsafeCurrentTask { $0?.cancel() }
        }
        let cancelled = await Task.detached {
            do { try item.action(progress); return false }
            catch is CancellationError { return true }
            catch { return false }
        }.value
        XCTAssertTrue(cancelled)
        XCTAssertTrue(progress.completed.isEmpty)
        XCTAssertNil(progress.attempted)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.appendingPathComponent("folder").path).count, 120)
    }

    func testPartialFailureIdentifiesCompletedAndUncertainPaths() throws {
        let (_, source, _) = try fixture()
        let first = source.appendingPathComponent("first")
        let second = source.appendingPathComponent("second")
        let progress = UndoProgress(paths: [first, second], total: 2, publish: { _, _ in })
        try progress.apply(first) { try Data("one".utf8).write(to: first) }
        XCTAssertThrowsError(try progress.apply(second) { throw CocoaError(.fileWriteNoPermission) })
        XCTAssertEqual(progress.completed, [first])
        XCTAssertEqual(progress.attempted, second)
        XCTAssertEqual(try String(contentsOf: first, encoding: .utf8), "one")
    }

    func testChangedCopyIsNotRemoved() async throws {
        let (_, source, target) = try fixture()
        let file = source.appendingPathComponent("file")
        try Data("original".utf8).write(to: file)
        let history = OperationHistory()
        try await SafeFileOperations(history: history).copyAsync([file], to: target, progress: { _ in })
        let copy = target.appendingPathComponent("file")
        try Data("changed contents".utf8).write(to: copy)
        let item = try history.takeUndo()
        let progress = UndoProgress(paths: item.paths, total: item.total, publish: { _, _ in })
        let rejected = await Task.detached {
            do { try item.action(progress); return false } catch { return true }
        }.value
        XCTAssertTrue(rejected)
        XCTAssertTrue(progress.completed.isEmpty)
        XCTAssertEqual(try String(contentsOf: copy, encoding: .utf8), "changed contents")
    }

    func testOperationHistoryEnforcesMaxItemCountAndEvictsOldest() {
        let history = OperationHistory(maxItemCount: 3, maxRetainedEntryCount: 1_000)
        let firstTransferID = UUID()
        TransferUndoOrigin.$current.withValue(firstTransferID) {
            history.record("1", paths: [URL(fileURLWithPath: "/tmp/1")]) {}
        }
        for step in 2...5 {
            history.record("\(step)", paths: [URL(fileURLWithPath: "/tmp/\(step)")]) {}
        }

        XCTAssertEqual(history.items.count, 3)
        XCTAssertEqual(history.items.map(\.description), ["5", "4", "3"])
        XCTAssertFalse(history.canUndo(originTransferID: firstTransferID))
    }

    func testOperationHistoryEnforcesRetainedEntryCapWhileKeepingNewest() {
        let history = OperationHistory(maxItemCount: 50, maxRetainedEntryCount: 100)
        history.record("A", paths: [URL(fileURLWithPath: "/tmp/a")], retainedEntryCount: 60) {}
        history.record("B", paths: [URL(fileURLWithPath: "/tmp/b")], retainedEntryCount: 60) {}

        XCTAssertEqual(history.items.map(\.description), ["B"])
        XCTAssertEqual(history.retainedEntryCount, 60)

        // A single entry exceeding the cap is still retained as the newest undoable operation.
        history.record("C", paths: [URL(fileURLWithPath: "/tmp/c")], retainedEntryCount: 250) {}
        XCTAssertEqual(history.items.map(\.description), ["C"])
        XCTAssertEqual(history.retainedEntryCount, 250)

        // Recording a subsequent normal entry evicts the oversized older entry.
        history.record("D", paths: [URL(fileURLWithPath: "/tmp/d")], retainedEntryCount: 10) {}
        XCTAssertEqual(history.items.map(\.description), ["D"])
        XCTAssertEqual(history.retainedEntryCount, 10)
    }
}
