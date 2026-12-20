import AppKit
import CryptoKit
import Observation
import XCTest
@testable import RangeCommander

/// No test here quits the test process, opens a window or reaches the Trash: nothing is replaced,
/// and mirroring keeps replaced items in its own staging folder.
@MainActor
final class QuitProtectionTests: XCTestCase {
    private var promptCount = 0
    private var promptResponse = NSApplication.ModalResponse.cancel

    override func setUp() async throws {
        promptCount = 0
        promptResponse = .cancel
        AppModel.runPrompt = { [weak self] _ in
            self?.promptCount += 1
            return self?.promptResponse ?? .cancel
        }
        // The real dialog is never restored, because a late task of a failed test could open it.
        addTeardownBlock { @MainActor in AppModel.runPrompt = { _ in .cancel } }
    }

    // MARK: Cancelled changes, through the real engines

    func testArchiveCreationIsRolledBack() async throws {
        let f = try fixture()
        let hold = makeHold()
        let archive = f.target.appendingPathComponent("new.zip")
        let model = try makeModel(archives: SystemArchiveService(moveItem: { source, target in
            try FileManager.default.moveItem(at: source, to: target)
            if target.lastPathComponent == archive.lastPathComponent { hold.enter() }
        }))
        model.startCreateArchive(sources: [f.file], format: .zip, destination: archive)
        try await quit(model, during: hold) {
            XCTAssertTrue(FileManager.default.fileExists(atPath: archive.path), "The archive is published, but not finished")
        }
        XCTAssertEqual(try contents(f.target), f.targetContents)
        XCTAssertEqual(try contents(f.source), f.sourceContents)
    }

    func testArchiveExtractionIsRolledBack() async throws {
        let f = try fixture()
        let other = f.source.appendingPathComponent("other.txt")
        try Data("other".utf8).write(to: other)
        let archive = f.root.appendingPathComponent("archive.zip")
        _ = try await SystemArchiveService().createArchive([f.file, other], format: .zip, destination: archive)
        let hold = makeHold()
        let model = try makeModel(archives: SystemArchiveService(moveItem: { source, target in
            try FileManager.default.moveItem(at: source, to: target)
            if target.deletingLastPathComponent().lastPathComponent == f.target.lastPathComponent { hold.enter() }
        }))
        model.startExtractArchive(archive: archive, destination: f.target)
        try await quit(model, during: hold) {
            let visible = try self.contents(f.target).keys.filter { !$0.hasPrefix(".") }.sorted()
            XCTAssertEqual(visible, ["archive", "archive/file.txt", "archive/other.txt", "keep.txt"],
                           "The archive's own folder (#196) is extracted next to the existing file")
        }
        XCTAssertEqual(try contents(f.target), f.targetContents)
    }

    func testCopyToSMBLeavesNoIncompleteFile() async throws {
        let f = try fixture()
        let large = try largeFile(in: f.source)
        let output = f.target.appendingPathComponent(large.lastPathComponent)
        let digest = SHA256.hash(data: try Data(contentsOf: large))
        let hold = makeHold()
        let model = try makeModel(runner: EngineRunner(hold: hold))
        try startCopy(of: large, to: f.target, in: model)
        XCTAssertNil(model.localTransferControl, "A copy to SMB cannot be paused")
        try await quit(model, during: hold) {
            let size = try XCTUnwrap(try FileManager.default.attributesOfItem(atPath: output.path)[.size] as? Int)
            XCTAssertTrue((1..<self.largeSize).contains(size), "The file with the final name must be incomplete now")
        }
        XCTAssertEqual(try contents(f.target), f.targetContents)
        XCTAssertEqual(SHA256.hash(data: try Data(contentsOf: large)), digest)
        XCTAssertEqual(model.completedTransfers.map(\.outcome), [.cancelled])
    }

    func testMirroringIsRolledBack() async throws {
        let f = try fixture()
        for (folder, name, text) in [(f.source, "changed.txt", "new"), (f.source, "added.txt", "added"),
                                     (f.target, "changed.txt", "old")] {
            try Data(text.utf8).write(to: folder.appendingPathComponent(name))
        }
        let before = try contents(f.target)
        let sourceBefore = try contents(f.source)
        let hold = makeHold()
        let store = try FolderMirrorJournalStore(directory: f.root.appendingPathComponent("journals"))
        let model = try makeModel(runner: EngineRunner(hold: hold, journals: store))
        model.startFileOperation(QueuedFileOperation(copyBatchPlan: try await mirrorPlan(f)))
        try await quit(model, during: hold) {
            XCTAssertNotEqual(try self.contents(f.target), before, "Mirroring must have published something")
        }
        XCTAssertEqual(try contents(f.target), before)
        XCTAssertEqual(try contents(f.source), sourceBefore)
        XCTAssertEqual(try store.active(), [])
        XCTAssertFalse(try FileManager.default.contentsOfDirectory(atPath: f.root.path)
            .contains { $0.hasPrefix(".range-commander-mirror-") })
    }

    func testPausedLocalCopyIsRolledBackAndTheQueueDoesNotStart() async throws {
        let f = try fixture()
        let model = try makeModel()
        try startCopy(of: try largeFile(in: f.source), to: f.target, in: model)
        model.toggleTransferPause()
        try await awaitState(of: model, description: "pause") { model.mutationState?.transferPause == .paused }
        model.queuedFileOperations = [try request(f.file, f.target, model)]
        let quit = Quit(model)
        try require(quit.delegate.shouldTerminate() == .terminateLater, "The app must wait for the paused copy")
        await fulfillment(of: [quit.replied], timeout: 10)
        XCTAssertEqual(quit.replies, [true])
        XCTAssertEqual(try contents(f.target), f.targetContents)
    }

    func testUploadIsNotPublishedAfterQuit() async throws {
        let f = try fixture()
        let hold = makeHold()
        let service = HeldUploadService(hold: hold)
        let model = try makeModel()
        model.startFileOperation(QueuedFileOperation(
            kind: .copy, sources: [f.file], targetDirectory: URL(fileURLWithPath: "/remote"),
            remoteCopy: RemoteCopyRequest(
                service: service, uploading: true, paths: [f.file], target: URL(fileURLWithPath: "/remote"),
                location: try RemoteLocation(scheme: .ftp, host: "upload.example.test"),
                localIdentities: [try FileObjectIdentity.capture(at: f.file)], sourceTabID: UUID(), destinationTabID: UUID()
            )))
        try await quit(model, during: hold)
        XCTAssertEqual(service.renames, 0, "The upload must keep its private name")
    }

    // MARK: Changes that must finish

    func testUndoFinishesAndDoesNotStartTheQueue() async throws {
        let f = try fixture()
        let hold = makeHold()
        let runner = HeldRunner()
        let model = try makeModel(runner: runner)
        let second = f.source.appendingPathComponent("second.txt")
        try Data("second".utf8).write(to: second)
        let files = [f.file, second]
        model.history.record("test", paths: files, total: 2) { progress in
            for file in files {
                try progress.apply(file) {
                    try FileManager.default.removeItem(at: file)
                    hold.enter()
                }
            }
        }
        model.undo()
        model.queuedFileOperations = [try request(f.keep, f.source, model)]
        try await quit(model, during: hold)
        XCTAssertEqual(try contents(f.source), [:], "Undo cannot be continued after the app quits, so it must finish")
        XCTAssertEqual(model.completedTransfers.map(\.outcome), [.completed])
        await settle()
        XCTAssertEqual(runner.started.count, 0)
        XCTAssertEqual(model.queuedFileOperations.count, 1)
    }

    func testTrashIsRolledBack() async throws {
        let f = try fixture()
        let hold = makeHold()
        let second = f.source.appendingPathComponent("second.txt")
        try Data("second".utf8).write(to: second)
        let before = try contents(f.source)
        // The test's own Trash, never the real one.
        let isolated = isolatedTrashCalls()
        var calls = isolated
        calls.trash = { item in
            let trashed = try isolated.trash(item)
            hold.enter()
            return trashed
        }
        let model = try makeModel(calls: calls)
        model.startTrash([f.file, second])
        try await quit(model, during: hold) {
            XCTAssertFalse(FileManager.default.fileExists(atPath: f.file.path), "The first item is in the Trash")
        }
        XCTAssertEqual(try contents(f.source), before, "Like a cancelled move, the Trash returns its items")
        XCTAssertFalse(model.history.canUndo)
        XCTAssertEqual(model.completedTransfers.map(\.outcome), [.cancelled])
    }

    func testPermanentDeletionFinishesAndNothingCanStartLater() async throws {
        let f = try fixture()
        let hold = makeHold()
        let runner = HeldRunner()
        let model = try makeModel(runner: runner)
        try await confirmPermanentDeletion(of: f.file, in: model) { targets, root, identity, _ in
            hold.enter()
            try PermanentFileDeletion.remove(targets, from: root, expectedRootIdentity: identity)
        }
        let queued = try request(f.keep, f.source, model)
        model.queuedFileOperations = [queued]
        try await quit(model, during: hold)
        XCTAssertEqual(try contents(f.source), [:])
        XCTAssertEqual(try contents(f.target), f.targetContents)
        await settle()
        XCTAssertEqual(runner.started.count, 0, "The queue must not start when the deletion ends")

        // Nothing is running any more, but the user has already chosen to quit.
        var undone = false
        model.history.record("test") { undone = true }
        model.undo()
        model.startFileOperation(queued)
        model.isFileOperationQueuePaused = true
        model.continueFileOperationQueue()
        model.isFileOperationQueuePaused = false
        let intent = try XCTUnwrap(queued.localCopyRetryIntent)
        model.recordCompletedTransfer(title: "", detail: "", outcome: .failed, retryIntent: intent, failureDisposition: .clean)
        model.queuedFileOperations = []
        model.retryFailedTransfer(try XCTUnwrap(model.completedTransfers.last).id)
        model.startCreateArchive(sources: [f.keep], format: .zip, destination: f.target.appendingPathComponent("late.zip"))
        XCTAssertNil(model.makePermissionEditor(urls: [f.keep]))
        XCTAssertThrowsError(try model.validateMutationPaths([f.root.appendingPathComponent("late")]))
        XCTAssertFalse(model.canAcceptFileOperationInput)
        model.presentError("late")
        XCTAssertNil(model.errorMessage)
        await settle()
        XCTAssertEqual(runner.started.count, 0)
        XCTAssertFalse(undone)
        XCTAssertNil(model.mutationState)
        XCTAssertEqual(try contents(f.target), f.targetContents)
    }

    func testOtherChangesAreAwaited() async throws {
        let f = try fixture()
        do {
            let hold = makeHold()
            let model = try makeModel()
            model.mirrorRecoveryRollbackRunner = { _ in hold.enter() }
            model.mirrorRecoveryJournal = try journal(f)
            model.rollbackMirrorRecovery()
            try await quit(model, during: hold)
        }
        do {
            let model = try makeModel()
            try await select(f.file, in: model)
            model.editFinderTags(in: model.active, color: .red, adding: true)
            try await quitImmediately(model)
            XCTAssertEqual(try FinderTagService().read(at: f.file).map(\.color), [FinderTagColor.red.rawValue])
        }
        do {
            let model = try makeModel()
            let editor = try XCTUnwrap(model.makePermissionEditor(urls: [f.file]))
            await editor.load()
            editor.setOctal("600")
            editor.apply()
            try await quitImmediately(model)
            XCTAssertFalse(editor.running)
            XCTAssertNil(editor.operation)
        }
    }

    func testRemoteFolderIsFinishedButRemoteDeletionIsCancelledWithoutAsking() async throws {
        for deletes in [false, true] {
            let hold = makeHold()
            let backend = HeldFTPBackend(hold: hold, holdsListing: deletes)
            let model = try makeModel()
            let location = try RemoteLocation(scheme: .ftp, host: "change.example.test")
            model.leftPanel.attachFTPReadOnly(service: FTPConnectionService(backend: backend), location: location,
                session: RemoteSession(location: location), initialEntries: [HeldFTPBackend.entry])
            promptResponse = .alertFirstButtonReturn
            if deletes {
                model.leftPanel.selection = [try XCTUnwrap(model.leftPanel.entries.first).id]
                model.requestRemoteDelete()
            } else {
                model.createFTPDirectory(named: "folder")
            }
            try await quit(model, during: hold)
            XCTAssertEqual(backend.changes, deletes ? [] : ["created folder"])
            XCTAssertEqual(promptCount, 0, "No question may appear after the user chose to quit")
        }
    }

    // MARK: The decision

    func testNothingRunningQuitsWithoutDialog() throws {
        let quit = Quit(try makeModel())
        XCTAssertEqual(quit.delegate.shouldTerminate(), .terminateNow)
        quit.hasModalWindow = true
        XCTAssertEqual(quit.delegate.shouldTerminate(), .terminateNow)
        quit.delegate.model = nil
        XCTAssertEqual(quit.delegate.shouldTerminate(), .terminateNow)
        XCTAssertEqual(quit.askCount, 0)
        XCTAssertEqual(quit.replies, [])
    }

    func testWaitingQueueNeedsConfirmation() async throws {
        let f = try fixture()
        let runner = HeldRunner()
        let model = try makeModel(runner: runner)
        addTeardownBlock { @MainActor in runner.finishAll() }
        model.queuedFileOperations = [try request(f.file, f.target, model), try request(f.keep, f.source, model)]
        model.isFileOperationQueuePaused = true
        let quit = Quit(model)
        quit.answer = { .keepWorking }
        XCTAssertEqual(quit.delegate.shouldTerminate(), .terminateCancel)
        XCTAssertEqual(quit.askCount, 1)
        XCTAssertEqual(quit.showMainWindowCount, 1)
        XCTAssertEqual(model.queuedFileOperations.count, 2)
        XCTAssertTrue(model.isFileOperationQueuePaused)

        model.continueFileOperationQueue()
        try await awaitState(of: runner, description: "first queued copy") { runner.started.count == 1 }
        runner.finish()
        try await awaitState(of: runner, description: "second queued copy") { runner.started.count == 2 }
        runner.finish()
        try await awaitState(of: model, description: "end of the queue") { model.mutationState == nil }

        model.queuedFileOperations = [try request(f.file, f.target, model)]
        model.isFileOperationQueuePaused = true
        quit.answer = { .quit(mainQueueRuns: true) }
        XCTAssertEqual(quit.delegate.shouldTerminate(), .terminateNow, "There is nothing to wait for")
        model.continueFileOperationQueue()
        await settle()
        XCTAssertEqual(runner.started.count, 2)
        XCTAssertEqual(quit.replies, [])
    }

    func testKeepWorkingChangesNothing() async throws {
        let f = try fixture()
        let (model, runner) = try await heldCopy(f, queued: 1)
        let quit = Quit(model)
        quit.answer = { .keepWorking }
        XCTAssertEqual(quit.delegate.shouldTerminate(), .terminateCancel)
        XCTAssertEqual(quit.askCount, 1)
        XCTAssertEqual(model.mutationState?.isCancelling, false)
        XCTAssertTrue(model.canEnqueueFileOperation)
        runner.finish()
        try await awaitState(of: runner, description: "queued copy") { runner.started.count == 2 }
        XCTAssertEqual(runner.wasCancelled, [false])
        XCTAssertEqual(model.completedTransfers.map(\.outcome), [.completed])
        XCTAssertEqual(quit.replies, [])
    }

    func testRepeatedQuitAsksCancelsAndRepliesOnlyOnce() async throws {
        let f = try fixture()
        let (model, runner) = try await heldCopy(f, queued: 1)
        let quit = Quit(model)
        quit.answer = {
            XCTAssertEqual(quit.delegate.shouldTerminate(), .terminateCancel, "The dialog is already open")
            return .quit(mainQueueRuns: true)
        }
        try require(quit.delegate.shouldTerminate() == .terminateLater, "The app must wait for the copy")
        XCTAssertEqual(quit.delegate.shouldTerminate(), .terminateCancel, "The first request is still waiting")
        await settle()
        XCTAssertEqual(quit.delegate.shouldTerminate(), .terminateCancel)
        XCTAssertEqual(quit.replies, [])
        runner.finish(CancellationError())
        await fulfillment(of: [quit.replied], timeout: 10)
        await settle()
        XCTAssertEqual(quit.replies, [true])
        XCTAssertEqual(quit.askCount, 1)
        XCTAssertEqual(runner.wasCancelled, [true])
        XCTAssertEqual(runner.started.count, 1)
        XCTAssertEqual(quit.delegate.shouldTerminate(), .terminateNow, "The app may quit now")
    }

    func testCurrentStateDecidesAfterTheDialog() async throws {
        let f = try fixture()
        for queued in [0, 1] {
            let (model, runner) = try await heldCopy(f, queued: queued)
            let quit = Quit(model)
            quit.answer = {
                // The copy ends while the dialog is open. A queued copy starts as usual.
                if let id = model.mutationState?.id { model.completeMutation(id: id) }
                return .quit(mainQueueRuns: true)
            }
            let decision = quit.delegate.shouldTerminate()
            try require(decision == (queued == 0 ? .terminateNow : .terminateLater), "Unexpected decision \(decision.rawValue)")
            guard queued == 1 else {
                XCTAssertEqual(quit.replies, [])
                continue
            }
            XCTAssertEqual(model.mutationState?.isCancelling, true)
            try await awaitState(of: runner, description: "queued copy") { runner.started.count == 2 }
            XCTAssertEqual(quit.replies, [])
            runner.finishAll()
            await fulfillment(of: [quit.replied], timeout: 10)
            XCTAssertEqual(quit.replies, [true])
        }
    }

    func testModalWindowRefusesQuitAndCancelsNothing() async throws {
        let f = try fixture()
        let (model, runner) = try await heldCopy(f, queued: 0)
        let quit = Quit(model)
        quit.hasModalWindow = true
        XCTAssertEqual(quit.delegate.shouldTerminate(), .terminateCancel,
                       "The modal window may block the main actor, so a later reply would never come")
        XCTAssertEqual(quit.askCount, 0)
        XCTAssertEqual(model.mutationState?.isCancelling, false)
        quit.hasModalWindow = false
        quit.answer = { .keepWorking }
        XCTAssertEqual(quit.delegate.shouldTerminate(), .terminateCancel)
        XCTAssertEqual(quit.askCount, 1)
        runner.finish()
        try await awaitState(of: model, description: "end of the copy") { model.mutationState == nil }
        XCTAssertEqual(runner.wasCancelled, [false])
    }

    func testBlockedMainQueueNeverWaitsForAReply() async throws {
        let f = try fixture()
        for error in [CancellationError() as Error, FileManagerError.rollbackFailed(f.file)] {
            let (model, runner) = try await heldCopy(f, queued: 1)
            let quit = Quit(model)
            quit.answer = { .quit(mainQueueRuns: false) }
            try require(quit.delegate.shouldTerminate() == .terminateCancel, "A later reply would never come")
            XCTAssertEqual(quit.askCount, 1)
            XCTAssertEqual(model.mutationState?.isCancelling, true)
            XCTAssertEqual(quit.delegate.shouldTerminate(), .terminateCancel)
            runner.finish(error)
            let isClean = error is CancellationError
            await fulfillment(of: [isClean ? quit.quitAgain : quit.mainWindowShown], timeout: 10)
            await settle()
            XCTAssertEqual(quit.quitAgainDecisions, isClean ? [.terminateNow] : [])
            XCTAssertEqual(quit.replies, [])
            XCTAssertEqual(quit.askCount, 1)
            XCTAssertEqual(runner.started.count, 1)

            // The second request returns only if AppKit refuses it, for example because of an open
            // sheet. The app stays open in both cases, so it must work and ask again.
            model.presentError(nil)
            model.continueFileOperationQueue()
            try require(model.mutationState != nil, "The app stayed open, but its operations do not start")
            try await awaitState(of: runner, description: "queued copy") { runner.started.count == 2 }
            quit.answer = { .keepWorking }
            XCTAssertEqual(quit.delegate.shouldTerminate(), .terminateCancel)
            XCTAssertEqual(quit.askCount, 2)
        }
    }

    // MARK: Failures

    func testOnlyACleanEndLetsTheAppQuit() async throws {
        let f = try fixture()
        let failures: [Error] = [
            LocalCopyExecutionFailure(CancellationError(), disposition: .partialUncertain, affectedPaths: [f.file]),
            LocalCopyExecutionFailure(CancellationError(), disposition: .rollbackFailed, affectedPaths: [f.file]),
            FileManagerError.rollbackFailed(f.file),
            FolderCopyError.rollbackFailed(f.file),
            FolderCopyError.rollbackSystemFailure(f.file, "readdir", EIO),
            NSError(domain: NSPOSIXErrorDomain, code: Int(EIO)),
        ]
        for error in failures {
            let (model, runner) = try await heldCopy(f, queued: 1)
            let quit = Quit(model)
            try require(quit.delegate.shouldTerminate() == .terminateLater, "The app must wait for the copy")
            runner.finish(error)
            await fulfillment(of: [quit.replied], timeout: 10)
            XCTAssertEqual(quit.replies, [false], "\(error)")
            XCTAssertEqual(quit.showMainWindowCount, 1)
            XCTAssertEqual(model.errorMessage?.contains(error.localizedDescription), true, "\(error)")
            XCTAssertEqual(model.queuedFileOperations.count, 1)
            XCTAssertTrue(model.isFileOperationQueuePaused)
            XCTAssertEqual(runner.started.count, 1)

            // The app works again, and so does the next attempt to quit.
            quit.answer = { .keepWorking }
            XCTAssertEqual(quit.delegate.shouldTerminate(), .terminateCancel)
            XCTAssertEqual(quit.askCount, 2)
            model.presentError(nil)
            model.continueFileOperationQueue()
            try await awaitState(of: runner, description: "queued copy") { runner.started.count == 2 }
            quit.answer = { .quit(mainQueueRuns: true) }
            quit.expectNextReply()
            XCTAssertEqual(quit.delegate.shouldTerminate(), .terminateLater)
            runner.finish(LocalCopyExecutionFailure(CancellationError(), disposition: .clean))
            await fulfillment(of: [quit.replied], timeout: 10)
            XCTAssertEqual(quit.replies, [false, true])
        }
    }

    func testFailureWhileTheDialogIsOpenKeepsTheAppOpen() async throws {
        let f = try fixture()
        let (model, _) = try await heldCopy(f, queued: 1)
        let quit = Quit(model)
        quit.answer = {
            if let id = model.mutationState?.id { model.completeMutation(id: id, error: FileManagerError.rollbackFailed(f.file)) }
            return .quit(mainQueueRuns: true)
        }
        XCTAssertEqual(quit.delegate.shouldTerminate(), .terminateCancel)
        XCTAssertEqual(quit.replies, [])
        XCTAssertEqual(model.errorMessage?.contains(f.file.path), true)
        XCTAssertEqual(model.queuedFileOperations.count, 1)
        XCTAssertTrue(model.isFileOperationQueuePaused)
        quit.answer = { .quit(mainQueueRuns: true) }
        XCTAssertEqual(quit.delegate.shouldTerminate(), .terminateNow, "Only the next attempt quits")
    }

    func testFailedChangesThatCannotBeCancelledKeepTheAppOpen() async throws {
        let f = try fixture()
        struct Failure: LocalizedError { var errorDescription: String? { "expected failure" } }
        for kind in ["undo", "deletion", "recovery"] {
            let hold = makeHold()
            let model = try makeModel(runner: HeldRunner())
            let queued = try request(f.keep, f.source, model)
            switch kind {
            case "undo":
                model.history.record("test", paths: [f.file], total: 1) { progress in
                    try progress.apply(f.file) { hold.enter(); throw Failure() }
                }
                model.undo()
            case "deletion":
                try await confirmPermanentDeletion(of: f.file, in: model) { _, _, _, _ in hold.enter(); throw Failure() }
            default:
                model.mirrorRecoveryRollbackRunner = { _ in hold.enter(); throw Failure() }
                model.mirrorRecoveryJournal = try journal(f)
                model.rollbackMirrorRecovery()
            }
            model.queuedFileOperations = [queued]
            try await quit(model, during: hold, quits: false)
            XCTAssertEqual(model.errorMessage?.contains("expected failure"), true, kind)
            XCTAssertEqual(model.queuedFileOperations, [queued])
            XCTAssertTrue(model.isFileOperationQueuePaused)
        }
        XCTAssertEqual(try contents(f.source), f.sourceContents)
    }

    /// The user cancelled Undo before quitting, so only a part of it is done and nothing can continue it.
    func testPartlyCancelledUndoKeepsTheAppOpen() async throws {
        let f = try fixture()
        let hold = makeHold()
        let model = try makeModel()
        let files = [f.file, f.keep]
        model.history.record("test", paths: files, total: 2) { progress in
            for file in files { try progress.apply(file) { hold.enter() } }
        }
        model.undo()
        let entered = await hold.waitUntilEntered()
        XCTAssertTrue(entered)
        model.cancelMutation()
        try await quit(model, during: nil, release: hold, quits: false)
        XCTAssertEqual(model.errorMessage?.contains(f.keep.path), true, model.errorMessage ?? "no error")
    }

    func testMirroringThatCannotBeRolledBackKeepsTheAppOpen() async throws {
        let f = try fixture()
        try Data("added".utf8).write(to: f.source.appendingPathComponent("added.txt"))
        let directory = f.root.appendingPathComponent("journals")
        let hold = makeHold()
        let model = try makeModel(runner: EngineRunner(hold: hold, journals: try FolderMirrorJournalStore(directory: directory)))
        model.startFileOperation(QueuedFileOperation(copyBatchPlan: try await mirrorPlan(f)))
        try await quit(model, during: hold, quits: false) {
            for file in try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) {
                try Data("damaged".utf8).write(to: file)
            }
        }
        XCTAssertNotNil(model.errorMessage)
        XCTAssertEqual(model.completedTransfers.map(\.outcome), [.failed])
    }

    // MARK: Questions after the choice to quit

    func testConflictQuestionOfACancelledCopyIsACancellation() async throws {
        let f = try fixture()
        let (model, runner) = try await heldCopy(f, queued: 0)
        let quit = Quit(model)
        try require(quit.delegate.shouldTerminate() == .terminateLater, "The app must wait for the copy")
        promptResponse = .alertThirdButtonReturn // Replace
        runner.asksBeforeEnd = true
        runner.finish(CancellationError())
        await fulfillment(of: [quit.replied], timeout: 10)
        XCTAssertEqual(quit.replies, [true])
        XCTAssertEqual(runner.conflictChoices, [.cancel])
        XCTAssertEqual(promptCount, 0)
    }

    func testFailedExtractionDoesNotAskAfterQuit() async throws {
        let f = try fixture()
        for (error, quits) in [(ArchiveServiceError.destinationCollision("name.txt") as Error, false),
                               (ArchiveServiceError.cleanupFailed(f.target), false),
                               (ArchiveBrowserError.expansionConfirmationRequired(1), true)] {
            let hold = makeHold()
            let model = try makeModel(archives: FailingArchiveService(hold: hold, error: error))
            model.startExtractArchive(archive: f.file, destination: f.target, offerDestinationRecovery: true)
            try await quit(model, during: hold, quits: quits)
            XCTAssertEqual(promptCount, 0, "\(error)")
            XCTAssertEqual(model.errorMessage?.contains(error.localizedDescription), quits ? nil : true, "\(error)")
            XCTAssertNil(model.mutationState)
        }
    }

    func testPendingQuestionsDoNotStartAChangeAfterQuit() async throws {
        let f = try fixture()
        let confirmation = makeHold(), preparation = makeHold()
        let runner = HeldRunner()
        let model = try makeModel(runner: runner, preparer: { _, _, _ in
            preparation.enter()
            throw CancellationError()
        })
        addTeardownBlock { @MainActor in runner.finishAll() }
        try await select(f.file, in: model)
        model.rightPanel.navigate(to: f.target)
        try await awaitState(of: model.rightPanel, description: "target panel") { !model.rightPanel.isLoading }

        // The user has confirmed a copy, but its destination is still being checked.
        model.transferConfirmationPresenter = { _ in f.target.path }
        model.transferDestinationTimeout = 10
        model.transferDestinationValidator = { _ in confirmation.enter(); return true }
        model.copySelection()
        let confirming = await confirmation.waitUntilEntered()
        XCTAssertTrue(confirming)
        let confirmationTask = try XCTUnwrap(model.transferConfirmationTask)
        model.requestPermanentDelete()
        let preparing = await preparation.waitUntilEntered()
        XCTAssertTrue(preparing)
        XCTAssertTrue(model.isPreparingPermanentDelete)
        let preparationTask = try XCTUnwrap(model.permanentDeletePreparationTask)
        let quit = Quit(model)
        XCTAssertEqual(quit.delegate.shouldTerminate(), .terminateNow, "Neither of them has changed a file yet")
        XCTAssertEqual(quit.askCount, 0)

        model.queuedFileOperations = [try request(f.keep, f.source, model)]
        XCTAssertEqual(quit.delegate.shouldTerminate(), .terminateNow)
        XCTAssertEqual(quit.askCount, 1, "The queued copy needs a confirmation")
        XCTAssertFalse(model.isPreparingPermanentDelete)
        confirmation.release()
        preparation.release()
        await confirmationTask.value
        await preparationTask.value
        await settle()
        XCTAssertEqual(runner.started.count, 0)
        XCTAssertEqual(model.queuedFileOperations.count, 1)
        XCTAssertFalse(model.showPermanentDeleteConfirmation)
        XCTAssertNil(model.errorMessage)
    }

    func testNoPermissionPanelOpensAfterQuit() async throws {
        let f = try fixture()
        var requests = 0
        let model = try makeModel(runner: HeldRunner(), requester: { _, _ in requests += 1; return .cancelled },
                                  accessRequester: { _, _, _ in requests += 1; return .cancelled })
        model.folderComparisonPresentation = FolderComparisonPresentation(
            id: UUID(), snapshot: snapshot(f), status: .scanning(nil), copyFlow: .preview(try await mirrorPlan(f)))
        model.folderComparisonPresentation?.copyMirrorConsentGranted = true
        model.queuedFileOperations = [try request(f.keep, f.source, model)]
        let quit = Quit(model)
        XCTAssertEqual(quit.delegate.shouldTerminate(), .terminateNow)
        model.confirmFolderCopyPlan()
        await model.requestAccess(for: model.leftPanel)
        XCTAssertEqual(requests, 0)
    }

    // MARK: Dialog

    func testEnterAndEscapeNeverCancelOperations() throws {
        let alert = AppQuitDelegate.makeAlert()
        XCTAssertEqual(alert.buttons.map(\.title), [L10n.string("quit.keepWorking"), L10n.string("quit.cancelAndQuit")])
        let quit = try XCTUnwrap(alert.buttons.last)
        XCTAssertEqual(alert.buttons.first?.keyEquivalent, "\r")
        XCTAssertEqual(quit.keyEquivalent, "")
        XCTAssertTrue(quit.hasDestructiveAction)
        XCTAssertFalse(alert.messageText.isEmpty || alert.messageText.hasPrefix("quit."))
        XCTAssertFalse(alert.informativeText.isEmpty || alert.informativeText.hasPrefix("quit."))
    }

    // MARK: Helpers

    private struct Fixture {
        let root: URL, source: URL, target: URL
        /// The only file in `source`, and a file in `target` that no operation may touch.
        let file: URL, keep: URL
        let sourceContents = ["file.txt": Data("file".utf8)]
        let targetContents = ["keep.txt": Data("keep".utf8)]
    }

    private func fixture() throws -> Fixture {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("QuitProtection-\(UUID())")
        let f = Fixture(root: root, source: root.appendingPathComponent("source"), target: root.appendingPathComponent("target"),
                        file: root.appendingPathComponent("source/file.txt"), keep: root.appendingPathComponent("target/keep.txt"))
        for folder in [f.source, f.target] {
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        }
        try Data("file".utf8).write(to: f.file)
        try Data("keep".utf8).write(to: f.keep)
        addTeardownBlock { try? FileManager.default.removeItem(at: root) }
        return f
    }

    /// Every file below the folder, including hidden ones. Folders have empty data.
    private func contents(_ folder: URL) throws -> [String: Data] {
        var result: [String: Data] = [:]
        for path in try FileManager.default.subpathsOfDirectory(atPath: folder.path) {
            result[path] = FileManager.default.contents(atPath: folder.appendingPathComponent(path).path) ?? Data()
        }
        return result
    }

    private let largeSize = 32 * 1_024 * 1_024

    private func largeFile(in folder: URL) throws -> URL {
        let url = folder.appendingPathComponent("large.bin")
        try Data(repeating: 0x5a, count: largeSize).write(to: url)
        return url
    }

    private func makeHold() -> Hold {
        let hold = Hold()
        addTeardownBlock { hold.release() }
        return hold
    }

    private func makeModel(runner: (any FileOperationRunning)? = nil,
                           archives: any ArchiveService = SystemArchiveService(),
                           preparer: PermanentDeletionSnapshotPreparer? = nil,
                           requester: FolderComparisonPermissionRequester? = nil,
                           accessRequester: ((URL, String?, Bool) async -> FolderAccessResult)? = nil,
                           calls: FileOperationCalls = FileOperationCalls()) throws -> AppModel {
        let store = try isolatedTestDefaults()
        let defaults = store.defaults
        let suite = store.suiteName
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("\(suite)-\(UUID())"))
        addTeardownBlock { @MainActor in
            pasteboard.releaseGlobally()
        }
        return AppModel(previewService: InertPreviewService(), archiveService: archives, userDefaults: defaults,
                        fileOperationRunner: runner, fileClipboardPasteboard: pasteboard,
                        folderComparisonPermissionRequester: requester ?? { _, _ in .cancelled },
                        folderAccessRequester: accessRequester ?? { _, _, _ in .cancelled },
                        permanentDeletionSnapshotPreparer: preparer ?? {
                            try PermanentFileDeletion.captureSnapshot(root: $0, sources: $1, remoteRoot: $2)
                        }, fileOperationCalls: calls)
    }

    private func request(_ source: URL, _ target: URL, _ model: AppModel) throws -> QueuedFileOperation {
        try model.makeFileOperationRequest(kind: .copy, sources: [source], targetDirectory: target)
    }

    private func startCopy(of source: URL, to target: URL, in model: AppModel) throws {
        model.startFileOperation(try request(source, target, model))
    }

    /// A running copy that ends only when the test says so, even if it was cancelled.
    private func heldCopy(_ f: Fixture, queued: Int) async throws -> (AppModel, HeldRunner) {
        let runner = HeldRunner()
        let model = try makeModel(runner: runner)
        addTeardownBlock { @MainActor in runner.finishAll() }
        try startCopy(of: f.file, to: f.target, in: model)
        model.queuedFileOperations = try (0..<queued).map { _ in try request(f.keep, f.source, model) }
        try await awaitState(of: runner, description: "held copy") { runner.started.count == 1 }
        return (model, runner)
    }

    private func select(_ file: URL, in model: AppModel) async throws {
        let panel = model.active
        panel.navigate(to: file.deletingLastPathComponent())
        try await awaitState(of: panel, description: "panel") {
            !panel.isLoading && panel.entries.contains { $0.name == file.lastPathComponent }
        }
        panel.selection = [try XCTUnwrap(panel.entries.first { $0.name == file.lastPathComponent }).id]
    }

    private func confirmPermanentDeletion(
        of file: URL, in model: AppModel,
        runner: @escaping @Sendable ([ConfirmedDeletionTarget], URL, FileObjectIdentity, (Int) -> Void) throws -> Void
    ) async throws {
        try await select(file, in: model)
        model.permanentDeletionRunner = runner
        model.requestPermanentDelete()
        try await awaitState(of: model, description: "deletion dialog") { model.showPermanentDeleteConfirmation }
        XCTAssertEqual(model.pendingPermanentDelete?.sources.map(\.path), [file.path])
        model.confirmPermanentDelete()
    }

    private func snapshot(_ f: Fixture) -> FolderComparisonSnapshot {
        FolderComparisonSnapshot(leftTabID: UUID(), leftRoot: f.source, rightTabID: UUID(), rightRoot: f.target,
                                 includeHiddenEntries: true, compareFileContents: true)
    }

    private func mirrorPlan(_ f: Fixture) async throws -> FolderCopyPlan {
        let plan = try FolderCopyService().makeMirrorPlan(
            from: try await FolderComparisonService().compare(snapshot(f)), direction: .leftToRight)
        // Only mirroring keeps replaced items out of the Trash.
        try require(plan.isMirror, "The plan must be a mirror")
        return plan
    }

    private func journal(_ f: Fixture) throws -> FolderMirrorJournal {
        var info = stat()
        XCTAssertEqual(lstat(f.target.path, &info), 0)
        let identity = FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(info))
        return FolderMirrorJournal(version: 1, id: UUID(), sourceRoot: f.source, destinationRoot: f.target,
                                   stagingRoot: f.root.appendingPathComponent("stage"), stagingIdentity: identity,
                                   destinationIdentity: identity, phase: .active, operations: [])
    }

    private struct Stopped: Error {}

    /// Ends the test, because the rest of it could wait for something that never comes. XCTest can
    /// show an error of another task instead of the thrown one, so the reason is recorded first.
    private func require(_ condition: Bool, _ message: String, line: UInt = #line) throws {
        guard !condition else { return }
        XCTFail(message, line: line)
        throw Stopped()
    }

    /// Lets every job that is ready run on the main actor.
    private func settle() async {
        for _ in 0..<200 { await Task.yield() }
    }

    /// Quits while the hold keeps a change running, and checks that the app waits for its real end.
    private func quit(_ model: AppModel, during hold: Hold?, release: Hold? = nil, quits: Bool = true,
                      whileHeld check: () throws -> Void = {}) async throws {
        if let hold {
            let entered = await hold.waitUntilEntered()
            try require(entered, "The change did not start")
        }
        try check()
        let quit = Quit(model)
        let decision = quit.delegate.shouldTerminate()
        try require(decision == .terminateLater, "The app must wait for the running change, but decided \(decision.rawValue)")
        XCTAssertEqual(quit.askCount, 1)
        await settle()
        XCTAssertEqual(quit.replies, [], "The change is still running")
        (release ?? hold)?.release()
        await fulfillment(of: [quit.replied], timeout: 10)
        XCTAssertEqual(quit.replies, [quits])
    }

    /// The change was started in the same turn of the main actor, so it cannot have ended yet.
    private func quitImmediately(_ model: AppModel) async throws {
        let quit = Quit(model)
        try require(quit.delegate.shouldTerminate() == .terminateLater, "The app must wait for the running change")
        XCTAssertEqual(quit.askCount, 1)
        await fulfillment(of: [quit.replied], timeout: 10)
        XCTAssertEqual(quit.replies, [true])
    }
}

/// Replaces the dialog, AppKit and the main window.
@MainActor
private final class Quit {
    let delegate = AppQuitDelegate()
    var answer: () -> QuitAnswer = { .quit(mainQueueRuns: true) }
    var hasModalWindow = false
    private(set) var askCount = 0
    private(set) var replies: [Bool] = []
    /// What the delegate decides when AppKit asks it during the second request.
    private(set) var quitAgainDecisions: [NSApplication.TerminateReply] = []
    private(set) var showMainWindowCount = 0
    private(set) var replied = XCTestExpectation(description: "reply to AppKit")
    let quitAgain = XCTestExpectation(description: "second request to quit")
    let mainWindowShown = XCTestExpectation(description: "main window")

    init(_ model: AppModel) {
        for expectation in [replied, quitAgain, mainWindowShown] { expectation.assertForOverFulfill = false }
        delegate.model = model
        delegate.hasModalWindow = { [unowned self] in hasModalWindow }
        delegate.ask = { [unowned self] in askCount += 1; return answer() }
        delegate.reply = { [weak self] in self?.replies.append($0); self?.replied.fulfill() }
        delegate.quitAgain = { [weak self] in
            guard let self else { return }
            quitAgainDecisions.append(delegate.shouldTerminate())
            quitAgain.fulfill()
        }
        delegate.showMainWindow = { [weak self] in self?.showMainWindowCount += 1; self?.mainWindowShown.fulfill() }
    }

    func expectNextReply() { replied = XCTestExpectation(description: "next reply to AppKit") }
}

/// Blocks the worker that enters it first until the test releases it. Every wait has a time limit.
private final class Hold: @unchecked Sendable {
    private let lock = NSLock()
    private var isUsed = false
    private let entered = DispatchSemaphore(value: 0)
    private let released = DispatchSemaphore(value: 0)

    func enter() {
        let isFirst = lock.withLock { () -> Bool in defer { isUsed = true }; return !isUsed }
        guard isFirst else { return }
        entered.signal()
        _ = released.wait(timeout: .now() + 15)
    }

    func release() { released.signal() }

    func waitUntilEntered() async -> Bool {
        await withCheckedContinuation { continuation in
            DispatchQueue.global().async { [entered] in
                continuation.resume(returning: entered.wait(timeout: .now() + 10) == .success)
            }
        }
    }
}

/// Runs the real engine like a copy to SMB, which cannot be paused, and holds it in the middle.
@MainActor
private final class EngineRunner: FileOperationRunning {
    let supportsLocalTransferPause = false
    private let operations = SafeFileOperations(history: OperationHistory(), calls: withoutClones)
    private let hold: Hold
    private let journals: FolderMirrorJournalStore?

    init(hold: Hold, journals: FolderMirrorJournalStore? = nil) {
        self.hold = hold
        self.journals = journals
    }

    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws -> [CopyItemResult] {
        try await operations.copyAsync(sources, to: targetDirectory, progress: held(progress))
    }

    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedSourceIdentities: [FileObjectIdentity], expectedTargetIdentity: FileObjectIdentity,
                   destinationName: String?, progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult] {
        try await operations.copyAsync(
            sources, to: targetDirectory, expectedSourceIdentities: expectedSourceIdentities,
            expectedTargetIdentity: expectedTargetIdentity, destinationName: destinationName,
            progress: held(progress), resolveConflict: resolveConflict)
    }

    func moveAsync(_ sources: [URL], to targetDirectory: URL,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws {
        throw FileManagerError.unsafeDestination(targetDirectory)
    }

    func copyBatchAsync(_ plan: FolderCopyPlan, progress: @Sendable @escaping (FileOperationProgress) -> Void,
                        resolveConflict: @escaping CopyConflictResolver) async throws {
        guard plan.isMirror, let journals else { throw FolderCopyError.unsupportedRoots }
        let hold = hold
        let worker = Task.detached {
            try await FolderCopyReceipt.execute(plan, progress: progress, resolveConflict: nil, mirrorFault: { point in
                if point == "publishedAfterJournalUpdate.publishFile" { hold.enter() }
            }, mirrorJournalStore: journals)
        }
        _ = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
    }

    private func held(_ progress: @Sendable @escaping (FileOperationProgress) -> Void) -> @Sendable (FileOperationProgress) -> Void {
        let hold = hold
        return { value in
            progress(value)
            if (value.completedBytes ?? 0) > 0 { hold.enter() }
        }
    }
}

/// Changes no files. An operation ends only when the test says so, even if it was cancelled.
@MainActor @Observable
private final class HeldRunner: FileOperationRunning {
    private(set) var started: [[URL]] = []
    private(set) var wasCancelled: [Bool] = []
    private(set) var conflictChoices: [CopyConflictChoice] = []
    @ObservationIgnored var asksBeforeEnd = false
    @ObservationIgnored private var waiting: [CheckedContinuation<Void, Error>] = []
    @ObservationIgnored private var isFinished = false

    /// Ends the operation that started first.
    func finish(_ error: Error? = nil) {
        guard !waiting.isEmpty else { return XCTFail("No operation is running") }
        let continuation = waiting.removeFirst()
        if let error { continuation.resume(throwing: error) } else { continuation.resume() }
    }

    func finishAll() {
        isFinished = true
        while !waiting.isEmpty { finish(CancellationError()) }
    }

    private func run(_ sources: [URL], _ target: URL, _ resolveConflict: CopyConflictResolver? = nil) async throws {
        started.append(sources)
        defer { wasCancelled.append(Task.isCancelled) }
        guard !isFinished else { throw CancellationError() }
        do {
            try await withCheckedThrowingContinuation { waiting.append($0) }
        } catch {
            if asksBeforeEnd, let resolveConflict { conflictChoices.append(await resolveConflict(sources[0], target).choice) }
            throw error
        }
    }

    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws -> [CopyItemResult] {
        try await run(sources, targetDirectory)
        return []
    }

    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedSourceIdentities: [FileObjectIdentity], expectedTargetIdentity: FileObjectIdentity,
                   destinationName: String?, progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult] {
        try await run(sources, targetDirectory, resolveConflict)
        return []
    }

    func moveAsync(_ sources: [URL], to targetDirectory: URL,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws {
        try await run(sources, targetDirectory)
    }
}

/// Holds the extraction and then throws the error, even if it was cancelled.
private struct FailingArchiveService: ArchiveService {
    let hold: Hold
    let error: Error

    func createArchive(_ sources: [URL], format: ArchiveFormat, level: ArchiveCompressionLevel, destination: URL,
                       progress: ArchiveProgressHandler?) async throws -> ArchiveResult { throw error }

    func extractArchive(_ archive: URL, to destination: URL, progress: ArchiveProgressHandler?) async throws -> ArchiveResult {
        hold.enter()
        throw error
    }
}

/// An FTP server in memory. It holds either its first listing or its first new folder.
private final class HeldFTPBackend: FTPTransportBackend, @unchecked Sendable {
    static let entry = RemoteEntry(name: "file.txt", isDirectory: false, size: 1, modified: nil)
    private let hold: Hold
    private let holdsListing: Bool
    private let lock = NSLock()
    private var storedChanges: [String] = []
    var changes: [String] { lock.withLock { storedChanges } }

    init(hold: Hold, holdsListing: Bool) {
        self.hold = hold
        self.holdsListing = holdsListing
    }

    private func record(_ change: String) { lock.withLock { storedChanges.append(change) } }

    func connect(to location: RemoteLocation, credentials: SessionCredentials,
                 options: FTPConnectionOptions) async throws -> RemoteSession { RemoteSession(location: location) }

    func list(_ directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> [RemoteEntry] {
        if holdsListing { hold.enter() }
        return [Self.entry]
    }

    nonisolated var quarantine: FileQuarantineSource { .test }

    func download(_ file: RemoteURL, session: RemoteSession, to localURL: URL, quarantine: FileQuarantineSource,
                  options: FTPConnectionOptions) async throws -> TransferResult { throw FTPConnectionError.downloadFailed }

    func createDirectory(at parent: RemoteURL, named name: String, session: RemoteSession,
                         options: FTPConnectionOptions) async throws {
        hold.enter()
        record(Task.isCancelled ? "cancelled \(name)" : "created \(name)")
    }

    func deleteFile(_ file: RemoteURL, session: RemoteSession, expected: RemoteEntry?, options: FTPConnectionOptions) async throws {
        record("deleted \(file.path)")
    }

    func disconnect(_ session: RemoteSession) async {}
}

/// Holds the upload of the data under its private name.
private final class HeldUploadService: RemoteTransferService, @unchecked Sendable {
    private let hold: Hold
    private let lock = NSLock()
    private var storedRenames = 0
    var renames: Int { lock.withLock { storedRenames } }

    init(hold: Hold) { self.hold = hold }

    func list(_ path: String) async throws -> [RemoteEntry] { [] }
    func stat(_ path: String) async throws -> RemoteEntry? { nil }
    nonisolated var quarantine: FileQuarantineSource { .test }
    func read(_ path: String, to local: URL, quarantine: FileQuarantineSource) async throws { throw CancellationError() }
    func write(_ local: URL, to path: String) async throws -> RemoteFileTime { hold.enter(); return .kept }
    func mkdir(_ path: String) async throws {}
    func rename(_ source: String, to destination: String, replace: Bool) async throws { lock.withLock { storedRenames += 1 } }
    func remove(_ path: String, directory: Bool) async throws {}
}
