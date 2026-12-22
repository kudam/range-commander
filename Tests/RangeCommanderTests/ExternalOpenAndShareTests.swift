import AppKit
import XCTest
@testable import RangeCommander

/// #205: folders opened from outside the app (Dock, Finder Open With, `open -a`) and Share….
/// Open events are delivered by calling the handlers directly; no test shows a sharing picker,
/// invokes a sharing service or touches the clipboard.
@MainActor
final class ExternalOpenAndShareTests: XCTestCase {
    // MARK: Info.plist

    func testInfoPlistDeclaresFoldersAsAlternateViewer() throws {
        let plistURL = URL(fileURLWithPath: #filePath)
            .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent("Resources/Info.plist")
        let raw = try PropertyListSerialization.propertyList(from: Data(contentsOf: plistURL), format: nil)
        let types = try XCTUnwrap((raw as? [String: Any])?["CFBundleDocumentTypes"] as? [[String: Any]])
        let folder = try XCTUnwrap(types.first { ($0["LSItemContentTypes"] as? [String])?.contains("public.folder") == true })
        XCTAssertEqual(folder["CFBundleTypeRole"] as? String, "Viewer")
        XCTAssertEqual(folder["LSHandlerRank"] as? String, "Alternate", "The app must never become the default folder handler")
        XCTAssertEqual(types.count, 1, "Only folders are declared")
    }

    // MARK: Open from outside, running app

    func testFolderOpensInActiveTabOfActivePanel() async throws {
        let (model, root) = try makeModel()
        let target = try makeFolder("target", in: root)
        model.activate(.right)
        let right = model.rightPanel
        let leftDirectory = model.leftPanel.directory
        model.requestExternalOpen([target])
        try await waitUntil("right panel opens the folder") { right.directory.path == target.path && !right.isLoading }
        XCTAssertTrue(model.rightPanel === right, "A local tab is navigated in place")
        XCTAssertEqual(model.tabs(for: .right).count, 1)
        XCTAssertEqual(model.leftPanel.directory, leftDirectory)
        XCTAssertNil(model.errorMessage)
    }

    func testFileOpensItsParentFolderAndSelectsIt() async throws {
        let (model, root) = try makeModel()
        let folder = try makeFolder("parent", in: root)
        let file = folder.appendingPathComponent("chosen.txt")
        try Data("x".utf8).write(to: file)
        try Data("y".utf8).write(to: folder.appendingPathComponent("other.txt"))
        let panel = model.active
        model.requestExternalOpen([file])
        try await waitUntil("parent opens with the file selected") {
            panel.directory.path == folder.path && !panel.isLoading && !panel.selection.isEmpty
        }
        XCTAssertEqual(panel.selectedEntries.map(\.name), ["chosen.txt"])
    }

    func testFileInCurrentFolderReplacesSelection() async throws {
        let (model, root) = try makeModel()
        let first = root.appendingPathComponent("first.txt")
        let second = root.appendingPathComponent("second.txt")
        try Data("1".utf8).write(to: first)
        try Data("2".utf8).write(to: second)
        let panel = model.active
        panel.navigate(to: root)
        try await waitUntil("root loads") { panel.directory.path == root.path && !panel.isLoading }
        panel.selection = [try XCTUnwrap(panel.entries.first { $0.name == "first.txt" }).id]
        model.requestExternalOpen([second])
        try await waitUntil("second is selected") { panel.selectedEntries.map(\.name) == ["second.txt"] }
    }

    func testNonFileURLIsRefusedWithMessageAndNothingChanges() async throws {
        let (model, _) = try makeModel()
        let panel = model.active
        let directory = panel.directory
        model.requestExternalOpen([try XCTUnwrap(URL(string: "https://example.com/folder"))])
        try await waitUntil("refusal message") { model.errorMessage != nil }
        XCTAssertEqual(model.errorMessage, L10n.string("externalOpen.unsupported"))
        XCTAssertEqual(panel.directory, directory)
        XCTAssertEqual(model.tabs(for: model.activePanel).count, 1)
    }

    func testNonFileURLBesideAnAcceptedFolderIsIgnoredWithoutMessage() async throws {
        let (model, root) = try makeModel()
        let target = try makeFolder("target", in: root)
        let panel = model.active
        model.requestExternalOpen([try XCTUnwrap(URL(string: "ftp://example.com/x")), target])
        try await waitUntil("folder opens") { panel.directory.path == target.path && !panel.isLoading }
        XCTAssertNil(model.errorMessage)
    }

    func testMissingPathReportsAnError() async throws {
        let (model, root) = try makeModel()
        let panel = model.active
        let directory = panel.directory
        let missing = root.appendingPathComponent("missing", isDirectory: true)
        model.requestExternalOpen([missing])
        try await waitUntil("error message") { model.errorMessage != nil }
        XCTAssertEqual(model.errorMessage, L10n.string("externalOpen.missing", missing.path))
        XCTAssertEqual(panel.directory, directory)
    }

    func testSeveralFoldersOpenFirstInPlaceAndOthersInNewTabs() async throws {
        let (model, root) = try makeModel()
        let first = try makeFolder("first", in: root)
        let second = try makeFolder("second", in: root)
        let original = model.active
        model.requestExternalOpen([first, second])
        try await waitUntil("two tabs") { model.tabs(for: .left).count == 2 }
        try await waitUntil("both load") { model.tabs(for: .left).allSatisfy { !$0.isLoading } }
        XCTAssertTrue(model.tabs(for: .left)[0] === original)
        XCTAssertEqual(original.directory.path, first.path)
        XCTAssertEqual(model.tabs(for: .left)[1].directory.path, second.path)
        XCTAssertTrue(model.active === model.tabs(for: .left)[1])
    }

    func testArchiveTabIsKeptAndFolderOpensInNewLocalTab() async throws {
        let (model, root) = try makeModel()
        let inside = root.appendingPathComponent("inside.txt")
        try Data("inside".utf8).write(to: inside)
        let archive = root.appendingPathComponent("fixture.zip")
        _ = try await SystemArchiveService().createArchive([inside], format: .zip, destination: archive)
        let target = try makeFolder("target", in: root)
        let archiveTab = model.active
        try await openArchive(archive, in: archiveTab)
        let address = archiveTab.currentNavigationAddress
        model.requestExternalOpen([target])
        try await waitUntil("new tab") { model.tabs(for: .left).count == 2 }
        let newTab = model.active
        XCTAssertFalse(newTab === archiveTab)
        try await waitUntil("new tab loads") { !newTab.isLoading }
        XCTAssertEqual(newTab.directory.path, target.path)
        XCTAssertTrue(archiveTab.isBrowsingArchive)
        XCTAssertEqual(archiveTab.currentNavigationAddress, address)
    }

    func testFTPTabIsKeptAndFolderOpensInNewLocalTab() async throws {
        let (model, root) = try makeModel()
        let target = try makeFolder("target", in: root)
        let remoteTab = model.active
        attachFTP(to: remoteTab)
        let remoteDirectory = remoteTab.directory
        model.requestExternalOpen([target])
        try await waitUntil("new tab") { model.tabs(for: .left).count == 2 }
        let newTab = model.active
        XCTAssertFalse(newTab === remoteTab)
        try await waitUntil("new tab loads") { !newTab.isLoading }
        XCTAssertEqual(newTab.directory.path, target.path)
        XCTAssertTrue(remoteTab.isFTPRemote)
        XCTAssertEqual(remoteTab.directory, remoteDirectory)
    }

    func testRequestWhileSheetIsOpenWaitsAndIsAppliedAfterwards() async throws {
        let (model, root) = try makeModel()
        let target = try makeFolder("target", in: root)
        let panel = model.active
        let directory = panel.directory
        model.showSearchSheet = true
        model.requestExternalOpen([target])
        XCTAssertTrue(model.resumeExternalOpen(), "The request is kept while the sheet is open")
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertEqual(panel.directory, directory)
        XCTAssertNil(model.errorMessage, "No alert is stacked over the sheet")

        model.showSearchSheet = false
        model.resumeExternalOpen()
        try await waitUntil("folder opens after the sheet closed") { panel.directory.path == target.path && !panel.isLoading }
        XCTAssertFalse(model.resumeExternalOpen(), "Nothing is left waiting")
    }

    func testRequestWhileAppModalWindowIsOpenWaits() async throws {
        let (model, root) = try makeModel()
        let target = try makeFolder("target", in: root)
        let panel = model.active
        let directory = panel.directory
        model.requestExternalOpen([target], modalWindowOpen: true)
        XCTAssertTrue(model.resumeExternalOpen(modalWindowOpen: true))
        XCTAssertEqual(panel.directory, directory)
        model.resumeExternalOpen(modalWindowOpen: false)
        try await waitUntil("folder opens") { panel.directory.path == target.path && !panel.isLoading }
    }

    func testRequestWaitsWhileFolderComparisonOrMirrorRecoveryIsOpen() async throws {
        let (model, root) = try makeModel()
        let panel = model.active
        let directory = panel.directory
        let comparison = FolderComparisonPresentation(
            id: UUID(),
            snapshot: FolderComparisonSnapshot(leftTabID: UUID(), leftRoot: root, rightTabID: UUID(), rightRoot: root),
            status: .scanning(nil))
        var identity = stat()
        XCTAssertEqual(lstat(root.path, &identity), 0)
        let journalIdentity = FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(identity))
        let journal = FolderMirrorJournal(version: 1, id: UUID(), sourceRoot: root, destinationRoot: root,
                                          stagingRoot: root.appendingPathComponent("stage"), stagingIdentity: journalIdentity,
                                          destinationIdentity: journalIdentity, phase: .active, operations: [])
        let sheets: [(String, (AppModel) -> Void, (AppModel) -> Void)] = [
            ("Compare Folders", { $0.folderComparisonPresentation = comparison }, { $0.folderComparisonPresentation = nil }),
            ("mirror recovery", { $0.mirrorRecoveryJournal = journal }, { $0.mirrorRecoveryJournal = nil }),
            ("replaced originals", { $0.replacedOriginalsPresentation = ReplacedOriginalsPresentation(originals: []) },
             { $0.replacedOriginalsPresentation = nil }),
        ]
        for (index, (name, open, close)) in sheets.enumerated() {
            let target = try makeFolder("target-\(index)", in: root)
            let missing = root.appendingPathComponent("missing-\(index)", isDirectory: true)
            open(model)
            model.requestExternalOpen([target, missing])
            try await Task.sleep(for: .milliseconds(150))
            XCTAssertTrue(model.resumeExternalOpen(), "\(name): the request is kept while the sheet is open")
            XCTAssertEqual(panel.directory, directory, "\(name): the panel under the sheet is not navigated")
            XCTAssertNil(model.errorMessage, "\(name): no alert is stacked over the sheet")

            close(model)
            model.resumeExternalOpen()
            try await waitUntil("\(name): folder opens after the sheet closed") {
                panel.directory.path == target.path && !panel.isLoading && model.errorMessage != nil
            }
            model.errorMessage = nil
            panel.navigate(to: directory)
            try await waitUntil("\(name): back to the start") { panel.directory == directory && !panel.isLoading }
        }
    }

    func testQueuedRequestWaitsForAppModalWindowAfterThePreviousOneFinishes() async throws {
        let (model, root) = try makeModel()
        let first = try makeFolder("first", in: root)
        let second = try makeFolder("second", in: root)
        var modalWindowOpen = false
        model.isAppModalWindowOpen = { modalWindowOpen }
        model.requestExternalOpen([first])
        model.requestExternalOpen([second])
        modalWindowOpen = true
        let panel = model.active
        let start = panel.directory
        try await waitUntil("first request finishes") {
            model.externalOpenTask == nil && panel.directory != start && !panel.isLoading
        }
        try await Task.sleep(for: .milliseconds(150))
        XCTAssertEqual(panel.directory.path, first.path, "The second request waits for the modal window")
        XCTAssertTrue(model.resumeExternalOpen(modalWindowOpen: true), "The second request is still waiting")

        modalWindowOpen = false
        model.resumeExternalOpen()
        try await waitUntil("second folder opens") { panel.directory.path == second.path && !panel.isLoading }
    }

    // MARK: Cold launch

    func testColdLaunchRequestOpensNewTabAfterRestoreAndKeepsSavedTabs() async throws {
        let root = try temporaryDirectory()
        let defaults = isolatedDefaults()
        let savedLeftA = try makeFolder("leftA", in: root)
        let savedLeftB = try makeFolder("leftB", in: root)
        let savedRight = try makeFolder("right", in: root)
        let requested = try makeFolder("requested", in: root)
        do {
            let previous = AppModel(userDefaults: defaults)
            previous.leftPanel.navigate(to: savedLeftA)
            previous.createTab(in: .left)
            previous.leftPanel.navigate(to: savedLeftB)
            previous.rightPanel.navigate(to: savedRight)
            previous.activate(.left)
            try await waitUntil("previous session loads") {
                (previous.leftTabs + previous.rightTabs).allSatisfy { !$0.isLoading }
            }
            previous.persistPanelSession()
        }

        // The open event arrives before the main window has given the delegate its model.
        let delegate = AppQuitDelegate()
        delegate.application(NSApplication.shared, open: [requested])
        let model = AppModel(userDefaults: defaults)
        delegate.model = model

        try await waitUntil("requested folder opens in a new tab") { model.tabs(for: .left).count == 3 }
        let leftPaths = model.tabs(for: .left).map(\.directory.path)
        XCTAssertEqual(leftPaths, [savedLeftA.path, savedLeftB.path, requested.path])
        XCTAssertTrue(model.active === model.tabs(for: .left)[2])
        XCTAssertEqual(model.activePanel, .left)
        XCTAssertEqual(model.tabs(for: .right).map(\.directory.path), [savedRight.path])
        try await waitUntil("new tab loads") { !model.active.isLoading }

        let restored = AppModel(userDefaults: defaults)
        XCTAssertEqual(restored.tabs(for: .left).map(\.directory.path), [savedLeftA.path, savedLeftB.path, requested.path])
        XCTAssertEqual(restored.activePanel(for: .left).directory.path, requested.path)
        XCTAssertEqual(restored.tabs(for: .right).map(\.directory.path), [savedRight.path])
    }

    func testOpenEventForRunningModelIsDeliveredImmediately() async throws {
        let (model, root) = try makeModel()
        let target = try makeFolder("target", in: root)
        let delegate = AppQuitDelegate()
        delegate.hasModalWindow = { false }
        delegate.model = model
        let panel = model.active
        delegate.application(NSApplication.shared, open: [target])
        try await waitUntil("folder opens in place") { panel.directory.path == target.path && !panel.isLoading }
        XCTAssertEqual(model.tabs(for: model.activePanel).count, 1)
    }

    // MARK: Share…

    func testShareAvailabilityMatrixAndPresentedURLs() async throws {
        let (model, root) = try makeModel()
        let a = root.appendingPathComponent("a.txt")
        let b = root.appendingPathComponent("b.txt")
        try Data("a".utf8).write(to: a)
        try Data("b".utf8).write(to: b)
        var presented: [[URL]] = []
        model.sharePresenter = { urls, _ in presented.append(urls) }
        let panel = model.active
        panel.navigate(to: root)
        try await waitUntil("root loads") { panel.directory.path == root.path && !panel.isLoading }

        XCTAssertFalse(model.canShareSelection(in: panel), "No selection")
        model.shareSelection(in: panel, panelID: .left)
        XCTAssertTrue(presented.isEmpty)

        panel.selection = Set(panel.entries.map(\.id))
        XCTAssertTrue(model.canShareSelection(in: panel))
        model.showSearchSheet = true
        XCTAssertFalse(model.canShareSelection(in: panel), "A sheet is open")
        model.shareSelection(in: panel, panelID: .left)
        XCTAssertTrue(presented.isEmpty)
        model.showSearchSheet = false
        model.folderComparisonPresentation = FolderComparisonPresentation(
            id: UUID(),
            snapshot: FolderComparisonSnapshot(leftTabID: UUID(), leftRoot: root, rightTabID: UUID(), rightRoot: root),
            status: .scanning(nil))
        XCTAssertFalse(model.canShareSelection(in: panel), "Compare Folders is open")
        model.folderComparisonPresentation = nil

        model.shareSelection(in: panel, panelID: .left)
        XCTAssertEqual(presented.count, 1)
        XCTAssertEqual(presented.first?.map(\.path).sorted(), [a.path, b.path])
        XCTAssertTrue(presented.first?.allSatisfy(\.isFileURL) == true)
    }

    func testShareIsUnavailableInArchiveFTPAndSFTPPanels() async throws {
        let (model, root) = try makeModel()
        let inside = root.appendingPathComponent("inside.txt")
        try Data("inside".utf8).write(to: inside)
        let archive = root.appendingPathComponent("fixture.zip")
        _ = try await SystemArchiveService().createArchive([inside], format: .zip, destination: archive)
        var presented = 0
        model.sharePresenter = { _, _ in presented += 1 }

        let archiveTab = model.leftPanel
        try await openArchive(archive, in: archiveTab)
        archiveTab.archiveSelection = Set(archiveTab.archiveBrowser?.items.map(\.path) ?? [])
        archiveTab.selection = Set(archiveTab.entries.map(\.id))
        XCTAssertFalse(model.canShareSelection(in: archiveTab))
        model.shareSelection(in: archiveTab, panelID: .left)

        let ftpTab = model.rightPanel
        attachFTP(to: ftpTab)
        ftpTab.selection = [try XCTUnwrap(ftpTab.entries.first?.id)]
        XCTAssertFalse(ftpTab.selectedEntries.isEmpty)
        XCTAssertFalse(model.canShareSelection(in: ftpTab))
        model.shareSelection(in: ftpTab, panelID: .right)

        model.createTab(in: .right)
        let sftpTab = model.rightPanel
        let location = try RemoteLocation(scheme: .sftp, host: "127.0.0.1", port: 9, path: "/")
        sftpTab.attachSFTP(service: SFTPConnectionService(quarantine: .test), location: location)
        XCTAssertTrue(sftpTab.isSFTPRemote)
        XCTAssertFalse(model.canShareSelection(in: sftpTab))
        model.shareSelection(in: sftpTab, panelID: .right)

        XCTAssertEqual(presented, 0)
    }

    // MARK: Helpers

    private func makeModel() throws -> (AppModel, URL) {
        let model = AppModel(userDefaults: isolatedDefaults())
        return (model, try temporaryDirectory())
    }

    private func openArchive(_ archive: URL, in panel: PanelModel) async throws {
        panel.navigate(to: archive.deletingLastPathComponent())
        try await waitUntil("archive folder loads") { !panel.isLoading }
        panel.enterArchive(at: archive)
        try await waitUntil("archive opens") {
            panel.isBrowsingArchive && panel.archiveBrowser?.isLoading == false && !panel.isLoading
        }
    }

    private func attachFTP(to panel: PanelModel) {
        let location = try! RemoteLocation(scheme: .ftps, host: "share.example.test")
        panel.attachFTPReadOnly(
            service: FTPConnectionService(backend: UnavailableFTPTransportBackend()),
            location: location,
            session: RemoteSession(location: location),
            initialEntries: [RemoteEntry(name: "remote.txt", isDirectory: false, size: 1, modified: nil)]
        )
    }

    private func makeFolder(_ name: String, in root: URL) throws -> URL {
        let url = root.appendingPathComponent(name, isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        return url
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RangeCommanderExternalOpen-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func isolatedDefaults() -> UserDefaults {
        let defaults = try! isolatedTestDefaults().defaults
        return defaults
    }
}
