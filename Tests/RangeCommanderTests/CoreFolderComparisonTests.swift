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
    func testFolderComparisonCopyAvailabilitySurvivesBusyAndStalePresentation() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("row-copy-availability-\(UUID().uuidString)")
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left.appendingPathComponent("nested"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: right.appendingPathComponent("nested"), withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("copy me".utf8).write(to: left.appendingPathComponent("nested/item.txt"))
        let result = try await FolderComparisonService().compare(FolderComparisonSnapshot(
            leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right
        ))

        let busy = FolderComparisonRowCopyAvailability(result: result, copyFlowActive: true, isStale: false)
        let stale = FolderComparisonRowCopyAvailability(result: result, copyFlowActive: false, isStale: true)

        XCTAssertEqual(busy.leftToRightPaths, ["nested/item.txt"])
        XCTAssertEqual(stale.leftToRightPaths, ["nested/item.txt"])
        XCTAssertTrue(busy.selectorsDisabled)
        XCTAssertTrue(stale.selectorsDisabled)
    }

    func testFolderComparisonCopyAvailabilityPreservesRealMissingParentReason() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("row-copy-missing-parent-\(UUID().uuidString)")
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left.appendingPathComponent("missing"), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        try Data("copy me".utf8).write(to: left.appendingPathComponent("missing/item.txt"))
        let result = try await FolderComparisonService().compare(FolderComparisonSnapshot(
            leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right
        ))
        let plan = try FolderCopyService().makePlan(from: result, direction: .leftToRight)
        let availability = FolderComparisonRowCopyAvailability(result: result, copyFlowActive: false, isStale: false)

        XCTAssertFalse(availability.leftToRightPaths.contains("missing/item.txt"))
        XCTAssertTrue(plan.skipped.contains {
            $0.relativePath == "missing/item.txt" && $0.reason == .destinationParentMissing
        })
    }

    func testFolderComparisonReportsRecursiveMetadataDifferencesWithoutFollowingLinks() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)

        let leftNested = left.appendingPathComponent("nested", isDirectory: true)
        let rightNested = right.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: leftNested, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: rightNested, withIntermediateDirectories: false)
        let matchingDate = Date(timeIntervalSince1970: 1_700_000_000)
        let leftSameFile = leftNested.appendingPathComponent("same.txt")
        let rightSameFile = rightNested.appendingPathComponent("same.txt")
        FileManager.default.createFile(atPath: leftSameFile.path, contents: Data("same".utf8))
        FileManager.default.createFile(atPath: rightSameFile.path, contents: Data("same".utf8))
        try FileManager.default.setAttributes([.modificationDate: matchingDate], ofItemAtPath: leftSameFile.path)
        try FileManager.default.setAttributes([.modificationDate: matchingDate], ofItemAtPath: rightSameFile.path)
        FileManager.default.createFile(atPath: leftNested.appendingPathComponent("changed.txt").path, contents: Data("a".utf8))
        FileManager.default.createFile(atPath: rightNested.appendingPathComponent("changed.txt").path, contents: Data("different".utf8))
        FileManager.default.createFile(atPath: left.appendingPathComponent("only-left").path, contents: Data())
        try FileManager.default.createDirectory(at: right.appendingPathComponent("only-left"), withIntermediateDirectories: false)
        FileManager.default.createFile(atPath: right.appendingPathComponent("only-right").path, contents: Data())
        FileManager.default.createFile(atPath: left.appendingPathComponent(".hidden").path, contents: Data("secret".utf8))
        FileManager.default.createFile(atPath: right.appendingPathComponent(".hidden").path, contents: Data("different secret".utf8))

        let external = root.appendingPathComponent("external", isDirectory: true)
        try FileManager.default.createDirectory(at: external, withIntermediateDirectories: false)
        FileManager.default.createFile(atPath: external.appendingPathComponent("must-not-appear").path, contents: Data())
        try FileManager.default.createSymbolicLink(at: left.appendingPathComponent("link"), withDestinationURL: external)
        try FileManager.default.createSymbolicLink(at: right.appendingPathComponent("link"), withDestinationURL: root)

        let result = try await FolderComparisonService().compare(FolderComparisonSnapshot(
            leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right
        ))
        let differences = Dictionary(uniqueKeysWithValues: result.differences.map { ($0.relativePath, $0.kind) })

        XCTAssertEqual(differences["only-left"], .typeMismatch)
        XCTAssertEqual(differences["only-right"], .onlyRight)
        XCTAssertEqual(differences["nested/changed.txt"], .metadataMismatch)
        XCTAssertEqual(differences["link"], .metadataMismatch)
        XCTAssertNil(differences["nested"])
        XCTAssertNil(differences["nested/same.txt"])
        XCTAssertNil(differences[".hidden"])
        XCTAssertFalse(result.differences.contains { $0.relativePath.contains("must-not-appear") })
    }

    func testFolderComparisonUsesCaseSensitiveRelativePaths() async throws {
        let reader = FolderComparisonFixtureReader()
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        reader.addDirectory(left, children: ["Case", "mtime"])
        reader.addFile(left.appendingPathComponent("Case"), size: 1)
        reader.addFile(left.appendingPathComponent("mtime"), size: 8, modified: Date(timeIntervalSince1970: 10))
        reader.addDirectory(right, children: ["case", "mtime"])
        reader.addFile(right.appendingPathComponent("case"), size: 1)
        reader.addFile(right.appendingPathComponent("mtime"), size: 8, modified: Date(timeIntervalSince1970: 20))

        let result = try await FolderComparisonService(reader: reader).compare(FolderComparisonSnapshot(
            leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right
        ))

        XCTAssertEqual(result.differences.map(\.relativePath), ["Case", "case", "mtime"])
        XCTAssertEqual(result.differences.map(\.kind), [.onlyLeft, .onlyRight, .metadataMismatch])
    }

    func testFolderCopyPlanIsDirectionalAndOnlyIncludesMissingOrdinaryFilesWithExistingParents() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        let leftNested = left.appendingPathComponent("nested", isDirectory: true)
        let rightNested = right.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: leftNested, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: rightNested, withIntermediateDirectories: false)
        FileManager.default.createFile(atPath: leftNested.appendingPathComponent("left.txt").path, contents: Data("left".utf8))
        FileManager.default.createFile(atPath: rightNested.appendingPathComponent("right.txt").path, contents: Data("right".utf8))
        FileManager.default.createFile(atPath: left.appendingPathComponent(".hidden").path, contents: Data("hidden".utf8))
        try FileManager.default.createDirectory(at: left.appendingPathComponent("missing-parent"), withIntermediateDirectories: false)
        FileManager.default.createFile(atPath: left.appendingPathComponent("missing-parent/file.txt").path, contents: Data("skip".utf8))
        let external = root.appendingPathComponent("external")
        FileManager.default.createFile(atPath: external.path, contents: Data("external".utf8))
        try FileManager.default.createSymbolicLink(at: left.appendingPathComponent("link"), withDestinationURL: external)
        FileManager.default.createFile(atPath: leftNested.appendingPathComponent("same.txt").path, contents: Data("same".utf8))
        FileManager.default.createFile(atPath: rightNested.appendingPathComponent("same.txt").path, contents: Data("different".utf8))
        FileManager.default.createFile(atPath: left.appendingPathComponent("type-conflict").path, contents: Data("file".utf8))
        try FileManager.default.createDirectory(at: right.appendingPathComponent("type-conflict"), withIntermediateDirectories: false)

        let result = try await FolderComparisonService().compare(FolderComparisonSnapshot(
            leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right
        ))
        let service = FolderCopyService()
        let plan = try service.makePlan(from: result, direction: .leftToRight)
        XCTAssertEqual(plan.files.map(\.relativePath), ["nested/left.txt"])
        XCTAssertTrue(plan.files.first?.destinationURL.path.hasSuffix("/right/nested/left.txt") == true)
        XCTAssertTrue(plan.skipped.contains { $0.relativePath == "link" && $0.reason == .symbolicLinkNotCopied })
        XCTAssertTrue(plan.skipped.contains { $0.relativePath == "missing-parent/file.txt" && $0.reason == .destinationParentMissing })
        XCTAssertTrue(plan.skipped.contains { $0.relativePath == "nested/same.txt" && $0.reason == .destinationAlreadyExists })
        XCTAssertTrue(plan.skipped.contains { $0.relativePath == "type-conflict" && $0.reason == .destinationAlreadyExists })
        XCTAssertFalse(plan.files.contains { $0.relativePath.contains(".hidden") })
        for excluded in ["link", "missing-parent/file.txt", "nested/same.txt", "type-conflict", "../external"] {
            XCTAssertThrowsError(try plan.selecting(relativePath: excluded))
        }
        let selected = try plan.selecting(relativePath: "nested/left.txt")
        XCTAssertEqual(selected.files.count, 1)
        XCTAssertEqual(selected.leftTreeSnapshot, plan.leftTreeSnapshot)
        XCTAssertEqual(selected.rightTreeSnapshot, plan.rightTreeSnapshot)
        let reversed = try service.makePlan(from: result, direction: .rightToLeft)
        XCTAssertEqual(reversed.files.map(\.relativePath), ["nested/right.txt"])
    }

    func testFolderCopyBatchUsesOneUndoReceiptAndCancellationRollsBackCreatedFiles() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        FileManager.default.createFile(atPath: left.appendingPathComponent("one.txt").path, contents: Data("one".utf8))
        FileManager.default.createFile(atPath: left.appendingPathComponent("two.txt").path, contents: Data("two".utf8))
        let snapshot = FolderComparisonSnapshot(leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right)
        let result = try await FolderComparisonService().compare(snapshot)
        let plan = try FolderCopyService().makePlan(from: result, direction: .leftToRight)
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history)
        let progressRecorder = ProgressRecorder()
        do { try await operations.copyBatchAsync(plan) { progressRecorder.append($0) } }
        catch { XCTFail("Initial batch: \(error)"); return }
        XCTAssertEqual(progressRecorder.values.map(\.completed), [1, 2])
        XCTAssertEqual(try Data(contentsOf: right.appendingPathComponent("one.txt")), Data("one".utf8))
        try history.undo()
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("one.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("two.txt").path))

        let refreshedResult = try await FolderComparisonService().compare(snapshot)
        let cancelPlan = try FolderCopyService().makePlan(from: refreshedResult, direction: .leftToRight)
        let cancelling = Task {
            try await operations.copyBatchAsync(cancelPlan) { _ in withUnsafeCurrentTask { $0?.cancel() } }
        }
        do {
            try await cancelling.value
            XCTFail("Cancellation should roll back the first created file")
        } catch is CancellationError {
            // The batch propagates task cancellation after its rollback succeeds.
        } catch let error as FolderCopyError {
            XCTAssertEqual(error, .cancelled)
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("one.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("two.txt").path))
    }

    func testFolderUpdateCopiesContentDifferencesHiddenFilesAndNestedEmptyDirectoriesAndUndoRestoresBothSides() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        let leftNested = left.appendingPathComponent("nested", isDirectory: true)
        let rightNested = right.appendingPathComponent("nested", isDirectory: true)
        for directory in [leftNested, rightNested] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let sourceChanged = leftNested.appendingPathComponent("same-metadata.txt")
        let targetChanged = rightNested.appendingPathComponent("same-metadata.txt")
        try Data("left".utf8).write(to: sourceChanged)
        try Data("rght".utf8).write(to: targetChanged)
        let sameDate = Date(timeIntervalSince1970: 1_700_000_000)
        try FileManager.default.setAttributes([.modificationDate: sameDate], ofItemAtPath: sourceChanged.path)
        try FileManager.default.setAttributes([.modificationDate: sameDate], ofItemAtPath: targetChanged.path)
        try Data("hidden".utf8).write(to: left.appendingPathComponent(".sync-hidden"))
        try FileManager.default.createDirectory(at: left.appendingPathComponent("new/empty", isDirectory: true), withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: left.appendingPathComponent("new/child", isDirectory: true), withIntermediateDirectories: true)
        try Data("new nested file".utf8).write(to: left.appendingPathComponent("new/child/item.txt"))
        try Data("keep".utf8).write(to: right.appendingPathComponent("target-only.txt"))

        let snapshot = FolderComparisonSnapshot(leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right,
            includeHiddenEntries: true, compareFileContents: true)
        let comparison = try await FolderComparisonService().compare(snapshot)
        XCTAssertEqual(comparison.differences.first(where: { $0.relativePath == "nested/same-metadata.txt" })?.kind, .metadataMismatch)
        let plan = try FolderCopyService().makeUpdatePlan(from: comparison, direction: .leftToRight)
        XCTAssertTrue(plan.files.contains { $0.relativePath == "nested/same-metadata.txt" })
        XCTAssertTrue(plan.files.contains { $0.relativePath == ".sync-hidden" })
        XCTAssertTrue(plan.directories.contains { $0.relativePath == "new/empty" })
        XCTAssertTrue(plan.directories.contains { $0.relativePath == "new/child" })

        let history = OperationHistory()
        let operations = SafeFileOperations(history: history, calls: isolatedTrashCalls())
        let progress = ProgressRecorder()
        try await operations.copyBatchAsync(plan, progress: { progress.append($0) }, resolveConflict: { _, _ in
            CopyConflictDecision(choice: .replace, applyToRemaining: true)
        })
        XCTAssertEqual(try Data(contentsOf: targetChanged), Data("left".utf8))
        XCTAssertEqual(try Data(contentsOf: right.appendingPathComponent(".sync-hidden")), Data("hidden".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: right.appendingPathComponent("new/empty", isDirectory: true).path))
        XCTAssertEqual(try Data(contentsOf: right.appendingPathComponent("new/child/item.txt")), Data("new nested file".utf8))
        XCTAssertEqual(try Data(contentsOf: right.appendingPathComponent("target-only.txt")), Data("keep".utf8))
        XCTAssertTrue(progress.values.contains { $0.totalBytes == plan.totalBytes && $0.completedBytes != nil })

        try history.undo()
        XCTAssertEqual(try Data(contentsOf: targetChanged), Data("rght".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent(".sync-hidden").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("new").path))
        XCTAssertEqual(try Data(contentsOf: right.appendingPathComponent("target-only.txt")), Data("keep".utf8))
    }

    func testFolderUpdateConflictCancelDoesNotCreateDirectoriesOrChangeExistingFiles() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: left.appendingPathComponent("new", isDirectory: true), withIntermediateDirectories: false)
        try Data("new".utf8).write(to: left.appendingPathComponent("existing.txt"))
        try Data("old".utf8).write(to: right.appendingPathComponent("existing.txt"))
        try Data("nested".utf8).write(to: left.appendingPathComponent("new/child.txt"))
        let snapshot = FolderComparisonSnapshot(leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right,
            includeHiddenEntries: true, compareFileContents: true)
        let plan = try FolderCopyService().makeUpdatePlan(from: await FolderComparisonService().compare(snapshot), direction: .leftToRight)
        do {
            _ = try await FolderCopyReceipt.execute(plan, progress: { _ in }, resolveConflict: { _, _ in
                CopyConflictDecision(choice: .cancel)
            })
            XCTFail("Cancel should abort before the first directory or file mutation")
        } catch is CancellationError {
        }
        XCTAssertEqual(try Data(contentsOf: right.appendingPathComponent("existing.txt")), Data("old".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("new").path))
    }

    func testFolderUpdateRollbackPreservesExternalContentInCreatedDirectory() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: left.appendingPathComponent("new", isDirectory: true), withIntermediateDirectories: false)
        try Data("content".utf8).write(to: left.appendingPathComponent("new/file.txt"))
        let snapshot = FolderComparisonSnapshot(leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right,
            includeHiddenEntries: true, compareFileContents: true)
        let plan = try FolderCopyService().makeUpdatePlan(from: await FolderComparisonService().compare(snapshot), direction: .leftToRight)
        let task = Task {
            try await FolderCopyReceipt.execute(plan, progress: { progress in
                guard progress.completed == 1, progress.completedBytes == 0 else { return }
                try? Data("external".utf8).write(to: right.appendingPathComponent("new/external.txt"))
                withUnsafeCurrentTask { $0?.cancel() }
            }, resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        }
        do {
            _ = try await task.value
            XCTFail("Rollback must report that it preserved user-added content")
        } catch let error as FolderCopyError {
            guard case .rollbackFailed(let path) = error else { return XCTFail("Unexpected error: \(error)") }
            XCTAssertEqual(path.resolvingSymlinksInPath().standardizedFileURL.path,
                right.appendingPathComponent("new", isDirectory: true).resolvingSymlinksInPath().standardizedFileURL.path)
        } catch is CancellationError {
            XCTFail("The transaction failed to report the preserved external addition")
        }
        XCTAssertEqual(try Data(contentsOf: right.appendingPathComponent("new/external.txt")), Data("external".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("new/file.txt").path))
    }

    func testFolderCopyPlanRejectsChangedSourcesRootsAndLateDestinationCollision() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        let source = left.appendingPathComponent("missing.txt")
        FileManager.default.createFile(atPath: source.path, contents: Data("original".utf8))
        let snapshot = FolderComparisonSnapshot(leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right)
        let result = try await FolderComparisonService().compare(snapshot)
        let service = FolderCopyService()
        let stalePlan = try service.makePlan(from: result, direction: .leftToRight)
        XCTAssertTrue(service.canPlan(from: snapshot))
        XCTAssertFalse(service.canPlan(from: FolderComparisonSnapshot(
            leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: left.appendingPathComponent("nested")
        )))
        XCTAssertFalse(service.canPlan(from: FolderComparisonSnapshot(
            leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: URL(string: "smb://server/share")!
        )))

        FileManager.default.createFile(atPath: right.appendingPathComponent("missing.txt").path, contents: Data("keep".utf8))
        let history = OperationHistory()
        let operations = SafeFileOperations(history: history)
        do {
            try await operations.copyBatchAsync(stalePlan) { _ in }
            XCTFail("A changed destination tree must invalidate the batch")
        } catch let error as FolderCopyError {
            XCTAssertEqual(error, .planChanged(stalePlan.destinationRoot))
        }
        XCTAssertEqual(try Data(contentsOf: right.appendingPathComponent("missing.txt")), Data("keep".utf8))
        XCTAssertFalse(history.canUndo)

        try FileManager.default.removeItem(at: right.appendingPathComponent("missing.txt"))
        let freshResult = try await FolderComparisonService().compare(snapshot)
        let changedSourcePlan = try service.makePlan(from: freshResult, direction: .leftToRight)
        FileManager.default.createFile(atPath: source.path, contents: Data("changed contents".utf8))
        XCTAssertThrowsError(try service.validate(changedSourcePlan)) { error in
            XCTAssertEqual(error as? FolderCopyError, .sourceChanged(changedSourcePlan.files[0].sourceURL))
        }
    }

    func testFolderCopyfileCallbackStateRoundTripsFunctionPointer() throws {
        let state = try XCTUnwrap(copyfile_state_alloc())
        defer { copyfile_state_free(state) }
        let callback = unsafeBitCast(testFolderCopyfileCallback, to: UnsafeRawPointer.self)
        XCTAssertEqual(copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), callback), 0)
        var restoredCallback: UnsafeRawPointer?
        XCTAssertEqual(copyfile_state_get(state, UInt32(COPYFILE_STATE_STATUS_CB), &restoredCallback), 0)
        XCTAssertEqual(restoredCallback, callback)
    }

    func testFolderUpdateCancelsDuringCopyWithoutPublishingPartialFileOrLeavingStagingFile() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        let source = left.appendingPathComponent("large.bin")
        XCTAssertTrue(FileManager.default.createFile(atPath: source.path, contents: Data()))
        let file = try FileHandle(forWritingTo: source)
        let block = Data(repeating: 0x5a, count: 1024 * 1024)
        for _ in 0..<64 { try file.write(contentsOf: block) }
        try file.close()

        let snapshot = FolderComparisonSnapshot(leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right,
            includeHiddenEntries: true, compareFileContents: true)
        let plan = try FolderCopyService().makeUpdatePlan(from: await FolderComparisonService().compare(snapshot), direction: .leftToRight)
        let target = right.appendingPathComponent("large.bin")
        let task = Task {
            try await FolderCopyReceipt.execute(plan, progress: { progress in
                guard (progress.completedBytes ?? 0) > 0 else { return }
                withUnsafeCurrentTask { $0?.cancel() }
            }, resolveConflict: { _, _ in CopyConflictDecision(choice: .replace) })
        }
        do {
            _ = try await task.value
            XCTFail("Cancellation during the copy callback must stop publication")
        } catch is CancellationError {
        }
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.path))
        let targetNames = try FileManager.default.contentsOfDirectory(atPath: right.path)
        XCTAssertFalse(targetNames.contains { $0.hasPrefix(".range-commander-copy-") }, "Cancelled staging file must be removed")
    }

    func testFolderCopyReportsRollbackFailureWhenDestinationRootIsReplaced() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        let movedRight = root.appendingPathComponent("right-moved", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        FileManager.default.createFile(atPath: left.appendingPathComponent("one.txt").path, contents: Data("one".utf8))
        FileManager.default.createFile(atPath: left.appendingPathComponent("two.txt").path, contents: Data("two".utf8))
        let snapshot = FolderComparisonSnapshot(leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right)
        let result = try await FolderComparisonService().compare(snapshot)
        let plan = try FolderCopyService().makePlan(from: result, direction: .leftToRight)
        let operations = SafeFileOperations(history: OperationHistory())
        let task = Task {
            try await operations.copyBatchAsync(plan) { _ in
                try? FileManager.default.moveItem(at: right, to: movedRight)
                try? FileManager.default.createSymbolicLink(at: right, withDestinationURL: movedRight)
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        do {
            try await task.value
            XCTFail("A failed rollback must not be reported as a clean cancellation")
        } catch let error as FolderCopyError {
            guard case .rollbackFailed(let path) = error else { return XCTFail("Unexpected error: \(error)") }
            XCTAssertTrue(path.path.hasSuffix("/right/one.txt"))
        }
        XCTAssertTrue(FileManager.default.fileExists(atPath: movedRight.appendingPathComponent("one.txt").path))
        XCTAssertEqual(try Data(contentsOf: movedRight.appendingPathComponent("one.txt")), Data("one".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: left.appendingPathComponent("one.txt").path))
    }

    func testFolderCopyPreviewShowsEligibleAndSkippedPathsInBothDirectionsWithoutWriting() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        for directory in [left, right] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try Data(directory.lastPathComponent.utf8).write(to: directory.appendingPathComponent("\(directory.lastPathComponent).txt"))
            let nested = directory.appendingPathComponent("\(directory.lastPathComponent)-folder", isDirectory: true)
            try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
            try Data("nested".utf8).write(to: nested.appendingPathComponent("child.txt"))
        }
        let runner = ControlledFileOperationRunner()
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                             fileOperationRunner: runner)
        model.leftPanel.navigate(to: left)
        model.rightPanel.navigate(to: right)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.startFolderComparison()
        for _ in 0..<200 where model.isFolderComparisonRunning {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        for direction in [FolderCopyDirection.leftToRight, .rightToLeft] {
            model.beginFolderCopy()
            model.chooseFolderCopyDirection(direction)
            for _ in 0..<200 {
                if case .preview = model.folderComparisonPresentation?.copyFlow { break }
                try await Task.sleep(nanoseconds: 5_000_000)
            }
            guard case .preview(let plan) = model.folderComparisonPresentation?.copyFlow else {
                return XCTFail("Expected read-only copy preview")
            }
            let source = direction == .leftToRight ? left : right
            let destination = direction == .leftToRight ? right : left
            let name = source.lastPathComponent
            XCTAssertEqual(plan.direction, direction)
            XCTAssertEqual(plan.sourceRoot.resolvingSymlinksInPath(), source.resolvingSymlinksInPath())
            XCTAssertEqual(plan.destinationRoot.resolvingSymlinksInPath(), destination.resolvingSymlinksInPath())
            XCTAssertEqual(plan.files.map(\.relativePath), ["\(name).txt"])
            XCTAssertTrue(plan.skipped.contains { $0.relativePath == "\(name)-folder" && $0.reason == .folderNotCopied })
            XCTAssertTrue(plan.skipped.contains { $0.relativePath == "\(name)-folder/child.txt" && $0.reason == .destinationParentMissing })
            XCTAssertTrue(runner.batchPlans.isEmpty)
            XCTAssertTrue(model.queuedFileOperations.isEmpty)
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("\(name).txt").path))
            XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("\(name)-folder").path))
            model.cancelFolderCopyFlow()
        }
    }

    func testFolderCopyPermissionCancellationDoesNotQueueOrMutate() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        FileManager.default.createFile(atPath: left.appendingPathComponent("missing.txt").path, contents: Data("source".utf8))
        let runner = ControlledFileOperationRunner()
        var requestedURL: URL?
        let model = AppModel(
            previewService: InertPreviewService(),
            userDefaults: isolatedSessionDefaults(),
            fileOperationRunner: runner,
            folderComparisonPermissionRequester: { url, _ in
                requestedURL = url
                return .cancelled
            }
        )
        model.leftPanel.navigate(to: left)
        model.rightPanel.navigate(to: right)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.startFolderComparison()
        for _ in 0..<200 where model.isFolderComparisonRunning {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        model.beginFolderCopy()
        model.chooseFolderCopyDirection(.leftToRight)
        for _ in 0..<200 {
            if case .preview = model.folderComparisonPresentation?.copyFlow { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        model.confirmFolderCopyPlan()
        XCTAssertEqual(requestedURL?.lastPathComponent, "right")
        XCTAssertTrue(model.queuedFileOperations.isEmpty)
        XCTAssertTrue(runner.batchPlans.isEmpty)
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("missing.txt").path))
    }

    func testFolderCopyRequestKeepsCapturedRootsAfterSourceAndDestinationTabsClose() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        let source = left.appendingPathComponent("copy.txt")
        FileManager.default.createFile(atPath: source.path, contents: Data("captured".utf8))
        let runner = ControlledFileOperationRunner()
        let model = AppModel(
            previewService: InertPreviewService(),
            userDefaults: isolatedSessionDefaults(),
            fileOperationRunner: runner,
            folderComparisonPermissionRequester: { url, _ in .granted(url) }
        )
        model.leftPanel.navigate(to: left)
        model.rightPanel.navigate(to: right)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.startFolderComparison()
        for _ in 0..<200 where model.isFolderComparisonRunning {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard case .completed = model.folderComparisonPresentation?.status else {
            return XCTFail("Expected the initial comparison to finish")
        }

        let sourceTab = model.leftPanel
        let destinationTab = model.rightPanel
        model.beginFolderCopy()
        model.chooseFolderCopyDirection(.leftToRight)
        for _ in 0..<200 {
            if case .preview = model.folderComparisonPresentation?.copyFlow { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard case .preview(let preview)? = model.folderComparisonPresentation?.copyFlow else {
            return XCTFail("Expected a directional copy preview")
        }
        XCTAssertEqual(preview.files.map(\.sourceURL.lastPathComponent), ["copy.txt"])
        model.confirmFolderCopyPlan()
        try await waitForBatchInvocation(1, runner: runner)
        XCTAssertEqual(runner.batchPlans[0], preview)

        model.createTab(in: .left)
        model.createTab(in: .right)
        XCTAssertTrue(model.closeTab(sourceTab, in: .left))
        XCTAssertTrue(model.closeTab(destinationTab, in: .right))
        runner.finishNext()
        try await waitForMutationToFinish(model)
        XCTAssertTrue(runner.batchPlans[0].files[0].sourceURL.path.hasSuffix("/left/copy.txt"))
    }

    func testFolderCopyBatchIsQueuedAsOneFIFOOperation() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        let first = left.appendingPathComponent("first.txt")
        let missing = left.appendingPathComponent("missing.txt")
        FileManager.default.createFile(atPath: first.path, contents: Data("first".utf8))
        FileManager.default.createFile(atPath: missing.path, contents: Data("missing".utf8))
        let runner = ControlledFileOperationRunner()
        let model = AppModel(
            previewService: InertPreviewService(),
            userDefaults: isolatedSessionDefaults(),
            fileOperationRunner: runner,
            folderComparisonPermissionRequester: { url, _ in .granted(url) }
        )
        model.leftPanel.navigate(to: left)
        model.rightPanel.navigate(to: right)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.leftPanel.selection = [try FileEntry(url: first).id]
        model.copySelection()
        try await waitForInvocationCount(1, runner: runner)

        model.startFolderComparison()
        for _ in 0..<200 where model.isFolderComparisonRunning {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard case .completed = model.folderComparisonPresentation?.status else {
            return XCTFail("Expected comparison while the first copy is active")
        }
        model.beginFolderCopy()
        model.chooseFolderCopyDirection(.leftToRight)
        for _ in 0..<200 {
            if case .preview = model.folderComparisonPresentation?.copyFlow { break }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard case .preview = model.folderComparisonPresentation?.copyFlow else {
            return XCTFail("Expected a batch preview")
        }
        model.confirmFolderCopyPlan()
        for _ in 0..<100 where model.queuedFileOperations.isEmpty {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTAssertEqual(model.queuedFileOperations.count, 1)
        XCTAssertTrue(runner.batchPlans.isEmpty)

        runner.finishNext()
        try await waitForBatchInvocation(1, runner: runner)
        XCTAssertEqual(runner.invocations.map(\.kind), [.copy, .copy])
        XCTAssertEqual(runner.batchPlans[0].files.map(\.relativePath), ["first.txt", "missing.txt"])
        runner.finishNext()
        try await waitForMutationToFinish(model)
    }

    func testFolderComparisonInvalidatesErrorsAndItemsThatChangeDuringScan() async throws {
        let root = URL(fileURLWithPath: "/fixture")
        let reader = FolderComparisonFixtureReader()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        reader.addDirectory(left, children: ["bad"])
        reader.addDirectory(left.appendingPathComponent("bad"), children: [])
        reader.addDirectory(right, children: [])
        reader.setEnumerationFailure(at: left.appendingPathComponent("bad"))

        do {
            _ = try await FolderComparisonService(reader: reader).compare(FolderComparisonSnapshot(
                leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right
            ))
            XCTFail("Enumeration failure must invalidate the whole comparison")
        } catch let error as FolderComparisonError {
            XCTAssertEqual(error, .enumerationFailed(left.appendingPathComponent("bad")))
        }

        let changedReader = FolderComparisonFixtureReader()
        changedReader.addDirectory(left, children: ["file"])
        changedReader.addFile(left.appendingPathComponent("file"), size: 4)
        changedReader.addDirectory(right, children: [])
        changedReader.changeMetadataOnVerification(at: left.appendingPathComponent("file"))
        do {
            _ = try await FolderComparisonService(reader: changedReader).compare(FolderComparisonSnapshot(
                leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right
            ))
            XCTFail("A changed item must invalidate the whole comparison")
        } catch let error as FolderComparisonError {
            XCTAssertEqual(error, .itemChanged(left.appendingPathComponent("file")))
        }

        let changedListingReader = FolderComparisonFixtureReader()
        changedListingReader.addDirectory(left, children: [])
        changedListingReader.addDirectory(right, children: [])
        changedListingReader.changeChildrenOnVerification(at: left, to: ["appeared-during-scan"])
        do {
            _ = try await FolderComparisonService(reader: changedListingReader).compare(FolderComparisonSnapshot(
                leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right
            ))
            XCTFail("A changed directory listing must invalidate the whole comparison")
        } catch let error as FolderComparisonError {
            XCTAssertEqual(error, .itemChanged(left))
        }

        let invalidRootsReader = FolderComparisonFixtureReader()
        let nonDirectory = root.appendingPathComponent("file")
        invalidRootsReader.addFile(nonDirectory, size: 1)
        do {
            _ = try await FolderComparisonService(reader: invalidRootsReader).compare(FolderComparisonSnapshot(
                leftTabID: UUID(), leftRoot: root.appendingPathComponent("missing"),
                rightTabID: UUID(), rightRoot: right
            ))
            XCTFail("A missing root must not be presented as a successful result")
        } catch let error as FolderComparisonError {
            XCTAssertEqual(error, .missingRoot(root.appendingPathComponent("missing")))
        }
        do {
            _ = try await FolderComparisonService(reader: invalidRootsReader).compare(FolderComparisonSnapshot(
                leftTabID: UUID(), leftRoot: nonDirectory, rightTabID: UUID(), rightRoot: right
            ))
            XCTFail("A non-directory root must not be presented as a successful result")
        } catch let error as FolderComparisonError {
            XCTAssertEqual(error, .notDirectory(nonDirectory))
        }
    }

    func testFolderComparisonCancellationAndUnsupportedRoots() async throws {
        let reader = FolderComparisonFixtureReader()
        let left = URL(fileURLWithPath: "/fixture/left", isDirectory: true)
        let right = URL(fileURLWithPath: "/fixture/right", isDirectory: true)
        let names = (0..<500).map { "file-\($0)" }
        reader.addDirectory(left, children: names)
        reader.addDirectory(right, children: [])
        reader.setMetadataDelay(0.005)
        for name in names { reader.addFile(left.appendingPathComponent(name), size: 1) }
        let progress = ComparisonProgressRecorder()
        let service = FolderComparisonService(reader: reader)
        let task = Task {
            try await service.compare(FolderComparisonSnapshot(
                leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right
            )) { progress.append($0) }
        }
        for _ in 0..<200 where progress.values.isEmpty {
            try await Task.sleep(nanoseconds: 1_000_000)
        }
        XCTAssertFalse(progress.values.isEmpty, "The scan should report progress before cancellation")
        task.cancel()
        do {
            _ = try await task.value
            XCTFail("Cancelled scan must not return a partial result")
        } catch is CancellationError {
            // Expected: cancellation is observed at the next scan checkpoint.
        }

        do {
            _ = try await service.compare(FolderComparisonSnapshot(
                leftTabID: UUID(), leftRoot: URL(string: "ftp://example.test/root")!,
                rightTabID: UUID(), rightRoot: right
            ))
            XCTFail("Remote roots are unsupported")
        } catch let error as FolderComparisonError {
            XCTAssertEqual(error, .unsupportedRoot(URL(string: "ftp://example.test/root")!))
        }
    }

    func testFolderComparisonCapturesRootsAndRequestsPermissionWithoutNavigatingPanels() async throws {
        let reader = FolderComparisonFixtureReader()
        let root = try temporaryDirectory()
        let leftRoot = root.appendingPathComponent("left", isDirectory: true)
        let alternateRoot = root.appendingPathComponent("alternate", isDirectory: true)
        let rightRoot = root.appendingPathComponent("right", isDirectory: true)
        for url in [leftRoot, alternateRoot, rightRoot] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
            reader.addDirectory(url, children: [])
        }
        reader.requirePermission(at: leftRoot)
        reader.requirePermission(at: alternateRoot)
        var shouldGrantPermission = true
        var permissionRequest: (URL, String)?
        let model = AppModel(
            previewService: InertPreviewService(),
            userDefaults: isolatedSessionDefaults(),
            folderComparisonService: FolderComparisonService(reader: reader),
            folderComparisonPermissionRequester: { url, purpose in
                permissionRequest = (url, purpose)
                guard shouldGrantPermission else { return .cancelled }
                reader.grantPermission(at: url)
                return .granted(url)
            }
        )
        model.leftPanel.navigate(to: leftRoot)
        model.rightPanel.navigate(to: rightRoot)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        XCTAssertTrue(model.canStartFolderComparison, "A protected root must remain eligible for explicit permission")

        let originalLeftTabID = model.leftPanel.id
        model.startFolderComparison()
        model.createTab(in: .left)
        model.leftPanel.navigate(to: alternateRoot)
        try await waitForPanel(model.leftPanel)
        for _ in 0..<200 where model.isFolderComparisonRunning {
            try await Task.sleep(nanoseconds: 5_000_000)
        }

        guard case .completed(let result)? = model.folderComparisonPresentation?.status else {
            return XCTFail("Expected comparison to complete after permission grant")
        }
        XCTAssertEqual(result.snapshot.leftTabID, originalLeftTabID)
        XCTAssertEqual(result.snapshot.leftRoot, leftRoot.standardizedFileURL)
        XCTAssertEqual(result.snapshot.rightRoot, rightRoot.standardizedFileURL)
        XCTAssertEqual(model.leftPanel.directory, alternateRoot.standardizedFileURL)
        XCTAssertEqual(model.rightPanel.directory, rightRoot.standardizedFileURL)
        XCTAssertEqual(permissionRequest?.0, leftRoot.standardizedFileURL)
        XCTAssertTrue(permissionRequest?.1.contains(leftRoot.path) == true)

        shouldGrantPermission = false
        model.startFolderComparison()
        for _ in 0..<200 where model.isFolderComparisonRunning {
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        guard case .failed(.permissionCancelled(let deniedURL))? = model.folderComparisonPresentation?.status else {
            return XCTFail("Cancelling the explicit permission prompt should fail without a partial result")
        }
        XCTAssertEqual(deniedURL, alternateRoot.standardizedFileURL)
        XCTAssertEqual(model.leftPanel.directory, alternateRoot.standardizedFileURL)
        XCTAssertEqual(model.rightPanel.directory, rightRoot.standardizedFileURL)
    }

    func testFolderComparisonActionIsLocalOnly() async throws {
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        XCTAssertTrue(model.canStartFolderComparison)

        let remoteLocation = try RemoteLocation(scheme: .ftps, host: "compare.example.test")
        model.rightPanel.attachFTPReadOnly(
            service: FTPConnectionService(backend: DisconnectCountingFTPBackend()),
            location: remoteLocation,
            session: RemoteSession(location: remoteLocation),
            initialEntries: []
        )
        XCTAssertFalse(model.canStartFolderComparison)
        XCTAssertNotNil(model.folderComparisonUnavailableReason)
    }

    func testAppModelPublishesWhenActiveComparisonPanelFinishesLoading() async throws {
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        var updateCount = 0
        let stopObserving = observeTrackedChanges(of: { _ = model.canStartFolderComparison }) {
            updateCount += 1
        }
        defer { stopObserving() }

        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        try await waitUntil("initial observation notification delivered") { updateCount > 0 }
        XCTAssertGreaterThan(updateCount, 0, "Initial panel loads should invalidate availability in the parent view")
        XCTAssertTrue(model.canStartFolderComparison)

        let previousUpdateCount = updateCount
        model.createTab(in: .left)
        XCTAssertFalse(model.canStartFolderComparison, "The new active tab is still loading")
        try await waitForPanel(model.leftPanel)
        try await waitUntil("new tab observation notification delivered") { updateCount > previousUpdateCount }
        XCTAssertGreaterThan(updateCount, previousUpdateCount, "Loading completion on a newly active tab should invalidate availability")
        XCTAssertTrue(model.canStartFolderComparison)
    }

    func testFolderComparisonAppliesModificationTimeTolerance() async throws {
        let reader = FolderComparisonFixtureReader()
        let root = URL(fileURLWithPath: "/fixture-mtime-tolerance", isDirectory: true)
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        let names = [
            "apfs-vs-smb.txt",
            "apfs-vs-fat-boundary.txt",
            "beyond-tolerance.txt",
            "size-diff-within-tolerance.txt"
        ]
        reader.addDirectory(left, children: names)
        reader.addDirectory(right, children: names)

        let base = 1_700_000_000.0
        reader.addFile(left.appendingPathComponent("apfs-vs-smb.txt"), size: 100, modified: Date(timeIntervalSince1970: base + 0.987654))
        reader.addFile(right.appendingPathComponent("apfs-vs-smb.txt"), size: 100, modified: Date(timeIntervalSince1970: base))

        reader.addFile(left.appendingPathComponent("apfs-vs-fat-boundary.txt"), size: 100, modified: Date(timeIntervalSince1970: base + 2.0))
        reader.addFile(right.appendingPathComponent("apfs-vs-fat-boundary.txt"), size: 100, modified: Date(timeIntervalSince1970: base))

        reader.addFile(left.appendingPathComponent("beyond-tolerance.txt"), size: 100, modified: Date(timeIntervalSince1970: base + 2.5))
        reader.addFile(right.appendingPathComponent("beyond-tolerance.txt"), size: 100, modified: Date(timeIntervalSince1970: base))

        reader.addFile(left.appendingPathComponent("size-diff-within-tolerance.txt"), size: 100, modified: Date(timeIntervalSince1970: base + 0.5))
        reader.addFile(right.appendingPathComponent("size-diff-within-tolerance.txt"), size: 120, modified: Date(timeIntervalSince1970: base))

        let defaultResult = try await FolderComparisonService(reader: reader).compare(FolderComparisonSnapshot(
            leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right
        ))
        XCTAssertEqual(
            defaultResult.differences.map(\.relativePath),
            ["beyond-tolerance.txt", "size-diff-within-tolerance.txt"]
        )
        XCTAssertTrue(defaultResult.differences.allSatisfy { $0.kind == .metadataMismatch })

        // Zero tolerance falls back to exact timestamp matching.
        let strictResult = try await FolderComparisonService(reader: reader).compare(FolderComparisonSnapshot(
            leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right,
            modificationTimeTolerance: 0
        ))
        XCTAssertEqual(strictResult.differences.map(\.relativePath), names.sorted())
        XCTAssertTrue(FolderComparisonService.modificationDatesMatch(nil, nil))
        XCTAssertFalse(FolderComparisonService.modificationDatesMatch(nil, Date(timeIntervalSince1970: base)))
    }

    func testFolderComparisonScansLeftAndRightConcurrently() async throws {
        final class BarrierFolderReader: FolderComparisonReading, @unchecked Sendable {
            private let leftRoot: URL
            private let rightRoot: URL
            private let condition = NSCondition()
            private var arrivedRoots: Set<String> = []
            private var activeSides = 0
            private(set) var maxObservedConcurrency = 0

            init(leftRoot: URL, rightRoot: URL) {
                self.leftRoot = leftRoot.standardizedFileURL
                self.rightRoot = rightRoot.standardizedFileURL
            }

            func metadata(at url: URL) throws -> FolderComparisonFileMetadata {
                let path = url.standardizedFileURL.path
                let isDir = path == leftRoot.path || path == rightRoot.path
                return FolderComparisonFileMetadata(
                    type: isDir ? .directory : .file,
                    size: isDir ? nil : 4,
                    modified: isDir ? nil : Date(timeIntervalSince1970: 1_700_000_000),
                    isHidden: false,
                    fingerprint: FolderComparisonFingerprint(
                        device: 1, inode: UInt64(path.utf8.reduce(0) { $0 + Int($1) }),
                        mode: 1, size: isDir ? 0 : 4,
                        modificationSeconds: 1_700_000_000, modificationNanoseconds: 0,
                        changeSeconds: 1_700_000_000, changeNanoseconds: 0
                    )
                )
            }

            func children(at directoryURL: URL, includeHidden: Bool) throws -> [String] {
                let path = directoryURL.standardizedFileURL.path
                condition.lock()
                let isFirstVisit = arrivedRoots.insert(path).inserted
                if isFirstVisit {
                    activeSides += 1
                    maxObservedConcurrency = max(maxObservedConcurrency, activeSides)
                    condition.broadcast()
                    let deadline = Date().addingTimeInterval(2.0)
                    while arrivedRoots.count < 2, Date() < deadline {
                        condition.wait(until: deadline)
                    }
                    activeSides -= 1
                }
                condition.unlock()
                return ["shared.txt"]
            }

            func symbolicLinkTarget(at url: URL) throws -> String { "" }
        }

        let left = URL(fileURLWithPath: "/fixture-parallel/left", isDirectory: true)
        let right = URL(fileURLWithPath: "/fixture-parallel/right", isDirectory: true)
        let reader = BarrierFolderReader(leftRoot: left, rightRoot: right)
        let result = try await FolderComparisonService(reader: reader).compare(FolderComparisonSnapshot(
            leftTabID: UUID(), leftRoot: left, rightTabID: UUID(), rightRoot: right
        ))
        XCTAssertTrue(result.differences.isEmpty)
        XCTAssertEqual(reader.maxObservedConcurrency, 2)
    }

    // MARK: - Compare Panels options (#203)

    private func makeComparisonOptionsModel(
        left: URL, right: URL, reader: any FolderComparisonReading = LocalFolderComparisonReader(),
        defaults: UserDefaults? = nil
    ) async throws -> AppModel {
        let model = AppModel(
            previewService: InertPreviewService(),
            userDefaults: defaults ?? isolatedSessionDefaults(),
            folderComparisonService: FolderComparisonService(reader: reader)
        )
        model.leftPanel.navigate(to: left)
        model.rightPanel.navigate(to: right)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        return model
    }

    private func completedComparison(_ model: AppModel, _ description: String) async throws -> FolderComparisonResult {
        try await waitUntil(description) {
            if case .completed? = model.folderComparisonPresentation?.status { return !model.isFolderComparisonRunning }
            return false
        }
        guard case .completed(let result)? = model.folderComparisonPresentation?.status else {
            return try XCTUnwrap(nil as FolderComparisonResult?, "No completed comparison: \(description)")
        }
        return result
    }

    func testFolderComparisonContentsOptionRerunsWithHashedContents() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        let sharedDate = Date(timeIntervalSince1970: 1_600_000_000)
        // Equal size and mtime, different bytes.
        try Data("AAAA".utf8).write(to: left.appendingPathComponent("same-metadata.txt"))
        try Data("BBBB".utf8).write(to: right.appendingPathComponent("same-metadata.txt"))
        // Identical bytes, mtime far outside the tolerance.
        try Data("same".utf8).write(to: left.appendingPathComponent("same-bytes.txt"))
        try Data("same".utf8).write(to: right.appendingPathComponent("same-bytes.txt"))
        for side in [left, right] {
            try FileManager.default.setAttributes([.modificationDate: sharedDate],
                ofItemAtPath: side.appendingPathComponent("same-metadata.txt").path)
        }
        try FileManager.default.setAttributes([.modificationDate: sharedDate],
            ofItemAtPath: left.appendingPathComponent("same-bytes.txt").path)
        try FileManager.default.setAttributes([.modificationDate: sharedDate.addingTimeInterval(100)],
            ofItemAtPath: right.appendingPathComponent("same-bytes.txt").path)

        let defaults = isolatedSessionDefaults()
        let model = try await makeComparisonOptionsModel(left: left, right: right, defaults: defaults)
        model.startFolderComparison()
        let initial = try await completedComparison(model, "default comparison")
        let presentationID = try XCTUnwrap(model.folderComparisonPresentation?.id)
        let original = try XCTUnwrap(model.folderComparisonPresentation?.snapshot)
        XCTAssertFalse(original.compareFileContents)
        XCTAssertFalse(original.includeHiddenEntries)
        XCTAssertEqual(initial.differences.map(\.relativePath), ["same-bytes.txt"])
        XCTAssertTrue(model.canChangeFolderComparisonOptions)

        model.setFolderComparisonOptions(includeHiddenEntries: false, compareFileContents: true)
        let rerun = try XCTUnwrap(model.folderComparisonPresentation)
        XCTAssertEqual(rerun.id, presentationID, "Re-running must keep the sheet presented")
        XCTAssertTrue(rerun.snapshot.compareFileContents)
        XCTAssertFalse(rerun.snapshot.includeHiddenEntries)
        XCTAssertEqual(rerun.snapshot.leftTabID, original.leftTabID)
        XCTAssertEqual(rerun.snapshot.rightTabID, original.rightTabID)
        XCTAssertEqual(rerun.snapshot.leftRoot, original.leftRoot)
        XCTAssertEqual(rerun.snapshot.rightRoot, original.rightRoot)
        XCTAssertNil(rerun.copyFlow)
        XCTAssertFalse(rerun.isStale)
        let hashed = try await completedComparison(model, "content comparison")
        XCTAssertTrue(hashed.snapshot.compareFileContents)
        XCTAssertEqual(hashed.differences.map(\.relativePath), ["same-metadata.txt"])
        XCTAssertEqual(hashed.differences.first?.kind, .metadataMismatch)

        model.setFolderComparisonOptions(includeHiddenEntries: false, compareFileContents: false)
        let metadataAgain = try await completedComparison(model, "metadata comparison again")
        XCTAssertFalse(metadataAgain.snapshot.compareFileContents)
        XCTAssertEqual(metadataAgain.differences.map(\.relativePath), ["same-bytes.txt"])

        // No persistence: the next comparison starts with both options off.
        model.setFolderComparisonOptions(includeHiddenEntries: true, compareFileContents: true)
        _ = try await completedComparison(model, "both options on")
        model.dismissFolderComparison()
        model.startFolderComparison()
        _ = try await completedComparison(model, "reopened comparison")
        XCTAssertEqual(model.folderComparisonPresentation?.snapshot.compareFileContents, false)
        XCTAssertEqual(model.folderComparisonPresentation?.snapshot.includeHiddenEntries, false)
        let other = try await makeComparisonOptionsModel(left: left, right: right, defaults: defaults)
        other.startFolderComparison()
        _ = try await completedComparison(other, "comparison in a new model")
        XCTAssertEqual(other.folderComparisonPresentation?.snapshot.compareFileContents, false)
        XCTAssertEqual(other.folderComparisonPresentation?.snapshot.includeHiddenEntries, false)
    }

    func testFolderComparisonHiddenOptionListsHiddenItemsOnlyWhenOn() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        try Data("hidden".utf8).write(to: left.appendingPathComponent(".hidden.txt"))
        try Data("visible".utf8).write(to: left.appendingPathComponent("visible.txt"))

        let model = try await makeComparisonOptionsModel(left: left, right: right)
        model.startFolderComparison()
        let initial = try await completedComparison(model, "default comparison")
        XCTAssertEqual(initial.differences.map(\.relativePath), ["visible.txt"])

        model.setFolderComparisonOptions(includeHiddenEntries: true, compareFileContents: false)
        XCTAssertEqual(model.folderComparisonPresentation?.snapshot.includeHiddenEntries, true)
        let withHidden = try await completedComparison(model, "comparison with hidden items")
        XCTAssertTrue(withHidden.snapshot.includeHiddenEntries)
        XCTAssertEqual(withHidden.differences.map(\.relativePath), [".hidden.txt", "visible.txt"])
        XCTAssertEqual(withHidden.differences.first?.kind, .onlyLeft)

        model.setFolderComparisonOptions(includeHiddenEntries: false, compareFileContents: false)
        let withoutHidden = try await completedComparison(model, "comparison without hidden items")
        XCTAssertEqual(withoutHidden.differences.map(\.relativePath), ["visible.txt"])
    }

    func testFolderComparisonCancelDuringHashingAndStaleRunNeverOverwriteTheNewRun() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        for side in [left, right] {
            try Data("first".utf8).write(to: side.appendingPathComponent("gate.bin"))
            try Data("second".utf8).write(to: side.appendingPathComponent("gate2.bin"))
        }
        try Data("hidden".utf8).write(to: left.appendingPathComponent(".hidden.txt"))
        let reader = GatedFolderComparisonReader()
        defer { reader.releaseAll() }
        let model = try await makeComparisonOptionsModel(left: left, right: right, reader: reader)
        model.startFolderComparison()
        _ = try await completedComparison(model, "default comparison")

        // A hashing run is stopped right before the left gate.bin is hashed.
        reader.arm(suffix: "/left/gate.bin")
        model.setFolderComparisonOptions(includeHiddenEntries: false, compareFileContents: true)
        try await waitUntil("old run reaches the hashing gate") { reader.hasReached("/left/gate.bin") }
        guard case .scanning? = model.folderComparisonPresentation?.status else {
            return XCTFail("Expected a running content comparison")
        }
        XCTAssertFalse(model.canChangeFolderComparisonOptions, "Options are disabled while the comparison runs")
        model.setFolderComparisonOptions(includeHiddenEntries: true, compareFileContents: true)
        XCTAssertEqual(model.folderComparisonPresentation?.snapshot.includeHiddenEntries, false,
            "A change while running must be ignored")

        model.cancelFolderComparison()
        XCTAssertEqual(model.folderComparisonPresentation?.status, .cancelled)
        XCTAssertTrue(model.canChangeFolderComparisonOptions, "Options are enabled again after Cancel")

        // The user changes an option while the cancelled run is still stuck in hashing.
        reader.arm(suffix: "/left/gate2.bin")
        model.setFolderComparisonOptions(includeHiddenEntries: true, compareFileContents: true)
        XCTAssertEqual(model.folderComparisonPresentation?.snapshot.includeHiddenEntries, true)
        try await waitUntil("new run reaches its gate") { reader.hasReached("/left/gate2.bin") }

        // The cancelled run finishes now; it must not touch the new run.
        reader.release(suffix: "/left/gate.bin")
        try await waitUntil("old run leaves the gate") { reader.hasPassed("/left/gate.bin") }
        try await Task.sleep(nanoseconds: 300_000_000)
        guard case .scanning? = model.folderComparisonPresentation?.status else {
            return XCTFail("The cancelled run overwrote the new run: \(String(describing: model.folderComparisonPresentation?.status))")
        }
        XCTAssertTrue(model.isFolderComparisonRunning, "The cancelled run must not clear the new run's task")

        reader.release(suffix: "/left/gate2.bin")
        let result = try await completedComparison(model, "new run completes")
        XCTAssertTrue(result.snapshot.includeHiddenEntries)
        XCTAssertTrue(result.snapshot.compareFileContents)
        XCTAssertEqual(result.differences.map(\.relativePath), [".hidden.txt"])

        // A plain cancel during hashing stays cancelled; no late result appears.
        reader.arm(suffix: "/left/gate.bin")
        model.setFolderComparisonOptions(includeHiddenEntries: false, compareFileContents: true)
        try await waitUntil("third run reaches the hashing gate") { reader.hasReached("/left/gate.bin") }
        model.cancelFolderComparison()
        reader.release(suffix: "/left/gate.bin")
        try await waitUntil("third run leaves the gate") { reader.hasPassed("/left/gate.bin") }
        try await waitUntil("cancelled task ends") { !model.isFolderComparisonRunning }
        try await Task.sleep(nanoseconds: 300_000_000)
        XCTAssertEqual(model.folderComparisonPresentation?.status, .cancelled,
            "A cancelled hashing run must never show a result")
    }

    func testFolderComparisonOptionsAreIgnoredDuringACopyFlow() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        try Data("copy me".utf8).write(to: left.appendingPathComponent("missing.txt"))
        let model = try await makeComparisonOptionsModel(left: left, right: right)
        model.startFolderComparison()
        _ = try await completedComparison(model, "default comparison")

        func assertIgnored(_ state: String) {
            XCTAssertFalse(model.canChangeFolderComparisonOptions, "Options must be disabled: \(state)")
            let before = model.folderComparisonPresentation
            model.setFolderComparisonOptions(includeHiddenEntries: true, compareFileContents: true)
            XCTAssertEqual(model.folderComparisonPresentation, before, "Options must be ignored: \(state)")
            XCTAssertFalse(model.isFolderComparisonRunning, "No comparison may start: \(state)")
        }

        model.beginFolderUpdate()
        assertIgnored("choosing the Update direction")
        model.chooseFolderCopyDirection(.leftToRight)
        assertIgnored("rescanning for the preview")
        try await waitUntil("Update preview") {
            if case .preview? = model.folderComparisonPresentation?.copyFlow { return true }
            return false
        }
        assertIgnored("Update preview")
        model.cancelFolderCopyFlow()
        XCTAssertTrue(model.canChangeFolderComparisonOptions)

        model.beginFolderMirror()
        assertIgnored("choosing the Mirror direction")
        model.cancelFolderCopyFlow()
        model.beginFolderCopy()
        assertIgnored("choosing the Copy direction")
        model.cancelFolderCopyFlow()

        model.setFolderComparisonOptions(includeHiddenEntries: true, compareFileContents: false)
        XCTAssertEqual(model.folderComparisonPresentation?.snapshot.includeHiddenEntries, true)
        _ = try await completedComparison(model, "comparison after the copy flow")
    }
}

/// Wraps the local reader and stops a scan before a named file is read, so a test can cancel
/// a comparison deterministically while that file is about to be hashed.
private final class GatedFolderComparisonReader: FolderComparisonReading, @unchecked Sendable {
    private let base = LocalFolderComparisonReader()
    private let condition = NSCondition()
    private var armed: Set<String> = []
    private var reached: Set<String> = []
    private var released: Set<String> = []
    private var passed: Set<String> = []

    func arm(suffix: String) {
        condition.lock()
        armed.insert(suffix)
        reached.remove(suffix)
        released.remove(suffix)
        passed.remove(suffix)
        condition.unlock()
    }

    func hasReached(_ suffix: String) -> Bool { locked { reached.contains(suffix) } }
    func hasPassed(_ suffix: String) -> Bool { locked { passed.contains(suffix) } }

    func release(suffix: String) {
        condition.lock()
        released.insert(suffix)
        condition.broadcast()
        condition.unlock()
    }

    func releaseAll() {
        condition.lock()
        released.formUnion(reached)
        armed.removeAll()
        condition.broadcast()
        condition.unlock()
    }

    func metadata(at url: URL) throws -> FolderComparisonFileMetadata {
        let path = url.standardizedFileURL.path
        condition.lock()
        if let suffix = armed.first(where: { path.hasSuffix($0) }) {
            armed.remove(suffix) // One-shot: later scans pass freely.
            reached.insert(suffix)
            let deadline = Date().addingTimeInterval(10)
            while !released.contains(suffix), Date() < deadline { condition.wait(until: deadline) }
            passed.insert(suffix)
        }
        condition.unlock()
        return try base.metadata(at: url)
    }

    func children(at directoryURL: URL, includeHidden: Bool) throws -> [String] {
        try base.children(at: directoryURL, includeHidden: includeHidden)
    }

    func symbolicLinkTarget(at url: URL) throws -> String { try base.symbolicLinkTarget(at: url) }

    private func locked<T>(_ body: () -> T) -> T {
        condition.lock()
        defer { condition.unlock() }
        return body()
    }
}
