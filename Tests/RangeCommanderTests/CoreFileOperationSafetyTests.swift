import CryptoKit
import Foundation
@preconcurrency import AppKit
import SwiftUI
import Darwin
import XCTest
import ZIPFoundation
import KeyboardShortcuts
@testable import RangeCommander

extension RangeCommanderTests {
    func testMoveCanBeUndone() throws {
        let directory = try temporaryDirectory()
        let target = directory.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let source = directory.appendingPathComponent("note.txt")
        FileManager.default.createFile(atPath: source.path, contents: Data("hello".utf8))
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history)

        try operations.move([source], to: target)
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        try history.undo()
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
    }

    func testAsyncCopyReportsProgressAndCanBeUndone() async throws {
        let directory = try temporaryDirectory()
        let target = directory.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let first = directory.appendingPathComponent("first.txt")
        let second = directory.appendingPathComponent("second.txt")
        FileManager.default.createFile(atPath: first.path, contents: Data("first".utf8))
        FileManager.default.createFile(atPath: second.path, contents: Data("second".utf8))

        let history = OperationHistory()
        let operations = SafeFileOperations(history: history)
        let recorder = ProgressRecorder()
        try await operations.copyAsync([first, second], to: target) { progress in
            recorder.append(progress)
        }

        XCTAssertEqual(recorder.values.last?.completed, 2)
        XCTAssertTrue(recorder.values.contains { ($0.completedBytes ?? 0) > 0 }, "Regular-file copies report byte progress")
        XCTAssertTrue(recorder.values.allSatisfy { $0.kind == .copy && $0.total == 2 })
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.appendingPathComponent("first.txt").path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.appendingPathComponent("second.txt").path))

        try history.undo()
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("first.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("second.txt").path))
    }

    func testUndoCopyRefusesAfterCopiedFileWasEdited() throws {
        let directory = try temporaryDirectory()
        let target = directory.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let source = directory.appendingPathComponent("note.txt")
        let copied = target.appendingPathComponent("note.txt")
        FileManager.default.createFile(atPath: source.path, contents: Data("before".utf8))
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history)

        try operations.copy([source], to: target)
        try Data("after".utf8).write(to: copied)

        XCTAssertThrowsError(try history.undo())
        XCTAssertEqual(String(data: try Data(contentsOf: copied), encoding: .utf8), "after")
    }

    func testSnapshotFailureCopyPreservesNewForeignDescendantAndReportsRecoveryPath() throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("source")
        let target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: source, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("original".utf8).write(to: source.appendingPathComponent("original.txt"))
        let copied = target.appendingPathComponent("source")
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history, captureSnapshot: { url in
            try Data("foreign data".utf8).write(to: url.appendingPathComponent("foreign.txt"))
            throw CocoaError(.fileReadNoPermission)
        })
        XCTAssertThrowsError(try operations.copy([source], to: target)) { error in
            guard case FileManagerError.rollbackFailed(let recovery) = error else { return XCTFail("Expected explicit recovery path") }
            XCTAssertEqual(recovery, copied)
            XCTAssertTrue(error.localizedDescription.contains(copied.path))
        }
        XCTAssertEqual(try Data(contentsOf: copied.appendingPathComponent("foreign.txt")), Data("foreign data".utf8))
        XCTAssertEqual(try Data(contentsOf: copied.appendingPathComponent("original.txt")), Data("original".utf8))
        XCTAssertEqual(try Data(contentsOf: source.appendingPathComponent("original.txt")), Data("original".utf8))
        XCTAssertFalse(history.canUndo)
    }

    func testSnapshotFailureCopyPreservesModifiedEarlierReceiptAndReplacement() throws {
        let root = try temporaryDirectory()
        let target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let first = root.appendingPathComponent("first.txt")
        let second = root.appendingPathComponent("second.txt")
        try Data("original one".utf8).write(to: first)
        try Data("original two".utf8).write(to: second)
        let displaced = root.appendingPathComponent("displaced.txt")
        let copiedFirst = target.appendingPathComponent("first.txt")
        let history = OperationHistory()
        var captures = 0
        let operations = SafeFileOperations(history: history, captureSnapshot: { url in
            captures += 1
            if captures == 2 {
                try FileManager.default.moveItem(at: copiedFirst, to: displaced)
                try Data("foreign replacement".utf8).write(to: copiedFirst)
                throw CocoaError(.fileReadNoPermission)
            }
            return try FileTreeSnapshot.capture(at: url)
        })
        XCTAssertThrowsError(try operations.copy([first, second], to: target)) { error in
            guard case FileManagerError.rollbackFailed = error else { return XCTFail("Expected explicit rollback failure") }
        }
        XCTAssertEqual(try Data(contentsOf: copiedFirst), Data("foreign replacement".utf8))
        XCTAssertEqual(try Data(contentsOf: displaced), Data("original one".utf8))
        XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("second.txt")), Data("original two".utf8))
        XCTAssertFalse(history.canUndo)
    }

    func testSnapshotFailureMovePreservesReplacedDestinationInsteadOfRelocatingIt() throws {
        let root = try temporaryDirectory()
        let target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("original.txt")
        let destination = target.appendingPathComponent("original.txt")
        let displaced = root.appendingPathComponent("displaced.txt")
        try Data("original".utf8).write(to: source)
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history, captureSnapshot: { url in
            try FileManager.default.moveItem(at: url, to: displaced)
            try Data("foreign replacement".utf8).write(to: url)
            throw CocoaError(.fileReadNoPermission)
        })
        XCTAssertThrowsError(try operations.move([source], to: target)) { error in
            guard case FileManagerError.rollbackFailed(let recovery) = error else { return XCTFail("Expected explicit recovery path") }
            XCTAssertEqual(recovery, destination)
        }
        XCTAssertEqual(try Data(contentsOf: destination), Data("foreign replacement".utf8))
        XCTAssertEqual(try Data(contentsOf: displaced), Data("original".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertFalse(history.canUndo)
    }

    func testSnapshotFailureRenamePreservesReplacedCandidateInsteadOfRelocatingIt() throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("original.txt")
        let destination = root.appendingPathComponent("renamed-original.txt")
        let displaced = root.appendingPathComponent("displaced.txt")
        try Data("original".utf8).write(to: source)
        let history = OperationHistory()
        let rename = BatchRenameService(history: history, captureSnapshot: { url in
            try FileManager.default.moveItem(at: url, to: displaced)
            try Data("foreign replacement".utf8).write(to: url)
            throw CocoaError(.fileReadNoPermission)
        })
        let plan = try rename.preview(sources: [source], pattern: "^", replacement: "renamed-")
        XCTAssertThrowsError(try rename.apply(plan)) { error in
            guard case FileManagerError.rollbackFailed(let recovery) = error else { return XCTFail("Expected explicit recovery path") }
            XCTAssertEqual(recovery, destination)
        }
        XCTAssertEqual(try Data(contentsOf: destination), Data("foreign replacement".utf8))
        XCTAssertEqual(try Data(contentsOf: displaced), Data("original".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: source.path))
        XCTAssertFalse(history.canUndo)
    }

    func testSnapshotFailureRestoresMoveAndPreservesUnverifiedCopy() throws {
        for moving in [false, true] {
            let root = try temporaryDirectory()
            let target = root.appendingPathComponent("target")
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
            let sources = [root.appendingPathComponent("one.txt"), root.appendingPathComponent("two.txt")]
            for (index, source) in sources.enumerated() { try Data("original-\(index)".utf8).write(to: source) }
            let history = OperationHistory()
            var captures = 0
            let operations = SafeFileOperations(history: history, captureSnapshot: { url in
                captures += 1
                if captures == 2 { throw CocoaError(.fileReadNoPermission) }
                return try FileTreeSnapshot.capture(at: url)
            })
            XCTAssertThrowsError(try moving ? operations.move(sources, to: target) : operations.copy(sources, to: target)) { error in
                if moving {
                    XCTAssertEqual((error as? CocoaError)?.code, .fileReadNoPermission)
                } else {
                    guard case FileManagerError.rollbackFailed(let path) = error else { return XCTFail("Expected recovery path") }
                    XCTAssertEqual(path, target.appendingPathComponent("two.txt"))
                }
            }
            XCTAssertEqual(captures, 2)
            for (index, source) in sources.enumerated() {
                XCTAssertEqual(try Data(contentsOf: source), Data("original-\(index)".utf8))
            }
            if moving {
                XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: target.path).isEmpty)
            } else {
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), ["two.txt"])
                XCTAssertEqual(try Data(contentsOf: target.appendingPathComponent("two.txt")), Data("original-1".utf8))
            }
            XCTAssertFalse(history.canUndo)
        }
    }

    func testSnapshotFailureReportsMoveRollbackCollisionAndPreservesBothFiles() throws {
        let root = try temporaryDirectory()
        let target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("one.txt")
        try Data("original".utf8).write(to: source)
        let destination = target.appendingPathComponent("one.txt")
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history, captureSnapshot: { _ in
            // A different process recreates the old name while the receipt is being captured.
            try Data("new occupant".utf8).write(to: source)
            throw CocoaError(.fileReadNoPermission)
        })
        XCTAssertThrowsError(try operations.move([source], to: target)) { error in
            guard case FileManagerError.rollbackFailed(let path) = error else { return XCTFail("Expected explicit rollback failure: \(error)") }
            XCTAssertEqual(path, destination)
        }
        XCTAssertEqual(try Data(contentsOf: source), Data("new occupant".utf8))
        XCTAssertEqual(try Data(contentsOf: destination), Data("original".utf8))
        XCTAssertFalse(history.canUndo)
    }

    func testSnapshotFailureRollsBackRenameAndEmptyDirectoryCreation() throws {
        let root = try temporaryDirectory()
        let sources = [root.appendingPathComponent("one.txt"), root.appendingPathComponent("two.txt")]
        for (index, source) in sources.enumerated() { try Data("original-\(index)".utf8).write(to: source) }
        let history = OperationHistory()
        let rename = BatchRenameService(history: history, captureSnapshot: { _ in throw CocoaError(.fileReadNoPermission) })
        let plan = try rename.preview(sources: sources, pattern: "^", replacement: "renamed-")
        XCTAssertThrowsError(try rename.apply(plan))
        for (index, source) in sources.enumerated() {
            XCTAssertEqual(try Data(contentsOf: source), Data("original-\(index)".utf8))
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["one.txt", "two.txt"])
        let operations = SafeFileOperations(history: history, captureSnapshot: { _ in throw CocoaError(.fileReadNoPermission) })
        XCTAssertThrowsError(try operations.createDirectory(named: "new", in: root))
        XCTAssertFalse(FileManager.default.fileExists(atPath: root.appendingPathComponent("new").path))
        XCTAssertFalse(history.canUndo)
    }

    func testSnapshotFailureDuringDirectoryCreationPreservesUnexpectedContents() throws {
        let root = try temporaryDirectory()
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history, captureSnapshot: { url in
            try Data("arrived data".utf8).write(to: url.appendingPathComponent("keep.txt"))
            throw CocoaError(.fileReadNoPermission)
        })
        XCTAssertThrowsError(try operations.createDirectory(named: "new", in: root)) { error in
            guard case FileManagerError.rollbackFailed = error else { return XCTFail("Expected explicit rollback failure") }
        }
        XCTAssertEqual(try Data(contentsOf: root.appendingPathComponent("new/keep.txt")), Data("arrived data".utf8))
        XCTAssertFalse(history.canUndo)
    }

    func testUndoCopyPreservesEditedPackageDescendant() throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("source")
        let contents = source.appendingPathComponent("Example.app/Contents")
        let target = root.appendingPathComponent("target")
        try FileManager.default.createDirectory(at: contents, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)
        try Data("<?xml version=\"1.0\"?><plist version=\"1.0\"><dict><key>CFBundlePackageType</key><string>APPL</string></dict></plist>".utf8).write(to: contents.appendingPathComponent("Info.plist"))
        try Data("before".utf8).write(to: contents.appendingPathComponent("data.txt"))
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history)
        try operations.copy([source], to: target)
        let copied = target.appendingPathComponent("source")
        let edited = copied.appendingPathComponent("Example.app/Contents/data.txt")
        let snapshot = try FileTreeSnapshot.capture(at: copied)
        try Data("edited".utf8).write(to: edited)
        XCTAssertFalse(snapshot.matchesCurrent(at: copied))
        XCTAssertThrowsError(try history.undo()) { error in
            guard case FileManagerError.itemChangedSinceOperation = error else { return XCTFail("Unexpected error: \(error)") }
        }
        XCTAssertEqual(try Data(contentsOf: edited), Data("edited".utf8))
        XCTAssertTrue(history.canUndo)
    }

    func testBatchRenameRejectsCollisionsAndForgedDuplicatePlansWithoutMutation() throws {
        let root = try temporaryDirectory()
        let first = root.appendingPathComponent("a.txt")
        let second = root.appendingPathComponent("aa.txt")
        let third = root.appendingPathComponent("aaa.txt")
        try Data("one".utf8).write(to: first)
        try Data("two".utf8).write(to: second)
        try Data("three".utf8).write(to: third)
        let history = OperationHistory()
        let service = BatchRenameService(history: history)
        let plan = try service.preview(sources: [first, second], pattern: "^", replacement: "a")
        XCTAssertEqual(plan.map(\.status), [.ready, .conflict])
        XCTAssertThrowsError(try service.apply(plan))
        let forgedDuplicate = [
            RenamePlanItem(original: first, candidate: second, status: .ready),
            RenamePlanItem(original: second, candidate: second, status: .unchanged)
        ]
        XCTAssertThrowsError(try service.apply(forgedDuplicate))
        XCTAssertEqual(try Data(contentsOf: first), Data("one".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("two".utf8))
        XCTAssertEqual(try Data(contentsOf: third), Data("three".utf8))
        XCTAssertFalse(history.canUndo)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: root.path).sorted(), ["a.txt", "aa.txt", "aaa.txt"])
    }

    func testFTPMutationErrorFormatsInt32InBothLocales() {
        let key = "ftp.mutation.failed"
        XCTAssertEqual(L10n.string(key, locale: Locale(identifier: "en"), Int32(550)), "The FTP server rejected the operation (code 550).")
        let localized = L10n.string(key, locale: Locale(identifier: "cs"), Int32(550))
        XCTAssertTrue(localized.contains("550"))
        XCTAssertFalse(localized.contains("%"))
        XCTAssertNotEqual(localized, key)
        XCTAssertEqual(FTPConnectionError.remoteCommandFailed(550).errorDescription, L10n.string(key, Int32(550)))
    }

    func testCopyRejectsDirectoryDestinationInsideSource() throws {
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("source", isDirectory: true)
        let target = source.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)

        let operations = SafeFileOperations(history: OperationHistory())

        XCTAssertThrowsError(try operations.copy([source], to: target)) { error in
            guard case FileManagerError.unsafeDestination = error else {
                return XCTFail("Expected unsafeDestination, got \(error)")
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("source").path))
    }

    func testMoveRejectsDirectoryDestinationInsideSource() throws {
        let directory = try temporaryDirectory()
        let source = directory.appendingPathComponent("source", isDirectory: true)
        let target = source.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: true)

        let operations = SafeFileOperations(history: OperationHistory())

        XCTAssertThrowsError(try operations.move([source], to: target)) { error in
            guard case FileManagerError.unsafeDestination = error else {
                return XCTFail("Expected unsafeDestination, got \(error)")
            }
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: source.path))
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("source").path))
    }

    func testCopyRollsBackEarlierItemsWhenLaterSourceFails() throws {
        let directory = try temporaryDirectory()
        let sourceDirectory = directory.appendingPathComponent("sources", isDirectory: true)
        let target = directory.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)

        let first = sourceDirectory.appendingPathComponent("first.txt")
        let missing = sourceDirectory.appendingPathComponent("missing.txt")
        FileManager.default.createFile(atPath: first.path, contents: Data("first".utf8))
        let operations = SafeFileOperations(history: OperationHistory())

        XCTAssertThrowsError(try operations.copy([first, missing], to: target))
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("first.txt").path))
    }

    func testMoveRollsBackEarlierItemsWhenLaterSourceFails() throws {
        let directory = try temporaryDirectory()
        let sourceDirectory = directory.appendingPathComponent("sources", isDirectory: true)
        let target = directory.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)

        let first = sourceDirectory.appendingPathComponent("first.txt")
        let missing = sourceDirectory.appendingPathComponent("missing.txt")
        FileManager.default.createFile(atPath: first.path, contents: Data("first".utf8))
        let operations = SafeFileOperations(history: OperationHistory())

        XCTAssertThrowsError(try operations.move([first, missing], to: target))
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("first.txt").path))
    }

    func testAsyncCopyNonCancelErrorCleansUpVerifiedPartialOutput() async throws {
        for replace in [false, true] {
            let root = try temporaryDirectory()
            let sourceDirectory = root.appendingPathComponent("source", isDirectory: true)
            let target = root.appendingPathComponent("target", isDirectory: true)
            try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: false)
            try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
            let source = sourceDirectory.appendingPathComponent("payload.bin")
            let sourceData = Data(repeating: 0x5A, count: 8192)
            try sourceData.write(to: source)
            let destination = target.appendingPathComponent("payload.bin")
            if replace {
                try Data("original target".utf8).write(to: destination)
            }
            let history = OperationHistory()
            let operations = SafeFileOperations(history: history, copyFault: { point, _, output in
                guard point == "afterCopyData" else { return }
                XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
                throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
            })

            do {
                try await operations.copyAsync([source], to: target, progress: { _ in }, resolveConflict: { _, _ in
                    CopyConflictDecision(choice: .replace)
                })
                XCTFail("Expected non-cancel I/O error to fail copy")
            } catch let failure as LocalCopyExecutionFailure {
                XCTAssertFalse(failure.wasCancellation)
                XCTAssertEqual(failure.disposition, .clean)
                XCTAssertTrue(failure.affectedPaths.isEmpty)
            }

            XCTAssertEqual(try Data(contentsOf: source), sourceData)
            if replace {
                XCTAssertEqual(try Data(contentsOf: destination), Data("original target".utf8))
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), ["payload.bin"])
            } else {
                XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [])
            }
            XCTAssertFalse(history.canUndo)
        }
    }

    func testAsyncCopyNonCancelErrorPreservesReplacedPartialOutputAsUncertain() async throws {
        let root = try temporaryDirectory()
        let sourceDirectory = root.appendingPathComponent("source", isDirectory: true)
        let target = root.appendingPathComponent("target", isDirectory: true)
        let displaced = root.appendingPathComponent("displaced.bin")
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let source = sourceDirectory.appendingPathComponent("payload.bin")
        try Data("source data".utf8).write(to: source)
        let destination = target.appendingPathComponent("payload.bin")
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history, copyFault: { point, _, output in
            guard point == "afterCopyData" else { return }
            try FileManager.default.moveItem(at: output, to: displaced)
            try Data("foreign replacement".utf8).write(to: output)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        })

        do {
            try await operations.copyAsync([source], to: target, progress: { _ in })
            XCTFail("Expected non-cancel I/O error with replaced output")
        } catch let failure as LocalCopyExecutionFailure {
            XCTAssertFalse(failure.wasCancellation)
            XCTAssertEqual(failure.disposition, .partialUncertain)
            XCTAssertEqual(failure.affectedPaths.map(\.lastPathComponent), ["payload.bin"])
        }

        XCTAssertEqual(try Data(contentsOf: destination), Data("foreign replacement".utf8))
        XCTAssertEqual(try Data(contentsOf: displaced), Data("source data".utf8))
        XCTAssertFalse(history.canUndo)
    }

    func testAsyncDirectoryCopyNonCancelIOErrorCleansUpVerifiedPartialDirectory() async throws {
        let root = try temporaryDirectory()
        let sourceDir = root.appendingPathComponent("bundle", isDirectory: true)
        let target = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let member = sourceDir.appendingPathComponent("a-readable.bin")
        try Data(repeating: 0x33, count: 65_536).write(to: member)

        let history = OperationHistory()
        let operations = SafeFileOperations(history: history, copyFault: { point, _, output in
            guard point == "afterCopyData" else { return }
            XCTAssertTrue(FileManager.default.fileExists(atPath: output.path))
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(ENOSPC))
        })
        do {
            try await operations.copyAsync([sourceDir], to: target, progress: { _ in })
            XCTFail("Expected directory copy non-cancel I/O error to fail")
        } catch let failure as LocalCopyExecutionFailure {
            XCTAssertFalse(failure.wasCancellation)
            XCTAssertEqual(failure.disposition, .clean)
            XCTAssertTrue(failure.affectedPaths.isEmpty)
        }

        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: target.path), [])
        XCTAssertFalse(history.canUndo)
    }
}
