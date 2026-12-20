import Darwin
import Foundation
import XCTest
@testable import RangeCommander

/// Renames run off the main actor, and their Undo receipt is the identity of the item and of its
/// folder, not a listing of everything below it.
@MainActor
final class RenameOffMainActorTests: XCTestCase {
    func testFolderWithUnreadableChildIsRenamedAndUndone() throws {
        let root = try temporaryDirectory()
        let folder = root.appendingPathComponent("box", isDirectory: true)
        let renamed = root.appendingPathComponent("renamed", isDirectory: true)
        let locked = folder.appendingPathComponent("locked", isDirectory: true)
        try FileManager.default.createDirectory(at: locked, withIntermediateDirectories: true)
        try Data("inside".utf8).write(to: locked.appendingPathComponent("secret.txt"))
        try Data("visible".utf8).write(to: folder.appendingPathComponent("visible.txt"))
        let lockedPlaces = [locked, renamed.appendingPathComponent("locked", isDirectory: true)]
        // Runs before the temporary folder is removed, so that it can be removed.
        addTeardownBlock { for place in lockedPlaces { chmod(place.path, 0o755) } }
        XCTAssertEqual(chmod(locked.path, 0), 0)

        let history = OperationHistory()
        let service = BatchRenameService(history: history)
        let plan = service.previewSingle(source: folder, newName: "renamed")
        XCTAssertEqual(plan.status, .ready)
        XCTAssertEqual(try service.apply([plan]), 1)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.path))
        XCTAssertEqual(try Data(contentsOf: renamed.appendingPathComponent("visible.txt")), Data("visible".utf8))
        XCTAssertTrue(history.canUndo)

        try history.undo()
        XCTAssertFalse(FileManager.default.fileExists(atPath: renamed.path))
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("visible.txt")), Data("visible".utf8))
        XCTAssertEqual(chmod(locked.path, 0o755), 0)
        XCTAssertEqual(try Data(contentsOf: locked.appendingPathComponent("secret.txt")), Data("inside".utf8))
        XCTAssertFalse(history.canUndo)
    }

    func testRenameAndItsUndoReceiptRunOffTheMainThread() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("note.txt")
        let renamed = root.appendingPathComponent("renamed.txt")
        try Data("note".utf8).write(to: source)
        let log = ThreadLog()
        var calls = FileOperationCalls()
        let real = calls.renameExclusively
        calls.renameExclusively = { first, name, second, newName in
            log.append(Thread.isMainThread)
            return real(first, name, second, newName)
        }
        let model = makeModel(calls: calls)

        let plan = model.renameService.previewSingle(source: source, newName: renamed.lastPathComponent)
        try await model.applyRename([plan])
        XCTAssertFalse(log.values.isEmpty)
        XCTAssertEqual(log.values.filter { $0 }.count, 0, "Renamed on the main thread")
        XCTAssertEqual(try Data(contentsOf: renamed), Data("note".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(model.history.canUndo)
    }

    func testCancelBeforeTheFirstRenameChangesNothing() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("note.txt")
        let renamed = root.appendingPathComponent("renamed.txt")
        try Data("note".utf8).write(to: source)
        let log = ThreadLog()
        var calls = FileOperationCalls()
        let real = calls.renameExclusively
        calls.renameExclusively = { first, name, second, newName in
            log.append(Thread.isMainThread)
            return real(first, name, second, newName)
        }
        let model = makeModel(calls: calls)
        let plan = model.renameService.previewSingle(source: source, newName: renamed.lastPathComponent)

        // The sheet cancels its task while the rename is being prepared.
        let sheetTask = Task { try await model.applyRename([plan]) }
        sheetTask.cancel()
        let result = await sheetTask.result
        XCTAssertThrowsError(try result.get()) { XCTAssertTrue($0 is CancellationError, "\($0)") }

        // The worker itself stops just before its first change on disk.
        let service = model.renameService
        let workerError = await Task.detached { () -> Error? in
            withUnsafeCurrentTask { $0?.cancel() }
            do { _ = try service.rename([plan]); return nil } catch { return error }
        }.value
        XCTAssertTrue(workerError is CancellationError, "\(String(describing: workerError))")

        XCTAssertTrue(log.values.isEmpty)
        XCTAssertEqual(try Data(contentsOf: source), Data("note".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: renamed.path))
        XCTAssertFalse(model.history.canUndo)
        XCTAssertFalse(model.isRenameRunning)
        XCTAssertNoThrow(try model.validateMutationPaths([source, renamed]))
    }

    func testUndoRefusesARenamedItemInAReplacedFolder() throws {
        let root = try temporaryDirectory()
        let folder = root.appendingPathComponent("box", isDirectory: true)
        let moved = root.appendingPathComponent("box-old", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("note".utf8).write(to: folder.appendingPathComponent("a.txt"))
        let history = OperationHistory()
        let service = BatchRenameService(history: history)
        try service.apply([service.previewSingle(source: folder.appendingPathComponent("a.txt"), newName: "b.txt")])

        // The same item is back at its new path, but in another folder of the same name.
        try FileManager.default.moveItem(at: folder, to: moved)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.moveItem(at: moved.appendingPathComponent("b.txt"), to: folder.appendingPathComponent("b.txt"))
        XCTAssertThrowsError(try history.undo()) { error in
            guard case FileManagerError.itemChangedSinceOperation(let url) = error else { return XCTFail("\(error)") }
            XCTAssertEqual(url.standardizedFileURL.path, folder.standardizedFileURL.path)
        }
        XCTAssertEqual(try Data(contentsOf: folder.appendingPathComponent("b.txt")), Data("note".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: folder.appendingPathComponent("a.txt").path))
        XCTAssertTrue(history.canUndo)
    }

    // MARK: - Helpers

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RenameOffMainActorTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func makeModel(calls: FileOperationCalls) -> AppModel {
        let defaults = try! isolatedTestDefaults().defaults
        return AppModel(previewService: InertPreviewService(), userDefaults: defaults,
                        fileOperationCalls: isolatedTrashCalls(calls))
    }
}

private final class ThreadLog: @unchecked Sendable {
    private let lock = NSLock()
    private var recorded: [Bool] = []

    func append(_ isMainThread: Bool) { lock.withLock { recorded.append(isMainThread) } }
    var values: [Bool] { lock.withLock { recorded } }
}
