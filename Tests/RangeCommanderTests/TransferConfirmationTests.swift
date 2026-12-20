import AppKit
import XCTest
@testable import RangeCommander

@MainActor
final class TransferConfirmationTests: XCTestCase {
    private struct Fixture {
        let model: AppModel
        let source: URL
        let target: URL
        let edited: URL
        let file: URL
        let bytes = Data("confirmation fixture\n".utf8)
    }

    private func fixture() async throws -> Fixture {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RC109-\(UUID())", isDirectory: true).resolvingSymlinksInPath()
        let source = root.appendingPathComponent("source", isDirectory: true)
        let target = root.appendingPathComponent("target", isDirectory: true)
        let edited = root.appendingPathComponent("edited target", isDirectory: true)
        for directory in [source, target, edited] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let defaults = try isolatedTestDefaults().defaults
        addTeardownBlock {
            try? FileManager.default.removeItem(at: root)
        }
        let model = AppModel(userDefaults: defaults)
        let file = source.appendingPathComponent("sample.txt")
        let f = Fixture(model: model, source: source, target: target, edited: edited, file: file)
        try f.bytes.write(to: file)
        model.leftPanel.navigate(to: source)
        model.rightPanel.navigate(to: target)
        for _ in 0..<200 where model.leftPanel.isLoading || model.rightPanel.isLoading {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.leftPanel.isLoading || model.rightPanel.isLoading)
        model.leftPanel.selection = [try FileEntry(url: file).id]
        return f
    }

    private func finish(_ model: AppModel) async throws {
        await model.transferConfirmationTask?.value
        let task = try XCTUnwrap(model.fileOperationTask, "The confirmed request must actually start")
        await task.value
        XCTAssertNil(model.mutationState)
        XCTAssertNil(model.errorMessage)
    }

    func testFunctionBarAvailabilityAndDisabledCommands() async throws {
        let f = try await fixture()
        for command in AppShortcuts.Command.functionBarCommands {
            XCTAssertTrue(f.model.canPerformFileCommand(command), "Selected local file: \(command)")
        }
        f.model.leftPanel.selection = []
        for command in AppShortcuts.Command.functionBarCommands where command != .newFolder {
            XCTAssertFalse(f.model.canPerformFileCommand(command), "Empty selection: \(command)")
            f.model.performFileCommand(command)
        }
        XCTAssertNil(f.model.fileOperationTask)
        XCTAssertNil(f.model.errorMessage)
        XCTAssertFalse(f.model.showSingleRenameSheet)
        XCTAssertFalse(f.model.showTrashConfirmation)
        XCTAssertNil(f.model.viewers.last)
        XCTAssertTrue(f.model.canPerformFileCommand(.newFolder))
        f.model.showSearchSheet = true
        for command in AppShortcuts.Command.functionBarCommands {
            XCTAssertFalse(f.model.canPerformFileCommand(command), "Modal presentation: \(command)")
        }
        XCTAssertEqual(try Data(contentsOf: f.file), f.bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.target.path), [])
    }

    func testFunctionBarCopyAndMoveUseConfirmationCancelAndEditedDestinationWithUndo() async throws {
        for command in [AppShortcuts.Command.copy, .move] {
            let f = try await fixture()
            var promptCount = 0
            f.model.transferConfirmationPresenter = { prompt in
                promptCount += 1
                XCTAssertEqual(prompt.kind, command == .copy ? .copy : .move)
                return nil
            }
            f.model.performFileCommand(command)
            XCTAssertEqual(promptCount, 1)
            XCTAssertNil(f.model.fileOperationTask)
            XCTAssertFalse(f.model.history.canUndo)
            XCTAssertEqual(try Data(contentsOf: f.file), f.bytes)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.target.path), [])
            f.model.transferConfirmationPresenter = { _ in f.edited.path }
            f.model.performFileCommand(command)
            try await finish(f.model)
            XCTAssertEqual(try Data(contentsOf: f.edited.appendingPathComponent("sample.txt")), f.bytes)
            XCTAssertEqual(FileManager.default.fileExists(atPath: f.file.path), command == .copy)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.target.path), [])
            f.model.undo()
            try await finish(f.model)
            XCTAssertEqual(try Data(contentsOf: f.file), f.bytes)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.edited.path), [])
        }
    }

    func testFunctionBarRetainsRemoteNewFolderAndDeleteCapabilities() async throws {
        let f = try await fixture()
        let location = try RemoteLocation(scheme: .ftp, host: "fixture.example.test")
        f.model.leftPanel.attachFTPReadOnly(
            service: FTPConnectionService(backend: UnavailableFTPTransportBackend()),
            location: location, session: RemoteSession(location: location),
            initialEntries: [RemoteEntry(name: "remote.txt", isDirectory: false, size: 4, modified: nil)]
        )
        defer { f.model.leftPanel.detachRemote() }
        f.model.leftPanel.selection = [try XCTUnwrap(f.model.leftPanel.entries.first?.id)]
        XCTAssertFalse(f.model.canMutateActivePanel)
        // F4 edits one server file through a private copy (#219); SMB keeps `edit.disabled.remote`.
        XCTAssertTrue(f.model.canPerformFileCommand(.edit))
        XCTAssertNil(f.model.fileCommandDisabledReason(.edit))
        XCTAssertTrue(f.model.canPerformFileCommand(.newFolder))
        XCTAssertTrue(f.model.canPerformFileCommand(.trash))
        XCTAssertEqual(f.model.fileCommandMenuTitleKey(.trash), f.model.functionBarTitleKey(.trash))
        // F6 moves between a server panel and a local panel (#218).
        XCTAssertTrue(f.model.canPerformFileCommand(.move))
        f.model.performFileCommand(.newFolder)
        XCTAssertTrue(f.model.showNewFolderSheet)
        f.model.showNewFolderSheet = false
        f.model.leftPanel.selection = []
        XCTAssertFalse(f.model.canPerformFileCommand(.trash))
    }

    func testDefaultOnCancelCopyAndMovePreservesSourcesDestinationsQueueAndUndo() async throws {
        let f = try await fixture()
        let occupant = f.target.appendingPathComponent("sample.txt")
        let previous = Data("destination stays untouched".utf8)
        try previous.write(to: occupant)
        XCTAssertTrue(f.model.confirmsCopyAndMove)
        var kinds: [FileOperationProgress.Kind] = []
        f.model.transferConfirmationPresenter = { prompt in
            kinds.append(prompt.kind)
            XCTAssertEqual(prompt.destination, f.target)
            XCTAssertEqual(prompt.entries.map(\.url), [f.file])
            return nil
        }
        f.model.copySelectionFromShortcut()
        f.model.moveSelection()
        XCTAssertEqual(kinds, [.copy, .move])
        XCTAssertEqual(try Data(contentsOf: f.file), f.bytes)
        XCTAssertEqual(try Data(contentsOf: occupant), previous)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.source.path), ["sample.txt"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.target.path), ["sample.txt"])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.edited.path), [])
        XCTAssertNil(f.model.fileOperationTask)
        XCTAssertTrue(f.model.queuedFileOperations.isEmpty)
        XCTAssertFalse(f.model.history.canUndo)
        XCTAssertTrue(f.model.completedTransfers.isEmpty)
    }

    func testConfirmPrefilledCopyAndUndo() async throws {
        let f = try await fixture()
        f.model.transferConfirmationPresenter = { $0.destination.path }
        f.model.copySelectionFromShortcut()
        try await finish(f.model)
        XCTAssertEqual(try Data(contentsOf: f.target.appendingPathComponent("sample.txt")), f.bytes)
        XCTAssertEqual(try Data(contentsOf: f.file), f.bytes)
        XCTAssertTrue(f.model.history.canUndo)
        f.model.undo()
        try await finish(f.model)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.target.path), [])
        XCTAssertEqual(try Data(contentsOf: f.file), f.bytes)
    }

    func testEditedCopyAndMoveGoOnlyToConfirmedDirectoryAndUndo() async throws {
        for kind in [FileOperationProgress.Kind.copy, .move] {
            let f = try await fixture()
            f.model.transferConfirmationPresenter = { _ in f.edited.path }
            if kind == .copy { f.model.copySelection() } else { f.model.moveSelection() }
            try await finish(f.model)
            XCTAssertEqual(try Data(contentsOf: f.edited.appendingPathComponent("sample.txt")), f.bytes)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.target.path), [])
            XCTAssertEqual(FileManager.default.fileExists(atPath: f.file.path), kind == .copy)
            f.model.undo()
            try await finish(f.model)
            XCTAssertEqual(try Data(contentsOf: f.file), f.bytes)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.edited.path), [])
        }
    }

    func testNonexistentDestinationIsClearlyRefusedWithoutCreatingItOrMovingAnything() async throws {
        for kind in [FileOperationProgress.Kind.copy, .move] {
            let f = try await fixture()
            let missing = f.edited.appendingPathComponent("missing")
            f.model.transferConfirmationPresenter = { _ in missing.path }
            if kind == .copy { f.model.copySelection() } else { f.model.moveSelection() }
            await f.model.transferConfirmationTask?.value
            XCTAssertTrue(f.model.errorMessage?.contains(missing.path) == true)
            XCTAssertFalse(FileManager.default.fileExists(atPath: missing.path))
            XCTAssertEqual(try Data(contentsOf: f.file), f.bytes)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.target.path), [])
            XCTAssertNil(f.model.fileOperationTask)
            XCTAssertTrue(f.model.queuedFileOperations.isEmpty)
            XCTAssertFalse(f.model.history.canUndo)
        }
    }

    func testBlockedValidationTimesOutWithoutBlockingMainActorOrSubmitting() async throws {
        let f = try await fixture()
        let entered = expectation(description: "validator entered")
        let release = DispatchSemaphore(value: 0)
        let returned = expectation(description: "validator returned")
        f.model.transferDestinationTimeout = 0.15
        f.model.transferDestinationValidator = { _ in
            entered.fulfill()
            release.wait()
            returned.fulfill()
            return true
        }
        f.model.transferConfirmationPresenter = { _ in f.edited.path }
        f.model.copySelection()
        await fulfillment(of: [entered], timeout: 2)
        XCTAssertNil(f.model.fileOperationTask)
        await f.model.transferConfirmationTask?.value
        XCTAssertEqual(f.model.errorMessage, FileSystemWorkError.unavailable.localizedDescription)
        XCTAssertTrue(f.model.queuedFileOperations.isEmpty)
        XCTAssertEqual(try Data(contentsOf: f.file), f.bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.edited.path), [])
        XCTAssertFalse(f.model.history.canUndo)
        release.signal()
        await fulfillment(of: [returned], timeout: 2)
        try await Task.sleep(for: .milliseconds(50))
        XCTAssertNil(f.model.fileOperationTask)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.edited.path), [])
    }

    func testSourceReplacementDuringValidationIsRefused() async throws {
        let f = try await fixture()
        let entered = expectation(description: "validator entered")
        let release = DispatchSemaphore(value: 0)
        f.model.transferDestinationValidator = { _ in
            entered.fulfill()
            release.wait()
            return true
        }
        f.model.transferConfirmationPresenter = { _ in f.edited.path }
        f.model.moveSelection()
        await fulfillment(of: [entered], timeout: 2)
        let replacement = f.source.appendingPathComponent("replacement")
        try Data("replacement".utf8).write(to: replacement)
        try FileManager.default.removeItem(at: f.file)
        try FileManager.default.moveItem(at: replacement, to: f.file)
        release.signal()
        await f.model.transferConfirmationTask?.value
        XCTAssertNotNil(f.model.errorMessage)
        XCTAssertNil(f.model.fileOperationTask)
        XCTAssertEqual(try Data(contentsOf: f.file), Data("replacement".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.edited.path), [])
    }

    func testInvalidRelativeAndFileDestinationsAreRefused() async throws {
        let f = try await fixture()
        for input in ["", "relative/folder", "ftp://host/folder", "/tmp/\0bad", f.file.path] {
            do { _ = try await AppModel.validatedTransferDestination(input); XCTFail("Expected invalid destination") } catch {}
        }
        XCTAssertEqual(try Data(contentsOf: f.file), f.bytes)
        let valid = try await AppModel.validatedTransferDestination(f.edited.path)
        XCTAssertEqual(valid, f.edited)
    }

    func testDisabledSettingRestoresImmediateCopyAndMoveAndCanBeReenabled() async throws {
        for kind in [FileOperationProgress.Kind.copy, .move] {
            let f = try await fixture()
            f.model.sessionDefaults.set(false, forKey: "confirmCopyAndMove")
            f.model.transferConfirmationPresenter = { _ in XCTFail("Immediate mode must not prompt"); return nil }
            if kind == .copy { f.model.copySelection() } else { f.model.moveSelection() }
            try await finish(f.model)
            XCTAssertEqual(try Data(contentsOf: f.target.appendingPathComponent("sample.txt")), f.bytes)
            XCTAssertEqual(FileManager.default.fileExists(atPath: f.file.path), kind == .copy)
            f.model.sessionDefaults.set(true, forKey: "confirmCopyAndMove")
            XCTAssertTrue(f.model.confirmsCopyAndMove)
        }
    }

    func testConfirmedEditedDestinationKeepsConflictPolicyAndUndo() async throws {
        let f = try await fixture()
        let destination = f.edited.appendingPathComponent("sample.txt")
        let occupant = Data("keep existing".utf8)
        try occupant.write(to: destination)
        var conflicts = 0
        let model = AppModel(previewService: QuickLookPreviewService(), userDefaults: f.model.sessionDefaults, copyConflictResolver: { source, target in
            XCTAssertEqual(source, f.file)
            // The copy engine resolves macOS /var -> /private/var aliases.
            XCTAssertEqual(ResolvedPathContainment.resolved(target), ResolvedPathContainment.resolved(destination))
            return CopyConflictDecision(choice: .keepBoth)
        })
        model.leftPanel.navigate(to: f.source); model.rightPanel.navigate(to: f.target)
        for _ in 0..<200 where model.leftPanel.isLoading || model.rightPanel.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        model.leftPanel.selection = [try FileEntry(url: f.file).id]
        model.transferConfirmationPresenter = { _ in conflicts += 1; return f.edited.path }
        model.copySelection()
        try await finish(model)
        XCTAssertEqual(conflicts, 1)
        XCTAssertEqual(try Data(contentsOf: destination), occupant)
        let names = try FileManager.default.contentsOfDirectory(atPath: f.edited.path)
        XCTAssertEqual(names.count, 2)
        let copy = try XCTUnwrap(names.first { $0 != "sample.txt" })
        XCTAssertEqual(try Data(contentsOf: f.edited.appendingPathComponent(copy)), f.bytes)
        model.undo(); try await finish(model)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.edited.path), ["sample.txt"])
        XCTAssertEqual(try Data(contentsOf: destination), occupant)
    }

    func testCancelWhileRunningDoesNotQueueAndConfirmedEditQueuesExactDestination() async throws {
        let f = try await fixture()
        f.model.mutationState = MutationState(id: UUID(), progress: MutationProgress(kind: .copy, completed: 0, total: nil))
        f.model.transferConfirmationPresenter = { _ in nil }
        f.model.copySelection()
        XCTAssertTrue(f.model.queuedFileOperations.isEmpty)
        f.model.transferConfirmationPresenter = { _ in f.edited.path }
        f.model.copySelection()
        await f.model.transferConfirmationTask?.value
        XCTAssertEqual(f.model.queuedFileOperations.count, 1)
        XCTAssertEqual(f.model.queuedFileOperations.first?.targetDirectory, f.edited)
        XCTAssertEqual(f.model.queuedFileOperations.first?.sources, [f.file])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.edited.path), [])
        f.model.mutationState = nil
        f.model.startNextQueuedFileOperation()
        try await finish(f.model)
        XCTAssertEqual(try Data(contentsOf: f.edited.appendingPathComponent("sample.txt")), f.bytes)
    }

    func testSourceReplacementWhilePromptIsOpenIsRefused() async throws {
        let f = try await fixture()
        let replacement = f.source.appendingPathComponent("replacement")
        try Data("replacement".utf8).write(to: replacement)
        f.model.transferConfirmationPresenter = { _ in
            try! FileManager.default.removeItem(at: f.file)
            try! FileManager.default.moveItem(at: replacement, to: f.file)
            return f.edited.path
        }
        f.model.moveSelection()
        await f.model.transferConfirmationTask?.value
        XCTAssertNotNil(f.model.errorMessage)
        XCTAssertNil(f.model.fileOperationTask)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.edited.path), [])
        XCTAssertEqual(try Data(contentsOf: f.file), Data("replacement".utf8))
    }

    func testUneditedDestinationReplacementWhilePromptIsOpenIsRefused() async throws {
        let f = try await fixture()
        let original = f.target.deletingLastPathComponent().appendingPathComponent("original target", isDirectory: true)
        f.model.transferConfirmationPresenter = { prompt in
            try! FileManager.default.moveItem(at: f.target, to: original)
            try! FileManager.default.createDirectory(at: f.target, withIntermediateDirectories: false)
            return prompt.destination.path
        }
        f.model.copySelection()
        await f.model.transferConfirmationTask?.value
        XCTAssertNotNil(f.model.errorMessage)
        XCTAssertNil(f.model.fileOperationTask)
        XCTAssertTrue(f.model.queuedFileOperations.isEmpty)
        XCTAssertEqual(try Data(contentsOf: f.file), f.bytes)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.target.path), [])
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: original.path), [])
    }

    func testDefaultOnDoesNotPromptForClipboardPasteOrFileDrop() async throws {
        for drop in [false, true] {
            let f = try await fixture()
            f.model.transferConfirmationPresenter = { _ in XCTFail("Paste/drop must not use copy/move confirmation"); return nil }
            let endpoint = FileTableDropEndpoint(panelID: .right, tabID: f.model.rightPanel.id,
                                                 directory: f.target, capability: .localFilesystem)
            if drop {
                let request = try XCTUnwrap(ExternalFileDropPlanner.makeRequest(
                    urls: [f.file], target: endpoint, targetDirectory: f.target))
                XCTAssertTrue(f.model.submitExternalFileDrop(request))
            } else {
                let pasteboard = NSPasteboard(name: NSPasteboard.Name("RC109-\(UUID())"))
                defer { pasteboard.clearContents() }
                try FileClipboard.copy([f.file], to: pasteboard)
                let request = try FileClipboard.request(from: pasteboard, target: endpoint, operation: .copy)
                XCTAssertTrue(f.model.submitClipboardFileOperation(request))
            }
            try await finish(f.model)
            XCTAssertEqual(try Data(contentsOf: f.target.appendingPathComponent("sample.txt")), f.bytes)
        }
    }

    func testSummaryUsesOnlyLoadedSizesAndLocalizationsExist() throws {
        let file = FileEntry(remoteURL: URL(fileURLWithPath: "/file.txt"), name: "file.txt", isDirectory: false, size: 42, modified: nil)
        let folder = FileEntry(remoteURL: URL(fileURLWithPath: "/folder"), name: "folder", isDirectory: true, size: nil, modified: nil)
        let target = URL(fileURLWithPath: "/target", isDirectory: true)
        XCTAssertTrue(TransferConfirmation(kind: .copy, entries: [file], destination: target).summary.contains("42"))
        XCTAssertFalse(TransferConfirmation(kind: .copy, entries: [file, folder], destination: target).summary.contains("42"))
        for locale in [Locale(identifier: "cs"), Locale(identifier: "en")] {
            for key in ["transfer.confirm.copy", "transfer.confirm.move", "transfer.confirm.destination", "transfer.confirm.invalidPath",
                        "transfer.confirm.missingDirectory", "settings.confirmCopyAndMove", "settings.confirmCopyAndMove.help"] {
                XCTAssertNotEqual(L10n.string(key, locale: locale), key)
            }
        }
    }

    func testExactRemoteConfirmedUploadDestination() throws {
        for path in ["/caf\u{e9}", "/cafe\u{301}", "/caf\u{e9}/a%20?#"] {
            let target = try AppModel.transferDestinationURL(path, isRemote: true)
            XCTAssertEqual(Data(target.path.utf8), Data(path.utf8))
        }
        // "." and ".." still resolve by name, so an edited target cannot climb out of the root.
        for (input, expected) in [("/caf\u{e9}/./x/../y/", "/caf\u{e9}/y"), ("/root/../cafe\u{301}", "/cafe\u{301}"), ("/..", "/")] {
            let target = try AppModel.transferDestinationURL(input, isRemote: true)
            XCTAssertEqual(Data(target.path.utf8), Data(expected.utf8), input)
        }
    }

    func testRemoteRootContainmentComparesBytesAndIgnoresTrailingRootSlash() {
        XCTAssertTrue(RemotePath.contains("/caf\u{e9}", root: "/caf\u{e9}/"))
        XCTAssertTrue(RemotePath.contains("/caf\u{e9}/x", root: "/caf\u{e9}"))
        XCTAssertTrue(RemotePath.contains("/anything", root: "/"))
        XCTAssertFalse(RemotePath.contains("/cafe\u{301}", root: "/caf\u{e9}"))
        XCTAssertFalse(RemotePath.contains("/cafe\u{301}/x", root: "/caf\u{e9}/"))
        XCTAssertFalse(RemotePath.contains("/caf\u{e9}x", root: "/caf\u{e9}"))
    }

    func testEditedRemoteDestinationStaysOnSameServerAndMissingFolderIsRefusedBeforeWriting() async throws {
        let f = try await fixture()
        let location = try RemoteLocation(scheme: .sftp, host: "confirmation.example.test", port: 2222)
        let prompt = TransferConfirmation(kind: .copy, entries: [try FileEntry(url: f.file)],
                                          destination: URL(fileURLWithPath: "/original", isDirectory: true), remoteDestination: location)
        XCTAssertTrue(prompt.summary.contains("sftp://confirmation.example.test:2222/original"))
        f.model.transferConfirmationPresenter = { _ in "/edited/missing" }
        let target = try await f.model.confirmedTransferDestination("/edited/missing", isRemote: true)
        XCTAssertEqual(target.path, "/edited/missing")
        do { _ = try await AppModel.validatedTransferDestination("sftp://another.example/folder", isRemote: true); XCTFail("Expected invalid destination") } catch {}
        for info in [nil, RemoteEntry(name: "missing", isDirectory: false, size: 1, modified: nil)] {
            let service = ConfirmationRemoteService(info: info)
            let request = RemoteCopyRequest(service: service, uploading: true, paths: [f.file], target: target,
                location: location, localIdentities: [try FileObjectIdentity.capture(at: f.file)],
                sourceTabID: UUID(), destinationTabID: UUID(), validateTargetDirectory: true)
            do {
                _ = try await RemoteTransferEngine(service: service).copy(request, runner: f.model.operations,
                    progress: { _ in }, conflict: { _ in XCTFail("No conflict before target validation"); return CopyConflictDecision(choice: .cancel) })
                XCTFail("A missing or non-directory target must be refused")
            } catch {
                XCTAssertTrue(error.localizedDescription.contains("/edited/missing"))
            }
            let mutations = await service.mutations
            XCTAssertEqual(mutations, 0)
            XCTAssertEqual(try Data(contentsOf: f.file), f.bytes)
        }
    }
}

private actor ConfirmationRemoteService: RemoteTransferService {
    let info: RemoteEntry?
    private(set) var mutations = 0
    init(info: RemoteEntry?) { self.info = info }
    func stat(_ path: String) async throws -> RemoteEntry? { info }
    func list(_ path: String) async throws -> [RemoteEntry] { [] }
    nonisolated var quarantine: FileQuarantineSource { .test }
    func read(_ path: String, to local: URL, quarantine: FileQuarantineSource) async throws { throw CancellationError() }
    func write(_ local: URL, to path: String) async throws -> RemoteFileTime { mutations += 1; throw CancellationError() }
    func mkdir(_ path: String) async throws { mutations += 1; throw CancellationError() }
    func rename(_ source: String, to destination: String, replace: Bool) async throws { mutations += 1; throw CancellationError() }
    func remove(_ path: String, directory: Bool) async throws { mutations += 1; throw CancellationError() }
}
