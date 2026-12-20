import CryptoKit
import Foundation
@preconcurrency import AppKit
import SwiftUI
import Darwin
import XCTest
import ZIPFoundation
import KeyboardShortcuts
@testable import RangeCommander

@MainActor
final class NativeRecursiveCopyProgressTests: XCTestCase {
    func testSelectedDirectoryReportsNativeByteProgressAndPreservesTreeEntries() async throws {
        let (root, source, target) = try fixture()
        let directory = source.appendingPathComponent("bundle", isDirectory: true)
        let nested = directory.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: directory.appendingPathComponent("empty", isDirectory: true),
                                               withIntermediateDirectories: false)
        let large = nested.appendingPathComponent("large.bin")
        let contents = try writeDeterministicFile(at: large, size: 48 * 1_024 * 1_024)
        let expectedDate = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.posixPermissions: 0o640, .modificationDate: expectedDate],
                                              ofItemAtPath: large.path)
        let outside = root.appendingPathComponent("outside.txt")
        try Data("outside remains intact".utf8).write(to: outside)
        let link = directory.appendingPathComponent("outside-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: outside)

        let recorder = TimedFileOperationProgress()
        let history = OperationHistory()
        try await SafeFileOperations(history: history, calls: withoutClones).copyAsync([directory], to: target) {
            recorder.append($0)
        }

        let copied = target.appendingPathComponent("bundle", isDirectory: true)
        let copiedLarge = copied.appendingPathComponent("nested/large.bin")
        let updates = recorder.values
        assertIncrementalByteProgress(updates, totalBytes: Int64(contents.count))
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: large)), SHA256.hash(data: try Data(contentsOf: copiedLarge)))
        XCTAssertTrue(FileManager.default.fileExists(atPath: copied.appendingPathComponent("empty").path))
        XCTAssertEqual(try FileManager.default.destinationOfSymbolicLink(atPath: copied.appendingPathComponent("outside-link").path), outside.path)
        let attributes = try FileManager.default.attributesOfItem(atPath: copiedLarge.path)
        XCTAssertEqual((attributes[.posixPermissions] as? NSNumber)?.intValue, 0o640)
        XCTAssertEqual(attributes[.modificationDate] as? Date, expectedDate)
        XCTAssertEqual(try Data(contentsOf: outside), Data("outside remains intact".utf8))
        XCTAssertTrue(history.canUndo)
    }

    func testMixedDirectoryAndFileSelectionSharesMonotonicProgressTotal() async throws {
        let (_, source, target) = try fixture()
        let directory = source.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let nested = directory.appendingPathComponent("nested.bin")
        let nestedData = try writeDeterministicFile(at: nested, size: 32 * 1_024 * 1_024)
        let standalone = source.appendingPathComponent("standalone.bin")
        let standaloneData = try writeDeterministicFile(at: standalone, size: 16 * 1_024 * 1_024)
        let recorder = TimedFileOperationProgress()

        try await SafeFileOperations(history: OperationHistory(), calls: withoutClones).copyAsync(
            [directory, standalone], to: target) { recorder.append($0) }

        let updates = recorder.values
        assertIncrementalByteProgress(updates, totalBytes: Int64(nestedData.count + standaloneData.count))
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: nested)),
                       SHA256.hash(data: try Data(contentsOf: target.appendingPathComponent("folder/nested.bin"))))
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: standalone)),
                       SHA256.hash(data: try Data(contentsOf: target.appendingPathComponent("standalone.bin"))))
    }

    func testSkippedConflictReducesProgressTotalWithoutCountingSkippedBytes() async throws {
        let (_, source, target) = try fixture()
        let skipped = source.appendingPathComponent("a-skipped.bin")
        let skippedData = try writeDeterministicFile(at: skipped, size: 12 * 1_024 * 1_024)
        let existing = target.appendingPathComponent(skipped.lastPathComponent)
        try Data("keep existing item".utf8).write(to: existing)
        let remaining = source.appendingPathComponent("b-copied.bin")
        let remainingData = try writeDeterministicFile(at: remaining, size: 32 * 1_024 * 1_024)
        let recorder = TimedFileOperationProgress()

        try await SafeFileOperations(history: OperationHistory()).copyAsync(
            [skipped, remaining], to: target, progress: { recorder.append($0) }, resolveConflict: { _, _ in
                CopyConflictDecision(choice: .skip)
            }
        )

        let updates = recorder.values
        let skippedUpdate = try XCTUnwrap(updates.first { $0.progress.completed == 1 })
        XCTAssertEqual(skippedUpdate.progress.completedBytes, 0)
        XCTAssertEqual(skippedUpdate.progress.totalBytes, Int64(remainingData.count))
        XCTAssertLessThan(skippedUpdate.progress.completedBytes ?? -1, Int64(skippedData.count))

        let byteUpdates = updates.compactMap { entry -> (Int64, Int64, TimeInterval)? in
            guard let completed = entry.progress.completedBytes, let total = entry.progress.totalBytes else { return nil }
            return (completed, total, entry.uptime)
        }
        XCTAssertTrue(byteUpdates.allSatisfy { $0.0 >= 0 && $0.0 <= $0.1 })
        XCTAssertTrue(zip(byteUpdates, byteUpdates.dropFirst()).allSatisfy { $1.0 >= $0.0 })
        XCTAssertEqual(byteUpdates.last?.0, Int64(remainingData.count))
        XCTAssertEqual(byteUpdates.last?.1, Int64(remainingData.count))

        var smoother = TransferRateSmoother()
        let rates = updates.map { entry -> Double? in
            guard let bytes = entry.progress.completedBytes, entry.progress.totalBytes != nil else { return nil }
            return smoother.update(bytes: bytes, uptime: entry.uptime)
        }
        let skippedUpdateIndex = try XCTUnwrap(updates.firstIndex { $0.progress.completed == 1 })
        XCTAssertNil(rates[skippedUpdateIndex],
                     "Skipping a conflict must not produce a byte-rate sample")
        // A fast copy may finish before the first one-second rate window.

        XCTAssertEqual(try Data(contentsOf: existing), Data("keep existing item".utf8))
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: remaining)),
                       SHA256.hash(data: try Data(contentsOf: target.appendingPathComponent(remaining.lastPathComponent))))
    }

    func testCancellationDuringNestedDirectoryFileRollsBackPublishedConflict() async throws {
        let (_, source, target) = try fixture()
        let directory = source.appendingPathComponent("bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        let large = directory.appendingPathComponent("large.bin")
        _ = try writeDeterministicFile(at: large, size: 48 * 1_024 * 1_024)
        let destination = target.appendingPathComponent("bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        try Data("original destination".utf8).write(to: destination.appendingPathComponent("keep.txt"))
        let history = OperationHistory()
        let cancellationRequested = LockedBoolean()

        do {
            try await SafeFileOperations(history: history, calls: withoutClones).copyAsync([directory], to: target, progress: { value in
                if let bytes = value.completedBytes, bytes > 0, cancellationRequested.markIfUnset() {
                    withUnsafeCurrentTask { $0?.cancel() }
                }
            }) { _, _ in .init(choice: .replace) }
            XCTFail("Expected cancellation while copying the nested file")
        } catch let failure as LocalCopyExecutionFailure {
            XCTAssertTrue(failure.wasCancellation)
            XCTAssertEqual(failure.disposition, .clean)
            XCTAssertTrue(failure.affectedPaths.isEmpty)
        }

        XCTAssertTrue(cancellationRequested.isSet)
        XCTAssertEqual(try String(contentsOf: destination.appendingPathComponent("keep.txt"), encoding: .utf8),
                       "original destination")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), ["bundle"])
        XCTAssertFalse(history.canUndo)
    }

    private func fixture() throws -> (URL, URL, URL) {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RCRecursiveCopyProgress-\(UUID())", isDirectory: true)
        let source = root.appendingPathComponent("source", isDirectory: true)
        let target = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return (root, source, target)
    }

    private func writeDeterministicFile(at url: URL, size: Int) throws -> Data {
        XCTAssertTrue(FileManager.default.createFile(atPath: url.path, contents: Data()))
        let handle = try FileHandle(forWritingTo: url)
        defer { try? handle.close() }
        var state: UInt64 = 0x9e3779b97f4a7c15
        var result = Data()
        result.reserveCapacity(size)
        while result.count < size {
            var block = [UInt8](repeating: 0, count: min(1_024 * 1_024, size - result.count))
            for index in block.indices {
                state ^= state << 13
                state ^= state >> 7
                state ^= state << 17
                block[index] = UInt8(truncatingIfNeeded: state)
            }
            let data = Data(block)
            try handle.write(contentsOf: data)
            result.append(data)
        }
        try handle.synchronize()
        return result
    }

    private func assertIncrementalByteProgress(_ updates: [TimedFileOperationProgress.Entry], totalBytes: Int64,
                                               file: StaticString = #filePath, line: UInt = #line) {
        let byteUpdates = updates.compactMap { entry -> (Int64, TimeInterval)? in
            guard let bytes = entry.progress.completedBytes,
                  entry.progress.totalBytes == totalBytes else { return nil }
            return (bytes, entry.uptime)
        }
        let beforeCompletion = byteUpdates.filter { $0.0 > 0 && $0.0 < totalBytes }
        XCTAssertGreaterThanOrEqual(beforeCompletion.count, 2, file: file, line: line)
        let increasing = zip(byteUpdates, byteUpdates.dropFirst()).filter { $1.0 > $0.0 }
        XCTAssertGreaterThanOrEqual(increasing.count, 2, file: file, line: line)
        XCTAssertTrue(increasing.contains { pair in
            let elapsed = pair.1.1 - pair.0.1
            return elapsed > 0 && Double(pair.1.0 - pair.0.0) / elapsed > 0
        }, file: file, line: line)
        XCTAssertTrue(byteUpdates.allSatisfy { $0.0 >= 0 && $0.0 <= totalBytes }, file: file, line: line)
        XCTAssertEqual(byteUpdates.last?.0, totalBytes, file: file, line: line)
        XCTAssertEqual(updates.last?.progress.completed, updates.last?.progress.total, file: file, line: line)
        XCTAssertEqual(updates.last?.progress.completedBytes, totalBytes, file: file, line: line)
    }
}

private final class LockedBoolean: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.lock(); defer { lock.unlock() }; return value }
    func markIfUnset() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard !value else { return false }
        value = true
        return true
    }
}

private final class TimedFileOperationProgress: @unchecked Sendable {
    struct Entry {
        let progress: FileOperationProgress
        let uptime: TimeInterval
    }
    private let lock = NSLock()
    private var storage: [Entry] = []
    var values: [Entry] { lock.lock(); defer { lock.unlock() }; return storage }
    func append(_ progress: FileOperationProgress) {
        lock.lock()
        storage.append(Entry(progress: progress, uptime: ProcessInfo.processInfo.systemUptime))
        lock.unlock()
    }
}
