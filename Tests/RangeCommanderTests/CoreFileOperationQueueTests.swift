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
    func testRunningCopyAllowsUnrelatedViewerQuickLookFolderFileAndRenameButRefusesTrash() async throws {
        let (model, runner, first, _, _, _) = try await queuedOperationFixture()
        defer { runner.finishNext(); runner.finishNext(); runner.finishNext() }
        let unrelated = first.deletingLastPathComponent().deletingLastPathComponent().appendingPathComponent("unrelated")
        try FileManager.default.createDirectory(at: unrelated, withIntermediateDirectories: false)
        let note = unrelated.appendingPathComponent("read.txt")
        try Data("read while copying".utf8).write(to: note)
        model.leftPanel.navigate(to: unrelated)
        try await waitForPanel(model.leftPanel)
        model.leftPanel.selection = [try FileEntry(url: note).id]

        XCTAssertTrue(model.isMutationBusy)
        XCTAssertTrue(model.handleQuickLookShortcut(in: .left))
        model.previewSelection()
        XCTAssertEqual(model.viewers.last?.entry.url, note)
        XCTAssertNotNil(model.viewers.last)
        model.viewers.removeAll()
        model.openNewFolderSheet()
        XCTAssertTrue(model.showNewFolderSheet)
        model.createNewFolder(named: "created-during-copy")
        XCTAssertTrue(FileManager.default.fileExists(atPath: unrelated.appendingPathComponent("created-during-copy").path))
        model.openNewFileSheet(in: model.leftPanel, panelID: .left)
        XCTAssertNil(model.createNewFile(named: "new.txt"))
        XCTAssertEqual(try Data(contentsOf: unrelated.appendingPathComponent("new.txt")), Data())

        let renamed = unrelated.appendingPathComponent("renamed.txt")
        try await model.applyRename([model.renameService.previewSingle(source: note, newName: renamed.lastPathComponent)])
        XCTAssertEqual(try Data(contentsOf: renamed), Data("read while copying".utf8))
        try await waitForPanel(model.leftPanel)
        model.leftPanel.load()
        try await waitForPanel(model.leftPanel)
        model.leftPanel.selection = [try FileEntry(url: renamed).id]
        // Since #177 the Trash is a tracked operation, so like Undo it waits for the running copy.
        model.requestTrash()
        XCTAssertFalse(model.showTrashConfirmation)
        XCTAssertEqual(model.errorMessage, FileMutationConflict(path: nil).localizedDescription)
        model.errorMessage = nil
        XCTAssertEqual(try Data(contentsOf: renamed), Data("read while copying".utf8))
        XCTAssertTrue(model.isMutationBusy)
        XCTAssertEqual(runner.maximumConcurrentOperations, 1)
        XCTAssertEqual(runner.invocations.count, 1)
        runner.finishNext()
        try await waitForInvocationCount(2, runner: runner)
        runner.finishNext()
        try await waitForInvocationCount(3, runner: runner)
        runner.finishNext()
        try await waitForMutationToFinish(model)
    }

    func testRunningCopyRefusesSourceDestinationAncestorsAndRenameTargetsWithMessage() async throws {
        let (model, runner, first, second, _, target) = try await queuedOperationFixture()
        defer { runner.finishNext(); runner.finishNext(); runner.finishNext() }
        for path in [first, first.deletingLastPathComponent(), second, target.appendingPathComponent("new-folder")] {
            XCTAssertThrowsError(try model.validateMutationPaths([path])) { error in
                XCTAssertNotNil((error as? FileMutationConflict)?.path)
            }
        }
        model.leftPanel.selection = [try FileEntry(url: first).id]
        model.requestTrash()
        XCTAssertFalse(model.showTrashConfirmation)
        XCTAssertTrue(model.errorMessage?.contains(first.path) == true)
        model.errorMessage = nil
        model.leftPanel.navigate(to: target)
        try await waitForPanel(model.leftPanel)
        XCTAssertTrue(model.createNewFolder(named: "blocked")?.contains(target.path) == true)
        XCTAssertFalse(FileManager.default.fileExists(atPath: target.appendingPathComponent("blocked").path))

        let sibling = first.deletingLastPathComponent().appendingPathComponent("sibling.txt")
        try Data("keep sibling".utf8).write(to: sibling)
        let plan = RenamePlanItem(original: sibling, candidate: second, status: .ready)
        do { try await model.applyRename([plan]); XCTFail("Expected a conflict") } catch {}
        XCTAssertEqual(try Data(contentsOf: sibling), Data("keep sibling".utf8))
        XCTAssertEqual(try Data(contentsOf: second), Data("second.txt".utf8))
        model.cancelMutation()
        XCTAssertThrowsError(try model.validateMutationPaths([first]))
        try await waitForQueuePause(model)
        model.discardFileOperationQueue()
        XCTAssertNoThrow(try model.validateMutationPaths([first, target]))
    }

    func testUnrelatedPermanentDeletionCompletesWhileCopyKeepsItsReservation() async throws {
        let (model, runner, first, _, _, _) = try await queuedOperationFixture()
        defer { runner.finishNext(); runner.finishNext(); runner.finishNext() }
        let unrelated = first.deletingLastPathComponent().appendingPathComponent("delete-me.txt")
        try Data("owned disposable file".utf8).write(to: unrelated)
        model.leftPanel.load()
        try await waitForPanel(model.leftPanel)
        model.leftPanel.selection = [try FileEntry(url: unrelated).id]
        model.requestPermanentDelete()
        for _ in 0..<100 where model.isPreparingPermanentDelete { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.showPermanentDeleteConfirmation)
        model.confirmPermanentDelete()
        for _ in 0..<100 where FileManager.default.fileExists(atPath: unrelated.path) { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(FileManager.default.fileExists(atPath: unrelated.path))
        XCTAssertTrue(model.isMutationBusy)
        XCTAssertThrowsError(try model.validateMutationPaths([first]))
        runner.finishNext()
        try await waitForInvocationCount(2, runner: runner)
        runner.finishNext()
        try await waitForInvocationCount(3, runner: runner)
        runner.finishNext()
        try await waitForMutationToFinish(model)
    }

    func testQueueResumesWhenUnrelatedPermanentDeleteConfirmationIsCancelled() async throws {
        let (model, runner, first, _, _, _) = try await queuedOperationFixture()
        defer { runner.finishNext(); runner.finishNext(); runner.finishNext() }
        let disposable = first.deletingLastPathComponent().appendingPathComponent("confirmation.txt")
        try Data("keep".utf8).write(to: disposable)
        model.leftPanel.load()
        try await waitForPanel(model.leftPanel)
        model.leftPanel.selection = [try FileEntry(url: disposable).id]
        model.requestPermanentDelete()
        for _ in 0..<100 where model.isPreparingPermanentDelete { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.showPermanentDeleteConfirmation)
        runner.finishNext()
        try await waitForMutationStateToClear(model)
        XCTAssertEqual(runner.invocations.count, 1)
        XCTAssertEqual(model.queuedFileOperations.count, 2)
        model.cancelPermanentDeleteConfirmation()
        try await waitForInvocationCount(2, runner: runner)
        XCTAssertEqual(try Data(contentsOf: disposable), Data("keep".utf8))
        runner.finishNext()
        try await waitForInvocationCount(3, runner: runner)
        runner.finishNext()
        try await waitForMutationToFinish(model)
        XCTAssertEqual(runner.maximumConcurrentOperations, 1)
    }

    func testCancelledFTPDownloadKeepsDestinationReservedUntilBackendCleanup() async throws {
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults())
        let destination = try temporaryDirectory()
        model.rightPanel.navigate(to: destination)
        try await waitForPanel(model.rightPanel)
        let location = try RemoteLocation(scheme: .ftp, host: "reserved.example.test")
        let backend = BlockingDownloadFTPBackend()
        model.leftPanel.attachFTPReadOnly(
            service: FTPConnectionService(backend: backend), location: location,
            session: RemoteSession(location: location),
            initialEntries: [RemoteEntry(name: "payload.bin", isDirectory: false, size: 1, modified: nil)]
        )
        model.leftPanel.selection = [try XCTUnwrap(model.leftPanel.entries.first).id]
        model.copySelection()
        try await backend.waitUntilStarted()
        model.cancelMutation()
        XCTAssertEqual(model.mutationState?.isCancelling, true)
        XCTAssertThrowsError(try model.validateMutationPaths([destination.appendingPathComponent("new-folder")]))
        let unrelated = try temporaryDirectory()
        XCTAssertNoThrow(try model.validateMutationPaths([unrelated.appendingPathComponent("new-folder")]))
        await backend.releaseDownload()
        for _ in 0..<100 where model.mutationState != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.mutationState)
        XCTAssertNoThrow(try model.validateMutationPaths([destination]))
    }

    func testArchiveCopyOutAdmissionRespectsPendingPermanentDeleteReservation() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("confirmed.txt")
        try Data("keep until confirmed".utf8).write(to: source)
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults())
        model.leftPanel.navigate(to: root)
        try await waitForPanel(model.leftPanel)
        model.leftPanel.selection = [try FileEntry(url: source).id]
        model.requestPermanentDelete()
        for _ in 0..<100 where model.isPreparingPermanentDelete { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertTrue(model.showPermanentDeleteConfirmation)
        XCTAssertFalse(model.isMutationBusy) // The asynchronous preparation has finished.
        XCTAssertEqual(model.archiveExtractionUnavailableReason, L10n.string("archive.copy.unavailable.busy"))
        model.cancelPermanentDeleteConfirmation()
        XCTAssertEqual(try Data(contentsOf: source), Data("keep until confirmed".utf8))
    }

    func testCopyMutationBlocksArchiveStart() async throws {
        let root = try temporaryDirectory()
        let target = root.appendingPathComponent("target", isDirectory: true)
        let source = root.appendingPathComponent("note.txt")
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        FileManager.default.createFile(atPath: source.path, contents: Data("hello".utf8))

        let archiveService = BlockingArchiveService()
        let model = AppModel(previewService: InertPreviewService(), archiveService: archiveService,
                             userDefaults: isolatedSessionDefaults())
        model.leftPanel.navigate(to: root)
        model.rightPanel.navigate(to: target)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.leftPanel.selection = [try FileEntry(url: source).id]

        model.copySelection()
        XCTAssertEqual(model.mutationState?.progress.kind, .copy)

        model.startCreateArchive(
            sources: [source],
            format: .zip,
            destination: root.appendingPathComponent("blocked.zip")
        )

        XCTAssertEqual(model.mutationState?.progress.kind, .copy)
        XCTAssertFalse(archiveService.hasStarted)
        try await waitForMutationToFinish(model)
        XCTAssertTrue(FileManager.default.fileExists(atPath: target.appendingPathComponent("note.txt").path))
    }

    func testDirectoryCopyStartsIndeterminateAndPublishesTotalWithWorkerProgress() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        let bundle = left.appendingPathComponent("bundle", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: bundle, withIntermediateDirectories: false)
        let nested = bundle.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: false)
        let large = nested.appendingPathComponent("large.bin")
        let contents = Data(repeating: 0xA7, count: 32 * 1_024 * 1_024)
        try contents.write(to: large)

        let runner = BlockingSafeFileOperationRunner(
            operations: SafeFileOperations(history: OperationHistory()),
            holdAfterFirstCompletion: true
        )
        defer {
            runner.release()
            runner.releaseAfterCompletion()
        }
        let model = AppModel(
            previewService: InertPreviewService(),
            userDefaults: isolatedSessionDefaults(),
            fileOperationRunner: runner
        )
        model.leftPanel.navigate(to: left)
        model.rightPanel.navigate(to: right)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.leftPanel.selection = [try FileEntry(url: bundle).id]

        model.copySelection()
        try await waitForRunnerBlockedBounded(runner, model: model)
        XCTAssertEqual(model.mutationState?.progress.kind, .copy)
        XCTAssertNil(model.mutationState?.progress.total)
        XCTAssertNil(model.mutationState?.progress.fraction)

        runner.release()
        let progress = try await waitForDeterminateCopyProgress(model, runner: runner)
        XCTAssertEqual(progress.total, 1)
        XCTAssertEqual(progress.totalBytes, Int64(contents.count))
        XCTAssertGreaterThan(progress.completedBytes ?? 0, 0)
        XCTAssertGreaterThan(progress.fraction ?? 0, 0)
        try await waitForRunnerCompletionBlockedBounded(runner, model: model)

        runner.releaseAfterCompletion()
        try await waitForMutationToFinishBounded(model, runner: runner)
        let copied = right.appendingPathComponent("bundle/nested/large.bin")
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: large)),
                       SHA256.hash(data: try Data(contentsOf: copied)))
    }

    func testBlockingRunnerReleaseBeforeGateInstallationIsRemembered() async throws {
        let root = try temporaryDirectory()
        let sourceDirectory = root.appendingPathComponent("source", isDirectory: true)
        let targetDirectory = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: false)
        let source = sourceDirectory.appendingPathComponent("note.txt")
        try Data("gate pre-released".utf8).write(to: source)
        let runner = BlockingSafeFileOperationRunner(operations: SafeFileOperations(history: OperationHistory()))
        defer { runner.release(); runner.releaseAfterCompletion() }

        runner.release()
        try await runner.copyAsync([source], to: targetDirectory, progress: { _ in })

        XCTAssertFalse(runner.isBlocked)
        XCTAssertEqual(try Data(contentsOf: targetDirectory.appendingPathComponent(source.lastPathComponent)),
                       Data("gate pre-released".utf8))
    }

    func testBlockingRunnerReleaseAfterGateInstallationUnblocksCopy() async throws {
        let root = try temporaryDirectory()
        let sourceDirectory = root.appendingPathComponent("source", isDirectory: true)
        let targetDirectory = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: false)
        let source = sourceDirectory.appendingPathComponent("note.txt")
        try Data("gate released after wait".utf8).write(to: source)
        let runner = BlockingSafeFileOperationRunner(operations: SafeFileOperations(history: OperationHistory()))
        defer { runner.release(); runner.releaseAfterCompletion() }
        let copyTask = Task { try await runner.copyAsync([source], to: targetDirectory, progress: { _ in }) }

        try await waitForRunnerBlockedBounded(runner)
        runner.release()
        try await copyTask.value

        XCTAssertFalse(runner.isBlocked)
        XCTAssertEqual(try Data(contentsOf: targetDirectory.appendingPathComponent(source.lastPathComponent)),
                       Data("gate released after wait".utf8))
    }

    func testContinuationGateTimeoutCanBeReleasedWithoutResumingTwice() async {
        let gate = TestContinuationGate()

        let timedOut = await gate.wait(timeoutNanoseconds: 20_000_000)
        XCTAssertFalse(timedOut)
        XCTAssertFalse(gate.isReleased)
        XCTAssertFalse(gate.isWaiting)

        gate.release()
        gate.release()
        let releasedWait = await gate.wait(timeoutNanoseconds: 20_000_000)
        XCTAssertTrue(releasedWait)
    }

    func testArchiveMutationBlocksCopyAndCancelWaitsForServiceCleanup() async throws {
        let root = try temporaryDirectory()
        let source = root.appendingPathComponent("note.txt")
        FileManager.default.createFile(atPath: source.path, contents: Data("hello".utf8))

        let archiveService = BlockingArchiveService()
        let model = AppModel(previewService: InertPreviewService(), archiveService: archiveService,
                             userDefaults: isolatedSessionDefaults())
        model.startCreateArchive(
            sources: [source],
            format: .zip,
            destination: root.appendingPathComponent("note.zip")
        )
        try await waitUntilStarted(archiveService)
        XCTAssertTrue(model.isMutationBusy)

        model.copySelection()
        XCTAssertEqual(model.mutationState?.progress.kind, .archiveCreate)

        model.cancelMutation()
        XCTAssertTrue(model.isMutationBusy)
        XCTAssertTrue(model.mutationState?.isCancelling == true)

        archiveService.release()
        try await waitForMutationToFinish(model)
        XCTAssertFalse(model.isMutationBusy)
        XCTAssertNil(model.errorMessage)
    }

    func testQueuedFileOperationsAreFIFOImmutableAndUseOneRunner() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        let laterTarget = root.appendingPathComponent("later", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: laterTarget, withIntermediateDirectories: false)
        let first = left.appendingPathComponent("first.txt")
        let queuedCopy = left.appendingPathComponent("queued-copy.txt")
        let queuedMove = right.appendingPathComponent("queued-move.txt")
        for source in [first, queuedCopy, queuedMove] {
            FileManager.default.createFile(atPath: source.path, contents: Data(source.lastPathComponent.utf8))
        }

        let runner = ControlledFileOperationRunner()
        let model = AppModel(
            previewService: InertPreviewService(),
            userDefaults: isolatedSessionDefaults(),
            fileOperationRunner: runner
        )
        model.leftPanel.navigate(to: left)
        model.rightPanel.navigate(to: right)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.leftPanel.selection = [try FileEntry(url: first).id]
        model.copySelection()
        try await waitForInvocationCount(1, runner: runner)

        model.leftPanel.selection = [try FileEntry(url: queuedCopy).id]
        model.copySelection()
        XCTAssertEqual(model.queuedFileOperations.count, 1)
        XCTAssertEqual(model.queuedFileOperations[0].sources, [queuedCopy.standardizedFileURL])
        XCTAssertEqual(model.queuedFileOperations[0].targetDirectory, right.standardizedFileURL)

        model.activate(.right)
        model.leftPanel.navigate(to: laterTarget)
        try await waitForPanel(model.leftPanel)
        model.rightPanel.selection = [try FileEntry(url: queuedMove).id]
        model.moveSelection()
        XCTAssertEqual(model.queuedFileOperations.map(\.kind), [.copy, .move])

        runner.finishNext()
        try await waitForInvocationCount(2, runner: runner)
        XCTAssertEqual(runner.invocations[1].sources, [queuedCopy.standardizedFileURL])
        XCTAssertEqual(runner.invocations[1].targetDirectory, right.standardizedFileURL)
        XCTAssertEqual(runner.maximumConcurrentOperations, 1)

        runner.finishNext()
        try await waitForInvocationCount(3, runner: runner)
        XCTAssertEqual(runner.invocations[2].kind, .move)
        XCTAssertEqual(runner.invocations[2].sources, [queuedMove.standardizedFileURL])
        XCTAssertEqual(runner.invocations[2].targetDirectory, laterTarget.standardizedFileURL)
        XCTAssertEqual(runner.maximumConcurrentOperations, 1)
        runner.finishNext()
        try await waitForMutationToFinish(model)
        XCTAssertTrue(model.queuedFileOperations.isEmpty)
    }

    func testReorderingWaitingOperationsChangesExecutionOrderAndRespectsQueueBounds() async throws {
        let (model, runner, first, second, third, targetDirectory) = try await queuedOperationFixture()
        let secondID = try XCTUnwrap(model.queuedFileOperations.first?.id)
        let thirdID = try XCTUnwrap(model.queuedFileOperations.last?.id)

        XCTAssertFalse(model.moveQueuedFileOperation(id: UUID(), to: 0))
        XCTAssertFalse(model.moveQueuedFileOperation(id: secondID, to: -1))
        XCTAssertFalse(model.moveQueuedFileOperation(id: thirdID, to: model.queuedFileOperations.count))
        XCTAssertEqual(model.queuedFileOperations.map(\.id), [secondID, thirdID])
        XCTAssertTrue(model.moveQueuedFileOperation(id: thirdID, to: 0))
        XCTAssertEqual(model.queuedFileOperations.map(\.id), [thirdID, secondID])

        runner.finishNext()
        try await waitForInvocationCount(2, runner: runner)
        XCTAssertEqual(runner.invocations[0].sources, [first.standardizedFileURL])
        XCTAssertEqual(runner.invocations[1].kind, .move)
        XCTAssertEqual(runner.invocations[1].sources, [third.standardizedFileURL])
        XCTAssertEqual(runner.invocations[1].targetDirectory, targetDirectory.standardizedFileURL)

        let completedID = try XCTUnwrap(model.completedTransfers.first?.id)
        XCTAssertFalse(model.moveQueuedFileOperation(id: completedID, to: 0))
        XCTAssertEqual(model.queuedFileOperations.map(\.id), [secondID])
        XCTAssertEqual(runner.maximumConcurrentOperations, 1)

        runner.finishNext()
        try await waitForInvocationCount(3, runner: runner)
        XCTAssertEqual(runner.invocations[2].kind, .copy)
        XCTAssertEqual(runner.invocations[2].sources, [second.standardizedFileURL])
        XCTAssertEqual(runner.invocations[0].kind, .copy)
        XCTAssertEqual(runner.invocations[0].sources, [first.standardizedFileURL])
        XCTAssertEqual(runner.invocations[1].kind, .move)
        XCTAssertEqual(runner.invocations[1].sources, [third.standardizedFileURL])
        runner.finishNext()
        var didBecomeIdle = false
        for _ in 0..<500 {
            if !model.isMutationBusy {
                didBecomeIdle = true
                break
            }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertTrue(
            didBecomeIdle,
            "Queue did not become idle after finishing first → third → second; invocations: \(runner.invocations), queued IDs: \(model.queuedFileOperations.map(\.id))"
        )
        XCTAssertTrue(model.queuedFileOperations.isEmpty)
        XCTAssertEqual(runner.maximumConcurrentOperations, 1)
    }

    func testCancellingIndividualQueuedOperationKeepsActiveTransferAndRemainingQueue() async throws {
        let (model, runner, first, second, third, targetDirectory) = try await queuedOperationFixture()
        let activeID = try XCTUnwrap(model.activeQueuedFileOperation?.id)
        let secondID = try XCTUnwrap(model.queuedFileOperations.first?.id)
        let thirdID = try XCTUnwrap(model.queuedFileOperations.last?.id)

        XCTAssertFalse(model.cancelQueuedFileOperation(id: UUID()))
        XCTAssertFalse(model.cancelQueuedFileOperation(id: activeID))
        XCTAssertTrue(model.cancelQueuedFileOperation(id: secondID))

        XCTAssertEqual(model.mutationState?.progress.kind, .copy)
        XCTAssertEqual(model.mutationState?.isCancelling, false)
        XCTAssertEqual(model.queuedFileOperations.map(\.id), [thirdID])
        XCTAssertNoThrow(try model.validateMutationPaths([second]))
        XCTAssertThrowsError(try model.validateMutationPaths([first]))
        XCTAssertThrowsError(try model.validateMutationPaths([third]))

        runner.finishNext()
        try await waitForInvocationCount(2, runner: runner)
        XCTAssertEqual(runner.invocations[0].sources, [first.standardizedFileURL])
        XCTAssertEqual(runner.invocations[1].kind, .move)
        XCTAssertEqual(runner.invocations[1].sources, [third.standardizedFileURL])
        XCTAssertEqual(runner.invocations[1].targetDirectory, targetDirectory.standardizedFileURL)

        runner.finishNext()
        try await waitForMutationToFinish(model)
        XCTAssertEqual(runner.invocations.count, 2)
        XCTAssertTrue(model.queuedFileOperations.isEmpty)
    }

    func testCancellingLastQueuedOperationWhilePausedClearsPausedState() async throws {
        let (model, runner, first, _, _, _) = try await queuedOperationFixture()
        let secondID = try XCTUnwrap(model.queuedFileOperations.first?.id)
        let thirdID = try XCTUnwrap(model.queuedFileOperations.last?.id)

        runner.finishNext(error: FileManagerError.sourceMissing(first))
        try await waitForQueuePause(model)
        XCTAssertTrue(model.isFileOperationQueuePaused)
        XCTAssertTrue(model.isMutationBusy)

        XCTAssertTrue(model.cancelQueuedFileOperation(id: secondID))
        XCTAssertTrue(model.isFileOperationQueuePaused)
        XCTAssertEqual(model.queuedFileOperations.map(\.id), [thirdID])

        XCTAssertTrue(model.cancelQueuedFileOperation(id: thirdID))
        XCTAssertTrue(model.queuedFileOperations.isEmpty)
        XCTAssertFalse(model.isFileOperationQueuePaused)
        XCTAssertFalse(model.isMutationBusy)
    }

    func testRunningAndQueuedFileOperationsKeepSnapshotsAfterSourceAndTargetTabsClose() async throws {
        let (model, runner, first, second, third, targetDirectory) = try await queuedOperationFixture()
        let sourceTab = model.activePanel(for: .left)
        let targetTab = model.activePanel(for: .right)

        XCTAssertEqual(runner.invocations.count, 1)
        XCTAssertEqual(runner.invocations[0].sources, [first.standardizedFileURL])
        XCTAssertEqual(runner.invocations[0].targetDirectory, targetDirectory.standardizedFileURL)
        XCTAssertEqual(model.queuedFileOperations.map(\.sources), [
            [second.standardizedFileURL], [third.standardizedFileURL]
        ])

        XCTAssertTrue(model.closeTab(sourceTab, in: .left))
        XCTAssertTrue(model.closeTab(targetTab, in: .right))
        XCTAssertEqual(model.queuedFileOperations.map(\.targetDirectory), [
            targetDirectory.standardizedFileURL, targetDirectory.standardizedFileURL
        ])
        XCTAssertTrue(model.isMutationBusy)

        runner.finishNext()
        try await waitForInvocationCount(2, runner: runner)
        XCTAssertEqual(runner.invocations[1].kind, .copy)
        XCTAssertEqual(runner.invocations[1].sources, [second.standardizedFileURL])
        XCTAssertEqual(runner.invocations[1].targetDirectory, targetDirectory.standardizedFileURL)

        runner.finishNext()
        try await waitForInvocationCount(3, runner: runner)
        XCTAssertEqual(runner.invocations[2].kind, .move)
        XCTAssertEqual(runner.invocations[2].sources, [third.standardizedFileURL])
        XCTAssertEqual(runner.invocations[2].targetDirectory, targetDirectory.standardizedFileURL)

        runner.finishNext()
        try await waitForMutationToFinish(model)
        XCTAssertEqual(runner.maximumConcurrentOperations, 1)
        XCTAssertTrue(model.queuedFileOperations.isEmpty)
    }

    func testQueuedFileOperationFailurePausesUntilContinueAndDiscardIsExplicit() async throws {
        let (model, runner, first, second, third, _) = try await queuedOperationFixture()
        XCTAssertEqual(model.mutationState?.progress.kind, .copy)
        XCTAssertEqual(runner.invocations.first?.sources, [first.standardizedFileURL])
        XCTAssertEqual(model.queuedFileOperations.count, 2)

        runner.finishNext(error: FileManagerError.sourceMissing(first))
        try await waitForQueuePause(model)
        XCTAssertEqual(model.queuedFileOperations.map(\.sources), [[second.standardizedFileURL], [third.standardizedFileURL]])
        XCTAssertEqual(runner.invocations.count, 1)

        model.continueFileOperationQueue()
        try await waitForInvocationCount(2, runner: runner)
        XCTAssertEqual(runner.invocations[1].sources, [second.standardizedFileURL])
        runner.finishNext()
        try await waitForInvocationCount(3, runner: runner)
        XCTAssertEqual(runner.invocations[2].sources, [third.standardizedFileURL])
        runner.finishNext()
        try await waitForMutationToFinish(model)

        let (discardModel, discardRunner, _, _, _, _) = try await queuedOperationFixture()
        discardRunner.finishNext(error: FileManagerError.sourceMissing(first))
        try await waitForQueuePause(discardModel)
        discardModel.discardFileOperationQueue()
        XCTAssertTrue(discardModel.queuedFileOperations.isEmpty)
        XCTAssertFalse(discardModel.isFileOperationQueuePaused)
        XCTAssertEqual(discardRunner.invocations.count, 1)
    }

    func testQueuedFileOperationCancellationPausesAndLeavesPendingRequests() async throws {
        let (model, runner, _, second, third, _) = try await queuedOperationFixture()
        model.cancelMutation()
        XCTAssertTrue(model.mutationState?.isCancelling == true)
        XCTAssertFalse(model.canEnqueueFileOperation)
        XCTAssertFalse(model.canAcceptFileOperationInput)
        model.copySelection()
        model.moveSelection()
        XCTAssertEqual(model.queuedFileOperations.count, 2)
        try await waitForQueuePause(model)

        XCTAssertTrue(model.mutationState == nil)
        XCTAssertEqual(model.queuedFileOperations.map(\.sources), [[second.standardizedFileURL], [third.standardizedFileURL]])
        XCTAssertEqual(runner.invocations.count, 1)
        model.discardFileOperationQueue()
        XCTAssertTrue(model.queuedFileOperations.isEmpty)
    }

    func testPausedQueueProtectsReservedPathsAndAllowsUnrelatedMutations() async throws {
        let (model, runner, first, _, _, _) = try await queuedOperationFixture()
        runner.finishNext(error: FileManagerError.sourceMissing(first))
        try await waitForQueuePause(model)
        XCTAssertTrue(model.isMutationBusy)
        XCTAssertFalse(model.canEnqueueFileOperation)
        XCTAssertFalse(model.canAcceptFileOperationInput)
        XCTAssertNil(model.mutationState)

        model.copySelection()
        model.moveSelection()
        model.requestTrash()
        model.openNewFolderSheet()
        model.startCreateArchive(
            sources: [first],
            format: .zip,
            destination: first.deletingLastPathComponent().appendingPathComponent("blocked.zip")
        )
        XCTAssertEqual(model.queuedFileOperations.count, 2)
        XCTAssertEqual(runner.invocations.count, 1)
        XCTAssertFalse(model.showTrashConfirmation)
        XCTAssertTrue(model.showNewFolderSheet)
        model.createNewFolder(named: "unrelated-folder")
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.deletingLastPathComponent().appendingPathComponent("unrelated-folder").path))
        XCTAssertThrowsError(try model.validateMutationPaths([model.queuedFileOperations[0].sources[0]]))
        XCTAssertNil(model.mutationState)

        model.discardFileOperationQueue()
        XCTAssertFalse(model.isMutationBusy)
        XCTAssertTrue(model.canAcceptFileOperationInput)
        model.copySelection()
        try await waitForInvocationCount(2, runner: runner)
        runner.finishNext()
        try await waitForMutationToFinish(model)
    }

    func testQueuedCollisionFailsWithoutOverwritingExistingDestination() async throws {
        let root = try temporaryDirectory()
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        try FileManager.default.createDirectory(at: left, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: right, withIntermediateDirectories: false)
        let first = left.appendingPathComponent("first.txt")
        let collidingSource = left.appendingPathComponent("collision.txt")
        let afterCollision = left.appendingPathComponent("after.txt")
        let existingDestination = right.appendingPathComponent("collision.txt")
        FileManager.default.createFile(atPath: first.path, contents: Data("first".utf8))
        FileManager.default.createFile(atPath: collidingSource.path, contents: Data("source".utf8))
        FileManager.default.createFile(atPath: afterCollision.path, contents: Data("after".utf8))
        FileManager.default.createFile(atPath: existingDestination.path, contents: Data("keep".utf8))

        let history = OperationHistory()
        let safeOperations = SafeFileOperations(history: history)
        let runner = BlockingSafeFileOperationRunner(operations: safeOperations)
        let model = AppModel(
            previewService: InertPreviewService(),
            userDefaults: isolatedSessionDefaults(),
            fileOperationRunner: runner
        )
        model.leftPanel.navigate(to: left)
        model.rightPanel.navigate(to: right)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.leftPanel.selection = [try FileEntry(url: first).id]
        model.copySelection()
        try await waitUntilRunnerBlocked(runner)
        model.leftPanel.selection = [try FileEntry(url: collidingSource).id]
        model.copySelection()
        model.leftPanel.selection = [try FileEntry(url: afterCollision).id]
        model.copySelection()
        runner.release()

        try await waitForQueuePause(model)
        XCTAssertEqual(String(data: try Data(contentsOf: existingDestination), encoding: .utf8), "keep")
        XCTAssertTrue(FileManager.default.fileExists(atPath: collidingSource.path))
        XCTAssertEqual(model.queuedFileOperations.map(\.sources), [[afterCollision.standardizedFileURL]])
        XCTAssertFalse(FileManager.default.fileExists(atPath: right.appendingPathComponent("after.txt").path))
        XCTAssertTrue(model.errorMessage?.contains("collision.txt") == true)

        model.continueFileOperationQueue()
        try await waitForMutationToFinish(model)
        XCTAssertTrue(FileManager.default.fileExists(atPath: right.appendingPathComponent("after.txt").path))
        XCTAssertEqual(String(data: try Data(contentsOf: existingDestination), encoding: .utf8), "keep")
    }

    func testExtractArchiveMutationStartsIndeterminateAndCompletesAfterCancel() async throws {
        let root = try temporaryDirectory()
        let archive = root.appendingPathComponent("note.zip")
        let destination = root.appendingPathComponent("out", isDirectory: true)
        FileManager.default.createFile(atPath: archive.path, contents: Data())

        let archiveService = BlockingArchiveService()
        let model = AppModel(previewService: InertPreviewService(), archiveService: archiveService,
                             userDefaults: isolatedSessionDefaults())
        model.startExtractArchive(archive: archive, destination: destination)
        try await waitUntilStarted(archiveService)

        XCTAssertEqual(model.mutationState?.progress.kind, .archiveExtract)
        XCTAssertNil(model.mutationState?.progress.total)
        model.cancelMutation()
        XCTAssertTrue(model.isMutationBusy)
        archiveService.release()
        try await waitForMutationToFinish(model)
        XCTAssertNil(model.errorMessage)
    }
}
