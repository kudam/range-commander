import AppKit
import CryptoKit
import XCTest
@testable import RangeCommander

@MainActor
final class TransferPauseTests: XCTestCase {
    func testLargeFileResumesSameOutputAndUndoRemovesIt() async throws {
        let f = try fixture()
        let source = try largeFile(in: f.source)
        let output = f.target.appendingPathComponent(source.lastPathComponent)
        let paused = expectation(description: "native callback acknowledged pause")
        let control = LocalTransferControl { paused.fulfill() }
        let samples = PauseSamples()
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history, calls: withoutClones)
        let task = Task {
            try await LocalTransferControl.$current.withValue(control) {
                try await operations.copyAsync([source], to: f.target) { value in
                    if samples.appendAndPause(value) { control.pause() }
                }
            }
        }
        defer { control.resume(); task.cancel() }
        await fulfillment(of: [paused], timeout: 10)
        XCTAssertEqual(control.phase, .paused)
        let identity = try FileObjectIdentity.capture(at: output)
        let size = try FileManager.default.attributesOfItem(atPath: output.path)[.size] as? NSNumber
        XCTAssertGreaterThan(size?.intValue ?? 0, 0)
        XCTAssertLessThan(size?.intValue ?? .max, 32 * 1_024 * 1_024)
        let count = samples.count
        try await Task.sleep(for: .milliseconds(80))
        XCTAssertEqual(samples.count, count, "No bytes are reported while paused")
        XCTAssertEqual(try FileManager.default.attributesOfItem(atPath: output.path)[.size] as? NSNumber, size)
        control.resume()
        _ = try await task.value
        let resumedIdentity = try FileObjectIdentity.capture(at: output)
        // COPYFILE_ALL restores the source birth time after the data phase.
        XCTAssertEqual(identity.device, resumedIdentity.device)
        XCTAssertEqual(identity.inode, resumedIdentity.inode, "Resume must retain the open output, not restart it")
        XCTAssertEqual(try digest(source), try digest(output))
        XCTAssertTrue(samples.isMonotonic)
        try history.undo()
        XCTAssertFalse(FileManager.default.fileExists(atPath: output.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testManySmallFilesResumeWithoutRepeatingCompletedItem() async throws {
        let f = try fixture()
        let files = try (0..<120).map { i -> URL in
            let url = f.source.appendingPathComponent("item-\(i).txt")
            try Data("item \(i)".utf8).write(to: url)
            return url
        }
        let paused = expectation(description: "between selected items")
        let control = LocalTransferControl { paused.fulfill() }
        let operations = SafeFileOperations(history: OperationHistory())
        let once = PauseSamples()
        let task = Task {
            try await LocalTransferControl.$current.withValue(control) {
                try await operations.copyAsync(files, to: f.target) { value in
                    if value.completed == 1 && once.requestOnce() { control.pause() }
                }
            }
        }
        defer { control.resume(); task.cancel() }
        await fulfillment(of: [paused], timeout: 10)
        let first = f.target.appendingPathComponent(files[0].lastPathComponent)
        let identity = try FileObjectIdentity.capture(at: first)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.target.path).count, 1)
        control.resume()
        _ = try await task.value
        XCTAssertTrue(identity.matches(at: first))
        for file in files { XCTAssertEqual(try digest(file), try digest(f.target.appendingPathComponent(file.lastPathComponent))) }
    }

    func testRecursiveSmallFilesPauseInsideSelectedDirectory() async throws {
        let f = try fixture()
        let folder = f.source.appendingPathComponent("tree")
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        for i in 0..<200 { try Data("small \(i)".utf8).write(to: folder.appendingPathComponent("\(i).txt")) }
        let paused = expectation(description: "inside recursive copy")
        let control = LocalTransferControl { paused.fulfill() }
        let samples = PauseSamples()
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history)
        let task = Task {
            try await LocalTransferControl.$current.withValue(control) {
                try await operations.copyAsync([folder], to: f.target) { if samples.appendAndPause($0) { control.pause() } }
            }
        }
        defer { control.resume(); task.cancel() }
        await fulfillment(of: [paused], timeout: 10)
        let output = f.target.appendingPathComponent("tree")
        XCTAssertLessThan(try FileManager.default.contentsOfDirectory(atPath: output.path).count, 200)
        control.resume()
        _ = try await task.value
        for i in 0..<200 { XCTAssertEqual(try digest(folder.appendingPathComponent("\(i).txt")), try digest(output.appendingPathComponent("\(i).txt"))) }
        try history.undo()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.target.path), [])
    }

    func testCancelPausedRegularFileRollsBack() async throws { try await cancelPausedCopy(recursive: false, replace: false) }
    func testCancelPausedReplacementRestoresOriginal() async throws { try await cancelPausedCopy(recursive: false, replace: true) }
    func testCancelPausedRecursiveReplacementRestoresOriginal() async throws { try await cancelPausedCopy(recursive: true, replace: true) }

    private func cancelPausedCopy(recursive: Bool, replace: Bool) async throws {
        let f = try fixture()
        let folder = f.source.appendingPathComponent("tree")
        if recursive { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false) }
        let file = try largeFile(in: recursive ? folder : f.source)
        let source = recursive ? folder : file
        let destination = f.target.appendingPathComponent(source.lastPathComponent)
        let original = Data("original destination".utf8)
        if replace { try original.write(to: destination) }
        let paused = expectation(description: "pause before cancellation")
        let control = LocalTransferControl { paused.fulfill() }
        let samples = PauseSamples()
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history, calls: withoutClones)
        let task = Task {
            try await LocalTransferControl.$current.withValue(control) {
                try await operations.copyAsync([source], to: f.target, progress: {
                    if samples.appendAndPause($0) { control.pause() }
                }, resolveConflict: { _, _ in .init(choice: .replace) })
            }
        }
        defer { control.resume(); task.cancel() }
        await fulfillment(of: [paused], timeout: 10)
        task.cancel() // Cancellation handler must wake the native callback without Resume.
        do { _ = try await task.value; XCTFail("Expected cancellation") }
        catch let failure as LocalCopyExecutionFailure {
            XCTAssertTrue(failure.wasCancellation)
            XCTAssertEqual(failure.disposition, .clean)
        }
        XCTAssertFalse(history.canUndo)
        if replace {
            XCTAssertEqual(try Data(contentsOf: destination), original)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.target.path), [source.lastPathComponent])
        } else { XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.target.path), []) }
        XCTAssertEqual(try digest(file), SHA256.hash(data: Data(repeating: 0x5a, count: 32 * 1_024 * 1_024)).description)
    }

    func testPauseDuringConflictWaitsBeforeApplyingDecisionAndUndoRestoresOriginal() async throws {
        let f = try fixture()
        let source = try largeFile(in: f.source)
        let destination = f.target.appendingPathComponent(source.lastPathComponent)
        try Data("original".utf8).write(to: destination)
        let paused = expectation(description: "pause after conflict choice")
        let control = LocalTransferControl { paused.fulfill() }
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history, calls: isolatedTrashCalls())
        let task = Task {
            try await LocalTransferControl.$current.withValue(control) {
                try await operations.copyAsync([source], to: f.target, progress: { _ in }, resolveConflict: { _, _ in
                    control.pause()
                    return .init(choice: .replace)
                })
            }
        }
        defer { control.resume(); task.cancel() }
        await fulfillment(of: [paused], timeout: 10)
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "original")
        control.resume()
        _ = try await task.value
        XCTAssertEqual(try digest(source), try digest(destination))
        try history.undo()
        XCTAssertEqual(try String(contentsOf: destination, encoding: .utf8), "original")
    }

    func testMovePauseResumeAndUndo() async throws { try await movePaused(cancel: false) }
    func testCancelPausedMoveRollsBackCompletedItems() async throws { try await movePaused(cancel: true) }

    private func movePaused(cancel: Bool) async throws {
        let f = try fixture()
        let files = try (0..<4).map { i -> URL in
            let file = f.source.appendingPathComponent("\(i).txt")
            try Data("file \(i)".utf8).write(to: file)
            return file
        }
        let paused = expectation(description: "move boundary")
        let control = LocalTransferControl { paused.fulfill() }
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history)
        let task = Task {
            try await LocalTransferControl.$current.withValue(control) {
                try await operations.moveAsync(files, to: f.target) { if $0.completed == 1 { control.pause() } }
            }
        }
        defer { control.resume(); task.cancel() }
        await fulfillment(of: [paused], timeout: 10)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.target.path), [files[0].lastPathComponent])
        if cancel {
            task.cancel()
            do { try await task.value; XCTFail("Expected cancellation") } catch is CancellationError { }
            XCTAssertFalse(history.canUndo)
        } else {
            control.resume()
            try await task.value
            for i in 0..<4 { XCTAssertEqual(try String(contentsOf: f.target.appendingPathComponent("\(i).txt"), encoding: .utf8), "file \(i)") }
            try history.undo()
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.target.path), [])
        for i in 0..<4 { XCTAssertEqual(try String(contentsOf: files[i], encoding: .utf8), "file \(i)") }
    }

    func testTerminationCancelsPausedTransferWithoutStartingQueue() async throws {
        let f = try fixture()
        _ = try largeFile(in: f.source)
        let defaults = try isolatedTestDefaults().defaults
        // Exercise transfer pause/termination after admission, without a UI prompt.
        defaults.set(false, forKey: "confirmCopyAndMove")
        let model = AppModel(userDefaults: defaults)
        model.leftPanel.navigate(to: f.source)
        model.rightPanel.navigate(to: f.target)
        for _ in 0..<200 where model.leftPanel.entries.isEmpty { try await Task.sleep(for: .milliseconds(10)) }
        model.leftPanel.selection = Set(model.leftPanel.entries.map(\.id))
        model.copySelection()
        XCTAssertTrue(model.hasRunningFileChange)
        model.toggleTransferPause()
        for _ in 0..<200 where model.mutationState?.transferPause != .paused { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertEqual(model.mutationState?.transferPause, .paused)
        XCTAssertFalse(model.isFileOperationQueuePaused)
        XCTAssertNil(model.mutationState?.progress.bytesPerSecond)
        // An unrelated path remains available under #42 while the transfer waits.
        XCTAssertNoThrow(try model.validateMutationPaths([f.root.appendingPathComponent("unrelated")]))
        model.copySelection()
        XCTAssertEqual(model.queuedFileOperations.count, 1)
        model.cancelFileChangesForQuit()
        await model.waitForFileChanges()
        XCTAssertNil(model.mutationState)
        XCTAssertFalse(model.hasRunningFileChange)
        XCTAssertEqual(model.queuedFileOperations.count, 1)
        XCTAssertTrue(model.isFileOperationQueuePaused)
        XCTAssertEqual(model.completedTransfers.first?.outcome, .cancelled)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.target.path), [])
    }

    private func fixture() throws -> (root: URL, source: URL, target: URL) {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RC71-\(UUID())")
        let source = root.appendingPathComponent("source")
        let target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (root, source, target)
    }

    private func largeFile(in directory: URL) throws -> URL {
        let url = directory.appendingPathComponent("large.bin")
        try Data(repeating: 0x5a, count: 32 * 1_024 * 1_024).write(to: url)
        return url
    }

    private func digest(_ url: URL) throws -> String { SHA256.hash(data: try Data(contentsOf: url)).description }
}

private final class PauseSamples: @unchecked Sendable {
    private let lock = NSLock()
    private var values: [Int64] = []
    private var requested = false
    func requestOnce() -> Bool {
        lock.lock(); defer { lock.unlock() }
        if requested { return false }
        requested = true
        return true
    }
    var count: Int { lock.lock(); defer { lock.unlock() }; return values.count }
    var isMonotonic: Bool {
        lock.lock(); defer { lock.unlock() }
        return zip(values, values.dropFirst()).allSatisfy { $0 <= $1 }
    }
    func appendAndPause(_ value: FileOperationProgress) -> Bool {
        lock.lock(); defer { lock.unlock() }
        guard let bytes = value.completedBytes else { return false }
        let first = values.isEmpty
        values.append(bytes)
        return first && bytes > 0
    }
}
