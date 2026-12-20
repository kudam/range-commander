import Foundation
import XCTest
@testable import RangeCommander

/// Moving to the Trash as a tracked operation (#177). Every test uses its own Trash from
/// `isolatedTrashCalls()`; none of them reaches the real Trash.
extension RangeCommanderTests {
    func testTrashRunsOffTheMainActorAsATrackedOperation() async throws {
        let gate = TrashGate(), log = TrashedItemLog(), isolated = isolatedTrashCalls()
        addTeardownBlock { gate.release() }
        var calls = isolated
        calls.trash = { item in
            try gate.pass(item)
            let trashed = try isolated.trash(item)
            log.record(item, trashed)
            return trashed
        }
        let (model, _, files) = try await trashConfirmation(["report.pdf"], calls: calls)
        let file = files[0]

        model.confirmTrash()
        // The Trash call is still held, but the main actor already runs again.
        XCTAssertTrue(model.isMutationBusy, "Trash must run as a tracked mutation, not inside confirmTrash")
        XCTAssertTrue(model.hasRunningFileChange, "Quit protection must wait for a running Trash")
        XCTAssertEqual(model.mutationState?.progress.kind.title, L10n.string("mutation.trash"),
                       "The Transfers dock shows the running Trash")
        XCTAssertFalse(model.guardMutationAvailable(), "Other mutations wait for the Trash")
        XCTAssertThrowsError(try model.validateMutationPaths([file]))
        XCTAssertTrue(model.canEnqueueFileOperation, "Copy and move join the queue as during other operations")
        try await waitUntil("Trash call to start") { gate.hasEntered }
        XCTAssertFalse(gate.wasCalledOnMainThread, "The Trash call must not run on the main thread")
        XCTAssertTrue(FileManager.default.fileExists(atPath: file.path), "The item is still held before its Trash call")

        gate.release()
        try await waitForMutationToFinish(model)
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(FileManager.default.fileExists(atPath: file.path))
        let trashed = try XCTUnwrap(log.trashed(named: "report.pdf"))
        XCTAssertEqual(try String(contentsOf: trashed, encoding: .utf8), "report.pdf")
        XCTAssertEqual(model.completedTransfers.last?.outcome, .completed)
        XCTAssertEqual(model.history.nextDescription, L10n.string("undo.trashItems", 1))

        model.undo()
        try await waitForMutationToFinish(model)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try String(contentsOf: file, encoding: .utf8), "report.pdf")
        XCTAssertFalse(FileManager.default.fileExists(atPath: trashed.path))
    }

    func testTrashUndoRefusesAReplacedItemAndMovesNothing() async throws {
        let log = TrashedItemLog(), isolated = isolatedTrashCalls()
        var calls = isolated
        calls.trash = { item in
            let trashed = try isolated.trash(item)
            log.record(item, trashed)
            return trashed
        }
        let (model, root, files) = try await trashConfirmation(["notes.txt", "report.pdf"], calls: calls)
        model.confirmTrash()
        try await waitForMutationToFinish(model)
        XCTAssertNil(model.errorMessage)
        let trashedNotes = try XCTUnwrap(log.trashed(named: "notes.txt"))
        let trashedReport = try XCTUnwrap(log.trashed(named: "report.pdf"))
        let identity = try FileObjectIdentity.capture(at: trashedReport)

        // The Trash is emptied and another report.pdf lands at the same place.
        try FileManager.default.removeItem(at: trashedReport)
        try Data("foreign".utf8).write(to: trashedReport)
        XCTAssertNotEqual(try FileObjectIdentity.capture(at: trashedReport), identity)

        model.undo()
        try await waitForMutationToFinish(model)
        XCTAssertEqual(model.errorMessage, FileManagerError.itemChangedSinceOperation(trashedReport).localizedDescription)
        XCTAssertTrue(model.errorMessage?.contains("report.pdf") == true, String(describing: model.errorMessage))
        XCTAssertEqual(try String(contentsOf: trashedReport, encoding: .utf8), "foreign")
        XCTAssertEqual(try String(contentsOf: trashedNotes, encoding: .utf8), "notes.txt",
                       "Nothing moves before every item is checked")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path), [])
        XCTAssertTrue(model.history.canUndo, "A refused Undo stays available")
        XCTAssertEqual(files.count, 2)
    }

    func testTrashRollbackReturnsOnlyVerifiedItems() async throws {
        let log = TrashedItemLog(), isolated = isolatedTrashCalls()
        var calls = isolated
        calls.trash = { item in
            if item.lastPathComponent == "c.txt" {
                // Another a.txt replaces the trashed one, then the next item fails.
                if let trashedA = log.trashed(named: "a.txt") {
                    try FileManager.default.removeItem(at: trashedA)
                    try Data("foreign".utf8).write(to: trashedA)
                }
                throw CocoaError(.fileWriteNoPermission)
            }
            let trashed = try isolated.trash(item)
            log.record(item, trashed)
            return trashed
        }
        let (model, root, files) = try await trashConfirmation(["a.txt", "b.txt", "c.txt"], calls: calls)
        model.confirmTrash()
        try await waitForMutationToFinish(model)

        let trashedA = try XCTUnwrap(log.trashed(named: "a.txt"))
        let trashedB = try XCTUnwrap(log.trashed(named: "b.txt"))
        XCTAssertEqual(model.errorMessage, FileManagerError.rollbackFailed(trashedA).localizedDescription)
        XCTAssertEqual(try String(contentsOf: trashedA, encoding: .utf8), "foreign", "The foreign item stays in the Trash")
        XCTAssertFalse(FileManager.default.fileExists(atPath: files[0].path), "The foreign item is never moved back")
        XCTAssertEqual(try String(contentsOf: files[1], encoding: .utf8), "b.txt", "A verified item is returned")
        XCTAssertFalse(FileManager.default.fileExists(atPath: trashedB.path))
        XCTAssertEqual(try String(contentsOf: files[2], encoding: .utf8), "c.txt")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["b.txt", "c.txt"])
        XCTAssertFalse(model.history.canUndo)
        XCTAssertEqual(model.completedTransfers.last?.outcome, .failed)
    }

    func testCancelledTrashReturnsTrashedItemsAndStopsBeforeTheNext() async throws {
        let gate = TrashGate(), log = TrashedItemLog(), isolated = isolatedTrashCalls()
        addTeardownBlock { gate.release() }
        var calls = isolated
        calls.trash = { item in
            try gate.pass(item)
            let trashed = try isolated.trash(item)
            log.record(item, trashed)
            return trashed
        }
        let (model, root, files) = try await trashConfirmation(["a.txt", "b.txt"], calls: calls)
        model.confirmTrash()
        XCTAssertTrue(model.isMutationBusy)
        try await waitUntil("Trash call to start") { gate.hasEntered }

        model.cancelMutation()
        XCTAssertEqual(model.mutationState?.isCancelling, true)
        gate.release()
        try await waitForMutationToFinish(model)

        XCTAssertEqual(gate.items.map(\.lastPathComponent), ["a.txt"], "Cancellation stops between items")
        let trashedA = try XCTUnwrap(log.trashed(named: "a.txt"))
        XCTAssertFalse(FileManager.default.fileExists(atPath: trashedA.path))
        XCTAssertEqual(try String(contentsOf: files[0], encoding: .utf8), "a.txt", "A cancelled Trash returns its items")
        XCTAssertEqual(try String(contentsOf: files[1], encoding: .utf8), "b.txt")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["a.txt", "b.txt"])
        XCTAssertNil(model.errorMessage)
        XCTAssertFalse(model.history.canUndo)
        XCTAssertEqual(model.completedTransfers.last?.outcome, .cancelled)
    }

    /// A model whose left panel shows new files with these names, all selected and waiting for
    /// the Trash confirmation.
    private func trashConfirmation(_ names: [String], calls: FileOperationCalls) async throws -> (AppModel, URL, [URL]) {
        let root = try temporaryDirectory()
        let files = try names.map { name -> URL in
            let url = root.appendingPathComponent(name)
            try Data(name.utf8).write(to: url)
            return url
        }
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                             fileOperationCalls: calls)
        model.leftPanel.navigate(to: root)
        try await waitForPanel(model.leftPanel)
        model.activate(.left)
        model.leftPanel.selection = Set(files.map(\.path))
        model.requestTrash()
        XCTAssertTrue(model.showTrashConfirmation)
        XCTAssertEqual(model.localTrashConfirmationSummary?.itemCount, names.count)
        return (model, root, files)
    }
}

/// Holds the first Trash call until the test releases it, and records every call.
private final class TrashGate: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [URL] = []
    private var onMainThread = false
    private var entered = false
    private let released = DispatchSemaphore(value: 0)

    var hasEntered: Bool { lock.withLock { entered } }
    var wasCalledOnMainThread: Bool { lock.withLock { onMainThread } }
    var items: [URL] { lock.withLock { recorded } }

    func pass(_ item: URL) throws {
        let isFirst = lock.withLock { () -> Bool in
            recorded.append(item)
            onMainThread = onMainThread || Thread.isMainThread
            defer { entered = true }
            return !entered
        }
        guard isFirst else { return }
        // A Trash call on the main thread would block the test, so the wait has a limit.
        guard released.wait(timeout: .now() + 3) == .success else { throw CocoaError(.userCancelled) }
    }

    func release() { released.signal() }
}

/// Where each item went in the test's own Trash.
private final class TrashedItemLog: @unchecked Sendable {
    private let lock = NSLock()
    private var places: [String: URL] = [:]

    func record(_ item: URL, _ trashed: URL?) {
        lock.withLock { places[item.lastPathComponent] = trashed }
    }

    func trashed(named name: String) -> URL? { lock.withLock { places[name] } }
}
