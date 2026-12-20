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
    func testCleanSingleLocalCopyFailureCanBeRetriedAsFreshLinkedAttempt() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        let source = left.appendingPathComponent("note.txt")
        try Data("retry me".utf8).write(to: source)

        let runner = ControlledFileOperationRunner()
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                             fileOperationRunner: runner)
        model.leftPanel.navigate(to: left)
        model.rightPanel.navigate(to: right)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.leftPanel.selection = [try FileEntry(url: source).id]

        model.copySelection()
        try await waitForInvocationCount(1, runner: runner)
        runner.finishNext(error: LocalCopyExecutionFailure(CocoaError(.fileReadUnknown), disposition: .clean))
        try await waitForMutationToFinish(model)

        let original = try XCTUnwrap(model.completedTransfers.first)
        XCTAssertEqual(original.outcome, .failed)
        XCTAssertEqual(original.failureDisposition, .clean)
        let intent = try XCTUnwrap(original.retryIntent)
        XCTAssertEqual(intent.sourceURL, source.standardizedFileURL)
        XCTAssertEqual(intent.destinationURL, right.appendingPathComponent("note.txt").standardizedFileURL)
        XCTAssertFalse(FileManager.default.fileExists(atPath: intent.destinationURL.path))
        model.errorMessage = nil
        XCTAssertTrue(model.canRetryTransfer(original))

        model.retryFailedTransfer(original.id)
        try await waitForInvocationCount(2, runner: runner)
        XCTAssertEqual(runner.invocations[1].kind, .copy)
        XCTAssertEqual(runner.invocations[1].sources, [source.standardizedFileURL])
        XCTAssertEqual(runner.invocations[1].targetDirectory, right.standardizedFileURL)
        runner.finishNext()
        try await waitForMutationToFinish(model)

        XCTAssertEqual(model.completedTransfers.count, 2)
        XCTAssertEqual(model.completedTransfers[0].id, original.id)
        XCTAssertEqual(model.completedTransfers[0].outcome, .failed)
        XCTAssertNotEqual(model.completedTransfers[1].id, original.id)
        XCTAssertEqual(model.completedTransfers[1].retryParentTransferID, original.id)
        XCTAssertEqual(model.completedTransfers[1].outcome, .completed)
    }

    func testCopyMissingSourceReportsRecovery() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("missing.txt")
        let target = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        do {
            try await SafeFileOperations(history: OperationHistory()).copyAsync(
                [source], to: target, progress: { _ in }, resolveConflict: { _, _ in .init(choice: .cancel) })
            XCTFail("Missing source must fail")
        } catch {
            XCTAssertEqual(error.localizedDescription, FileManagerError.copySourceChanged(source).localizedDescription)
            XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("missing.txt").path))
        }
    }

    func testRetryBlocksWhenSourceFingerprintChangedAfterOriginalFailure() async throws {
        _ = NSApplication.shared
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        let source = left.appendingPathComponent("note.txt")
        try Data("before".utf8).write(to: source)

        let runner = ControlledFileOperationRunner()
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                             fileOperationRunner: runner)
        model.leftPanel.navigate(to: left)
        model.rightPanel.navigate(to: right)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.leftPanel.selection = [try FileEntry(url: source).id]
        model.copySelection()
        try await waitForInvocationCount(1, runner: runner)
        runner.finishNext(error: LocalCopyExecutionFailure(CocoaError(.fileReadUnknown), disposition: .clean))
        try await waitForMutationToFinish(model)

        let original = try XCTUnwrap(model.completedTransfers.first)
        model.errorMessage = nil
        try Data("changed".utf8).write(to: source)
        model.retryFailedTransfer(original.id)

        XCTAssertEqual(runner.invocations.count, 1)
        XCTAssertTrue(FileManager.default.contents(atPath: right.appendingPathComponent("note.txt").path) == nil)
        XCTAssertEqual(model.completedTransfers.count, 1)
        XCTAssertEqual(model.errorMessage, FileManagerError.copySourceChanged(source).localizedDescription)
    }

    func testRetryBlocksWhenTargetDirectoryWasReplaced() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        let displacedRight = root.appendingPathComponent("right-original", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        let source = left.appendingPathComponent("note.txt")
        try Data("unchanged".utf8).write(to: source)

        let runner = ControlledFileOperationRunner()
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                             fileOperationRunner: runner)
        model.leftPanel.navigate(to: left)
        model.rightPanel.navigate(to: right)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.leftPanel.selection = [try FileEntry(url: source).id]
        model.copySelection()
        try await waitForInvocationCount(1, runner: runner)
        runner.finishNext(error: LocalCopyExecutionFailure(CocoaError(.fileReadUnknown), disposition: .clean))
        try await waitForMutationToFinish(model)

        let original = try XCTUnwrap(model.completedTransfers.first)
        model.errorMessage = nil
        try FileManager.default.moveItem(at: right, to: displacedRight)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        model.retryFailedTransfer(original.id)

        XCTAssertEqual(runner.invocations.count, 1)
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: right.path).isEmpty)
        XCTAssertTrue(FileManager.default.fileExists(atPath: displacedRight.path))
        XCTAssertNotNil(model.errorMessage)
    }

    func testLocalCopyRetryIntentOnlyCapturesSingleRegularFileCopies() async throws {
        let root = try temporaryDirectory()
        let target = root.appendingPathComponent("target", isDirectory: true)
        let file = root.appendingPathComponent("item.txt")
        let directory = root.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data("item".utf8).write(to: file)
        let copyAsDestination = target.appendingPathComponent("renamed.txt")
        try Data("keep this original".utf8).write(to: copyAsDestination)

        let copyAsIntent = try XCTUnwrap(LocalCopyRetryIntent.capture(sources: [file], targetDirectory: target,
                                                                      destinationName: "renamed.txt", wasCopyAs: true))
        XCTAssertTrue(copyAsIntent.wasCopyAs)
        XCTAssertEqual(copyAsIntent.destinationURL, copyAsDestination.standardizedFileURL)
        XCTAssertTrue(copyAsIntent.originalDestinationWasPresent)
        XCTAssertTrue(try XCTUnwrap(copyAsIntent.originalDestinationSnapshot).matchesCurrent(at: copyAsDestination,
                                                                                            fileManager: .default))
        let retryRequest = QueuedFileOperation(retrying: copyAsIntent, parentTransferID: UUID())
        XCTAssertEqual(retryRequest.destinationName, "renamed.txt", "Retry must preserve the Copy As destination")
        XCTAssertEqual(try Data(contentsOf: copyAsDestination), Data("keep this original".utf8))
        XCTAssertNil(LocalCopyRetryIntent.capture(sources: [directory], targetDirectory: target,
                                                  destinationName: nil, wasCopyAs: false))
        XCTAssertNil(LocalCopyRetryIntent.capture(sources: [file, file], targetDirectory: target,
                                                  destinationName: nil, wasCopyAs: false))
    }

    func testPartialRetryCancellationKeepsRecoveryEvidenceWhenSourceChanges() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        let source = left.appendingPathComponent("note.txt")
        try Data("before".utf8).write(to: source)

        let runner = ControlledFileOperationRunner()
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                             fileOperationRunner: runner)
        model.leftPanel.navigate(to: left)
        model.rightPanel.navigate(to: right)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.leftPanel.selection = [try FileEntry(url: source).id]
        model.copySelection()
        try await waitForInvocationCount(1, runner: runner)
        runner.finishNext(error: LocalCopyExecutionFailure(CocoaError(.fileReadUnknown), disposition: .clean))
        try await waitForMutationToFinish(model)
        let original = try XCTUnwrap(model.completedTransfers.first)

        model.errorMessage = nil
        model.retryFailedTransfer(original.id)
        try await waitForInvocationCount(2, runner: runner)
        try Data("changed during retry".utf8).write(to: source)
        let partial = root.appendingPathComponent("partial-copy.txt")
        runner.finishNext(error: LocalCopyExecutionFailure(CancellationError(), disposition: .partialUncertain,
                                                            affectedPaths: [partial]))
        try await waitForMutationToFinish(model)

        let retry = try XCTUnwrap(model.completedTransfers.last)
        XCTAssertEqual(retry.outcome, .failed)
        XCTAssertEqual(retry.failureDisposition, .partialUncertain)
        XCTAssertTrue(retry.detail.contains(partial.path))
        XCTAssertTrue(retry.detail.contains(source.lastPathComponent), "Changed-source validation reason should be appended")
    }

    func testRetryPromptsForNewCollisionAndLeavesPausedQueuePaused() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        let first = left.appendingPathComponent("first.txt")
        let second = left.appendingPathComponent("second.txt")
        try Data("first".utf8).write(to: first)
        try Data("second".utf8).write(to: second)

        let prompts = CopyConflictPromptRecorder()
        let runner = ControlledFileOperationRunner()
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                             fileOperationRunner: runner,
                             copyConflictResolver: { source, destination in
                                 prompts.append(source: source, destination: destination, choice: "skip")
                                 return CopyConflictDecision(choice: .skip)
                             })
        model.leftPanel.navigate(to: left)
        model.rightPanel.navigate(to: right)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.leftPanel.selection = [try FileEntry(url: first).id]
        model.copySelection()
        try await waitForInvocationCount(1, runner: runner)
        model.leftPanel.selection = [try FileEntry(url: second).id]
        model.copySelection()
        XCTAssertEqual(model.queuedFileOperations.count, 1)

        runner.finishNext(error: LocalCopyExecutionFailure(CocoaError(.fileReadUnknown), disposition: .clean))
        try await waitForMutationStateToClear(model)
        XCTAssertTrue(model.isFileOperationQueuePaused)
        let original = try XCTUnwrap(model.completedTransfers.first)
        model.errorMessage = nil
        try Data("new occupant".utf8).write(to: right.appendingPathComponent("first.txt"))
        model.retryFailedTransfer(original.id)
        model.retryFailedTransfer(original.id)
        try await waitForInvocationCount(2, runner: runner)
        XCTAssertEqual(runner.invocations.count, 2, "The synchronous retry reservation rejects duplicates")
        XCTAssertFalse(model.canRetryTransfer(original))

        XCTAssertEqual(runner.invocations[1].destinationName, nil)
        XCTAssertEqual(prompts.values.map(\.destination), [right.appendingPathComponent("first.txt").standardizedFileURL])
        XCTAssertEqual(prompts.values.map(\.choice), ["skip"])
        XCTAssertEqual(runner.conflictChoices, ["skip"])
        runner.finishNext()
        try await waitForMutationStateToClear(model)

        XCTAssertEqual(model.completedTransfers.first?.outcome, .failed, "The original failure row remains available")
        XCTAssertEqual(model.completedTransfers.last?.retryParentTransferID, original.id)
        XCTAssertEqual(model.completedTransfers.last?.outcome, .completed)
        XCTAssertTrue(model.isFileOperationQueuePaused, "A successful retry must not resume a previously paused queue")
        XCTAssertEqual(model.queuedFileOperations.count, 1)
        XCTAssertEqual(runner.invocations.count, 2, "The queued operation must remain pending")
        model.continueFileOperationQueue()
        try await waitForInvocationCount(3, runner: runner)
        XCTAssertFalse(model.isFileOperationQueuePaused)
        XCTAssertEqual(runner.invocations[2].sources, [second.standardizedFileURL])
        XCTAssertTrue(model.queuedFileOperations.isEmpty)
        runner.finishNext()
        try await waitForMutationStateToClear(model)
    }

    func testPausedRetryFailureAndCancellationKeepPendingQueueStableUntilContinue() async throws {
        let (model, runner, first, second, third, _) = try await queuedOperationFixture()
        runner.finishNext(error: LocalCopyExecutionFailure(CocoaError(.fileReadUnknown), disposition: .clean))
        try await waitForQueuePause(model)
        let original = try XCTUnwrap(model.completedTransfers.first)
        let pendingIDs = model.queuedFileOperations.map(\.id)
        XCTAssertEqual(model.queuedFileOperations.map(\.sources), [[second.standardizedFileURL], [third.standardizedFileURL]])

        model.errorMessage = nil
        model.retryFailedTransfer(original.id)
        try await waitForInvocationCount(2, runner: runner)
        runner.finishNext(error: LocalCopyExecutionFailure(CocoaError(.fileReadUnknown), disposition: .clean))
        try await waitForMutationStateToClear(model)
        XCTAssertTrue(model.isFileOperationQueuePaused)
        XCTAssertEqual(model.queuedFileOperations.map(\.id), pendingIDs)
        XCTAssertEqual(model.queuedFileOperations.map(\.sources), [[second.standardizedFileURL], [third.standardizedFileURL]])

        model.errorMessage = nil
        model.retryFailedTransfer(original.id)
        try await waitForInvocationCount(3, runner: runner)
        runner.finishNext(error: LocalCopyExecutionFailure(CancellationError(), disposition: .clean))
        try await waitForMutationStateToClear(model)
        XCTAssertTrue(model.isFileOperationQueuePaused)
        XCTAssertEqual(model.queuedFileOperations.map(\.id), pendingIDs)
        XCTAssertEqual(model.queuedFileOperations.count, 2)
        XCTAssertEqual(model.completedTransfers.last?.outcome, .cancelled)

        model.continueFileOperationQueue()
        try await waitForInvocationCount(4, runner: runner)
        XCTAssertFalse(model.isFileOperationQueuePaused)
        XCTAssertEqual(runner.invocations[3].sources, [second.standardizedFileURL])
        runner.finishNext()
        try await waitForInvocationCount(5, runner: runner)
        XCTAssertEqual(runner.invocations[4].sources.last?.lastPathComponent, "third.txt")
        runner.finishNext()
        try await waitForMutationStateToClear(model)
        XCTAssertTrue(model.queuedFileOperations.isEmpty)
        XCTAssertFalse(model.isFileOperationQueuePaused)
        XCTAssertEqual(runner.invocations.first?.sources, [first.standardizedFileURL])
    }

    func testRetryAdmissionRejectsModalAndActiveLocalMutationThenAllowsRetry() async throws {
        let (model, runner, original, source, blocker, _, _) = try await retryableCopyFixture()

        model.showSearchSheet = true
        XCTAssertFalse(model.canRetryTransfer(original))
        model.retryFailedTransfer(original.id)
        XCTAssertEqual(runner.invocations.count, 1)
        model.showSearchSheet = false
        XCTAssertTrue(model.canRetryTransfer(original))

        model.leftPanel.selection = [try FileEntry(url: blocker).id]
        model.copySelection()
        try await waitForInvocationCount(2, runner: runner)
        XCTAssertFalse(model.canRetryTransfer(original))
        model.retryFailedTransfer(original.id)
        XCTAssertEqual(runner.invocations.count, 2)
        runner.finishNext()
        try await waitForMutationStateToClear(model)

        XCTAssertTrue(model.canRetryTransfer(original))
        model.retryFailedTransfer(original.id)
        try await waitForInvocationCount(3, runner: runner)
        XCTAssertEqual(runner.invocations.last?.sources, [source.standardizedFileURL])
        runner.finishNext()
        try await waitForMutationStateToClear(model)
        XCTAssertEqual(model.completedTransfers.last?.retryParentTransferID, original.id)
        XCTAssertEqual(model.completedTransfers.last?.outcome, .completed)
    }

    func testRetryAdmissionWaitsForArchiveMutationToClear() async throws {
        let archiveService = BlockingArchiveService()
        let (model, runner, original, source, _, root, _) = try await retryableCopyFixture(archiveService: archiveService)
        model.startCreateArchive(sources: [source], format: .zip, destination: root.appendingPathComponent("busy.zip"))
        try await waitUntilStarted(archiveService)

        XCTAssertFalse(model.canRetryTransfer(original))
        model.retryFailedTransfer(original.id)
        XCTAssertEqual(runner.invocations.count, 1)
        archiveService.release()
        try await waitForMutationStateToClear(model)

        model.errorMessage = nil
        XCTAssertTrue(model.canRetryTransfer(original))
        model.retryFailedTransfer(original.id)
        try await waitForInvocationCount(2, runner: runner)
        runner.finishNext()
        try await waitForMutationStateToClear(model)
    }

    func testRetryAdmissionWaitsForFTPMutationToClear() async throws {
        _ = NSApplication.shared
        let (model, runner, original, source, _, _, right) = try await retryableCopyFixture()
        let location = try RemoteLocation(scheme: .ftp, host: "retry.example.test")
        let session = RemoteSession(location: location)
        let backend = BlockingUploadFTPBackend()
        model.rightPanel.attachFTPReadOnly(
            service: FTPConnectionService(backend: backend), location: location,
            session: session, initialEntries: []
        )
        model.leftPanel.selection = [try FileEntry(url: source).id]
        model.copySelection()
        try await backend.waitUntilUploadStarted()

        XCTAssertEqual(model.mutationState?.progress.kind, .copy)
        XCTAssertFalse(model.canRetryTransfer(original))
        model.retryFailedTransfer(original.id)
        XCTAssertEqual(runner.invocations.count, 1)
        await backend.releaseUpload()
        try await waitForMutationStateToClear(model)

        model.errorMessage = nil
        XCTAssertTrue(model.canRetryTransfer(original))
        model.retryFailedTransfer(original.id)
        try await waitForInvocationCount(2, runner: runner)
        XCTAssertEqual(runner.invocations.last?.targetDirectory, right.standardizedFileURL)
        runner.finishNext()
        try await waitForMutationStateToClear(model)
    }
}
