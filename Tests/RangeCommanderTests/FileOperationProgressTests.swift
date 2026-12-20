import CryptoKit
import Foundation
import XCTest
@testable import RangeCommander

final class FileOperationProgressTests: XCTestCase {
    func testTransferRateUsesOneSecondWindowsForBurstySamples() {
        var smoother = TransferRateSmoother()
        XCTAssertNil(smoother.update(bytes: 0, uptime: 10))
        for i in 1...99 {
            XCTAssertNil(smoother.update(bytes: Int64(i * 10), uptime: 10 + Double(i) / 100))
        }
        XCTAssertEqual(smoother.update(bytes: 1_000, uptime: 11), 1_000)
        for i in 1...99 {
            XCTAssertEqual(smoother.update(bytes: Int64(1_000 + i * 10), uptime: 11 + Double(i) / 100), 1_000)
        }
        XCTAssertEqual(smoother.update(bytes: 2_000, uptime: 12), 1_000)
        XCTAssertEqual(smoother.update(bytes: 1_500, uptime: 11.5), 1_000)
    }

    @MainActor
    func testUpdateFileOperationProgressPreservesFinal100PercentWithinThrottleWindowAndSameUptime() {
        let defaults = try! isolatedTestDefaults().defaults
        let model = AppModel(previewService: InertPreviewService(), userDefaults: defaults)
        let id = UUID()
        model.mutationState = MutationState(id: id, progress: MutationProgress(kind: .copy, completed: 0, total: 1))
        model.lastProgressPublishUptime = 0
        model.lastProgressSampleUptime = 0

        model.updateFileOperationProgress(
            FileOperationProgress(kind: .copy, completed: 0, total: 1, completedBytes: 500, totalBytes: 1_000),
            id: id,
            uptime: 100.0
        )
        XCTAssertEqual(model.mutationState?.progress.fraction, 0.5)

        // Intermediate update within the 0.25s throttle window stays throttled.
        model.updateFileOperationProgress(
            FileOperationProgress(kind: .copy, completed: 0, total: 1, completedBytes: 800, totalBytes: 1_000),
            id: id,
            uptime: 100.1
        )
        XCTAssertEqual(model.mutationState?.progress.fraction, 0.5)

        // Final 100% update at the exact same uptime and within 0.25s must still be delivered.
        model.updateFileOperationProgress(
            FileOperationProgress(kind: .copy, completed: 1, total: 1, completedBytes: 1_000, totalBytes: 1_000),
            id: id,
            uptime: 100.1
        )
        XCTAssertEqual(model.mutationState?.progress.completed, 1)
        XCTAssertEqual(model.mutationState?.progress.total, 1)
        XCTAssertEqual(model.mutationState?.progress.completedBytes, 1_000)
        XCTAssertEqual(model.mutationState?.progress.fraction, 1.0)

        // Stale samples older than lastProgressSampleUptime (e.g. pre-pause) remain ignored.
        model.mutationState = MutationState(id: id, progress: MutationProgress(kind: .copy, completed: 0, total: 1))
        model.lastProgressSampleUptime = 200.0
        model.updateFileOperationProgress(
            FileOperationProgress(kind: .copy, completed: 1, total: 1, completedBytes: 1_000, totalBytes: 1_000),
            id: id,
            uptime: 199.9
        )
        XCTAssertEqual(model.mutationState?.progress.completed, 0)
    }

    func testPermanentDeleteRemovesDirectoryAndSymlinkWithoutFollowingIt() throws {
        let fixture = try Fixture()
        let parent = fixture.root.appendingPathComponent("items", isDirectory: true)
        try FileManager.default.createDirectory(at: parent, withIntermediateDirectories: true)
        let directory = parent.appendingPathComponent("selected-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data("nested".utf8).write(to: directory.appendingPathComponent("nested.txt"))
        let outside = fixture.root.appendingPathComponent("outside.txt")
        try Data("keep".utf8).write(to: outside)
        let link = parent.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)
        let neighbor = parent.appendingPathComponent("neighbor.txt")
        try Data("neighbor".utf8).write(to: neighbor)

        let targets = try [directory, link].map(ConfirmedDeletionTarget.capture)
        try PermanentFileDeletion.remove(targets, from: parent, expectedRootIdentity: FileObjectIdentity.capture(at: parent))

        XCTAssertFalse(FileManager.default.fileExists(atPath: directory.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: link.path))
        XCTAssertEqual(try String(contentsOf: outside, encoding: .utf8), "keep")
        XCTAssertEqual(try String(contentsOf: neighbor, encoding: .utf8), "neighbor")
    }

    func testPermanentDeleteRejectsChangedIdentityAndShareRootBeforeSideEffects() throws {
        let fixture = try Fixture()
        XCTAssertTrue(PermanentFileDeletion.isMountedVolumeRoot(URL(fileURLWithPath: "/")))
        XCTAssertFalse(PermanentFileDeletion.isMountedVolumeRoot(fixture.root))
        let target = fixture.root.appendingPathComponent("selected.txt")
        try Data("original".utf8).write(to: target)
        let confirmed = try ConfirmedDeletionTarget.capture(target)
        try FileManager.default.removeItem(at: target)
        try Data("replacement".utf8).write(to: target)

        let rootIdentity = try FileObjectIdentity.capture(at: fixture.root)
        XCTAssertThrowsError(try PermanentFileDeletion.remove([confirmed], from: fixture.root, expectedRootIdentity: rootIdentity))
        XCTAssertEqual(try String(contentsOf: target, encoding: .utf8), "replacement")

        let rootConfirmation = try ConfirmedDeletionTarget.capture(fixture.root)
        XCTAssertThrowsError(try PermanentFileDeletion.remove([rootConfirmation], from: fixture.root, expectedRootIdentity: rootIdentity))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
    }

    @MainActor
    func testLargeRegularFileCopyReportsIncrementalNativeBytesAndPreservesContents() async throws {
        let fixture = try Fixture()
        let sourceDirectory = fixture.root.appendingPathComponent("source", isDirectory: true)
        let destinationDirectory = fixture.root.appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destinationDirectory, withIntermediateDirectories: true)
        let source = sourceDirectory.appendingPathComponent("large.bin")
        let size = 64 * 1_024 * 1_024
        let block = Data(repeating: 0x5a, count: 1_024 * 1_024)
        let handle = try FileHandle(forWritingTo: createEmptyFile(at: source))
        for _ in 0..<64 { try handle.write(contentsOf: block) }
        try handle.close()

        let progress = LockedProgress()
        let operations = SafeFileOperations(history: OperationHistory(), calls: withoutClones)
        try await operations.copyAsync([source], to: destinationDirectory) { value in
            progress.append(value)
        }
        let values = progress.values
        let byteCallbacks = values.compactMap(\.completedBytes)
        XCTAssertGreaterThanOrEqual(byteCallbacks.filter { $0 > 0 && $0 < Int64(size) }.count, 2)
        XCTAssertEqual(values.compactMap(\.totalBytes).last, Int64(size))
        let destination = destinationDirectory.appendingPathComponent(source.lastPathComponent)
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: source)), SHA256.hash(data: try Data(contentsOf: destination)))
    }

    private func createEmptyFile(at url: URL) throws -> URL {
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data()))
        return url
    }
}

private final class Fixture {
    let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RangeCommanderFileOps-\(UUID().uuidString)", isDirectory: true)
    init() throws { try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true) }
    deinit { try? FileManager.default.removeItem(at: root) }
}

private final class LockedProgress: @unchecked Sendable {
    private let lock = NSLock()
    private var storage: [FileOperationProgress] = []
    var values: [FileOperationProgress] { lock.lock(); defer { lock.unlock() }; return storage }
    func append(_ value: FileOperationProgress) { lock.lock(); defer { lock.unlock() }; storage.append(value) }
}
