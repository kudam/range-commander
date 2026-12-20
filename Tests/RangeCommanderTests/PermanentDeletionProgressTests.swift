import AppKit
import XCTest
@testable import RangeCommander

/// Running permanent deletion: progress, Cancel between top-level items and its history row.
/// Every test deletes only disposable files that it created itself; nothing reaches the Trash.
@MainActor
final class PermanentDeletionProgressTests: XCTestCase {
    func testCancelBetweenTopLevelItemsKeepsTheRestAndReportsBoth() async throws {
        let root = try makeRoot()
        let items = try makeFiles(["a.txt", "b.txt", "c.txt"], in: root)
        let snapshot = try PermanentFileDeletion.captureSnapshot(root: root, sources: items)
        let targets = snapshot.targets
        let identity = snapshot.rootIdentity
        let error = await Task.detached { () -> Error? in
            do {
                try PermanentFileDeletion.remove(targets, from: root, expectedRootIdentity: identity, progress: { completed in
                    // Cancels this worker after its first item, as the Cancel button does.
                    if completed == 1 { withUnsafeCurrentTask { $0?.cancel() } }
                })
                return nil
            } catch { return error }
        }.value

        XCTAssertFalse(exists(items[0]))
        XCTAssertTrue(exists(items[1]), "Cancel must stop before the next top-level item")
        XCTAssertTrue(exists(items[2]))
        let failure = try XCTUnwrap(error as? PermanentDeletionFailure, "Unexpected result: \(String(describing: error))")
        XCTAssertTrue(failure.wasCancelled)
        XCTAssertEqual(failure.completed.map(\.lastPathComponent), ["a.txt"])
        XCTAssertEqual(failure.remaining.map(\.lastPathComponent), ["b.txt", "c.txt"])
        let message = try XCTUnwrap(failure.errorDescription)
        XCTAssertTrue(message.contains(L10n.string("delete.permanent.notRestored")), message)
        XCTAssertTrue(message.contains(L10n.string("transfers.cancelled")), message)
    }

    func testCancelBeforeTheFirstItemDeletesNothing() async throws {
        let root = try makeRoot()
        let items = try makeFiles(["a.txt", "b.txt"], in: root)
        let snapshot = try PermanentFileDeletion.captureSnapshot(root: root, sources: items)
        let targets = snapshot.targets
        let identity = snapshot.rootIdentity
        let error = await Task.detached { () -> Error? in
            withUnsafeCurrentTask { $0?.cancel() }
            do {
                try PermanentFileDeletion.remove(targets, from: root, expectedRootIdentity: identity)
                return nil
            } catch { return error }
        }.value

        XCTAssertTrue(exists(items[0]))
        XCTAssertTrue(exists(items[1]))
        let failure = try XCTUnwrap(error as? PermanentDeletionFailure, "Unexpected result: \(String(describing: error))")
        XCTAssertTrue(failure.wasCancelled)
        XCTAssertEqual(failure.completed, [])
        XCTAssertEqual(failure.remaining.map(\.lastPathComponent), ["a.txt", "b.txt"])
    }

    func testRunningDeletionIsVisibleAndCancelStopsBeforeTheNextItem() async throws {
        let root = try makeRoot()
        let items = try makeFiles(["a.txt", "b.txt"], in: root)
        let model = makeModel()
        try await select(items, in: model, root: root)
        let gate = DeletionGate()
        addTeardownBlock { gate.release() }
        model.permanentDeletionRunner = { targets, root, identity, progress in
            try PermanentFileDeletion.remove(targets, from: root, expectedRootIdentity: identity, progress: { completed in
                progress(completed)
                if completed == 1 { gate.wait() }
            })
        }
        model.requestPermanentDelete()
        try await waitUntil("deletion dialog") { model.showPermanentDeleteConfirmation }
        model.confirmPermanentDelete()

        XCTAssertTrue(model.isPermanentDeleteRunning)
        XCTAssertEqual(model.permanentDeleteProgress, PermanentDeleteProgress(total: 2, completed: 0))
        XCTAssertEqual(model.transferActivityCount, 1, "The Transfers dock must count the running deletion")
        try await waitUntil("first item deleted") { model.permanentDeleteProgress?.completed == 1 }
        XCTAssertFalse(exists(items[0]))
        XCTAssertTrue(exists(items[1]))

        model.cancelPermanentDelete()
        XCTAssertEqual(model.permanentDeleteProgress?.isCancelling, true)
        gate.release()
        try await waitUntil("deletion end") { !model.isMutationBusy }

        XCTAssertTrue(exists(items[1]), "Cancel must stop before the next top-level item")
        XCTAssertNil(model.permanentDeleteProgress)
        XCTAssertFalse(model.isPermanentDeleteRunning)
        XCTAssertEqual(model.transferActivityCount, 0)
        XCTAssertNoThrow(try model.validateMutationPaths([items[1]]), "The reservation must be released")
        let message = try XCTUnwrap(model.errorMessage)
        XCTAssertTrue(message.contains(L10n.string("delete.permanent.notRestored")), message)
        XCTAssertTrue(message.contains(L10n.string("delete.permanent.completed", 1)), message)
        XCTAssertTrue(message.contains("b.txt"), message)
        let row = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(row.title, L10n.string("mutation.permanentDelete"))
        XCTAssertEqual(row.outcome, .cancelled)
        XCTAssertNil(row.originTransferID)
        XCTAssertFalse(row.canUndo(in: model.history))
        XCTAssertFalse(model.history.canUndo)
    }

    func testCompletedDeletionAddsAHistoryRowWithoutUndo() async throws {
        let root = try makeRoot()
        let items = try makeFiles(["a.txt", "b.txt"], in: root)
        let model = makeModel()
        try await select(items, in: model, root: root)
        model.requestPermanentDelete()
        try await waitUntil("deletion dialog") { model.showPermanentDeleteConfirmation }
        model.confirmPermanentDelete()
        try await waitUntil("deletion end") { !model.isMutationBusy }

        XCTAssertFalse(exists(items[0]))
        XCTAssertFalse(exists(items[1]))
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(model.completedTransfers.count, 1)
        let row = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(row.title, L10n.string("mutation.permanentDelete"))
        XCTAssertEqual(row.outcome, .completed)
        XCTAssertTrue(row.detail.contains("a.txt") && row.detail.contains("b.txt"), row.detail)
        XCTAssertNil(row.originTransferID)
        XCTAssertFalse(row.canUndo(in: model.history))
        XCTAssertFalse(model.history.canUndo, "Permanent deletion must not claim app Undo history")

        // Edit > Undo (Command-Z) has nothing to undo and must not touch the deleted paths.
        model.undo()
        XCTAssertNil(model.mutationState)
        XCTAssertFalse(exists(items[0]))
        XCTAssertFalse(exists(items[1]))
        XCTAssertEqual(model.completedTransfers.count, 1)
    }

    // MARK: Helpers

    private func makeRoot() throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RangeCommanderTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeFiles(_ names: [String], in root: URL) throws -> [URL] {
        try names.map { name in
            let url = root.appendingPathComponent(name)
            try Data(name.utf8).write(to: url)
            return url
        }
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    private func makeModel() -> AppModel {
        let store = try! isolatedTestDefaults()
        let defaults = store.defaults
        let suite = store.suiteName
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("\(suite)-pasteboard"))
        addTeardownBlock { @MainActor in
            pasteboard.releaseGlobally()
        }
        return AppModel(previewService: InertPreviewService(), userDefaults: defaults,
                        fileClipboardPasteboard: pasteboard, fileOperationCalls: isolatedTrashCalls())
    }

    private func select(_ items: [URL], in model: AppModel, root: URL) async throws {
        model.activate(.left)
        let panel = model.leftPanel
        panel.navigate(to: root)
        try await waitUntil("panel") { !panel.isLoading && panel.entries.count >= items.count }
        let names = Set(items.map(\.lastPathComponent))
        panel.selection = Set(panel.entries.filter { names.contains($0.name) }.map(\.id))
        XCTAssertEqual(panel.selection.count, items.count)
    }
}

/// Holds the deletion worker after an item until the test has pressed Cancel.
private final class DeletionGate: @unchecked Sendable {
    private let semaphore = DispatchSemaphore(value: 0)
    private let lock = NSLock()
    private var released = false

    func wait() {
        lock.lock()
        let isReleased = released
        lock.unlock()
        if !isReleased { semaphore.wait() }
    }

    func release() {
        lock.lock()
        defer { lock.unlock() }
        guard !released else { return }
        released = true
        semaphore.signal()
    }
}
