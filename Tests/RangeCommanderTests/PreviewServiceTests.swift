import Foundation
import XCTest
@testable import RangeCommander

final class PreviewServiceTests: XCTestCase {
    func testPreviewItemPreservesURLAndDisplayName() throws {
        let url = try ownedTemporaryDirectory().appendingPathComponent("preview.txt")
        try Data("preview".utf8).write(to: url)
        defer { try? FileManager.default.removeItem(at: url) }

        let entry = try FileEntry(url: url)
        let item = QuickLookPreviewItem(entry: entry)

        XCTAssertEqual(item.previewItemURL, entry.url)
        XCTAssertEqual(item.previewItemTitle, "preview.txt")
    }

    @MainActor
    func testEmptyPreviewSelectionIsQuietNoOp() {
        let service = QuickLookPreviewService()

        service.show(items: [], from: .left)

        XCTAssertNil(service.lastError)
        XCTAssertNil(service.activePanel)
    }

    @MainActor
    func testDirectoriesDoNotOpenPreviewPanel() throws {
        let directory = try ownedTemporaryDirectory()
            .appendingPathComponent("preview-directory", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }

        let entry = try FileEntry(url: directory)
        let service = QuickLookPreviewService()

        service.show(items: [entry], from: .left)

        XCTAssertEqual(service.lastError, .noPreviewableSelection)
        XCTAssertNil(service.activePanel)
    }

    func testSelectionKeepsVisibleOrderAndFiltersDirectoriesSymlinksAndRemoteURLs() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("quick-look-selection-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }

        let second = root.appendingPathComponent("second.txt")
        let directory = root.appendingPathComponent("folder", isDirectory: true)
        let first = root.appendingPathComponent("first.txt")
        let link = root.appendingPathComponent("link.txt")
        try Data("2".utf8).write(to: second)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data("1".utf8).write(to: first)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: first)

        let entries = try [FileEntry(url: second), FileEntry(url: directory), FileEntry(url: first), FileEntry(url: link)]
        let selection = Set(entries.map(\.id))

        XCTAssertEqual(
            QuickLookSelection.regularLocalFiles(in: entries, selection: selection, isRemote: false).map(\.name),
            ["second.txt", "first.txt"]
        )
        XCTAssertTrue(QuickLookSelection.regularLocalFiles(in: entries, selection: selection, isRemote: true).isEmpty)
    }

    func testQuickLookShortcutIsCommandYOnly() {
        XCTAssertTrue(QuickLookKeyboardShortcut.matches(keyCode: 16, modifiers: .command))
        XCTAssertFalse(QuickLookKeyboardShortcut.matches(keyCode: 16, modifiers: []))
        XCTAssertFalse(QuickLookKeyboardShortcut.matches(keyCode: 16, modifiers: [.command, .shift]))
        XCTAssertFalse(QuickLookKeyboardShortcut.matches(keyCode: 16, modifiers: [.command, .option]))
        XCTAssertFalse(QuickLookKeyboardShortcut.matches(keyCode: 99, modifiers: .command))
    }

    @MainActor
    func testPreviewScopeLeaseStopsOnlyScopesItSuccessfullyOpenedAndIsIdempotent() throws {
        let root = try ownedTemporaryDirectory()
        let opened = root.appendingPathComponent("preview-opened")
        let alreadyOwned = root.appendingPathComponent("preview-already-owned")
        var stopped: [URL] = []
        let lease = PreviewSecurityScopeLease(
            startAccessing: { $0 == opened },
            stopAccessing: { stopped.append($0) }
        )

        lease.beginAccessing(opened)
        lease.beginAccessing(alreadyOwned)
        lease.close()
        lease.close()

        XCTAssertEqual(stopped, [opened])
        XCTAssertTrue(lease.scopedURLs.isEmpty)
    }

    @MainActor
    func testQuickLookActionUsesRequestedPanelAndPreservesSelectionAndActivePanel() async throws {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("quick-look-panel-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: directory) }
        let file = directory.appendingPathComponent("right.txt")
        try Data("right".utf8).write(to: file)

        let service = RecordingPreviewService()
        let model = AppModel(previewService: service, userDefaults: isolatedSessionDefaults())
        model.rightPanel.navigate(to: directory)
        for _ in 0..<200 where model.rightPanel.isLoading {
            try await Task.sleep(for: .milliseconds(10))
        }
        let entry = try XCTUnwrap(model.rightPanel.entries.first { $0.url == file })
        model.rightPanel.selection = [entry.id]
        model.activePanel = .left

        model.quickLookSelection(in: .right)

        XCTAssertEqual(service.requestedPanel, .right)
        XCTAssertEqual(service.requestedItems, [entry])
        XCTAssertEqual(model.activePanel, .left)
        XCTAssertEqual(model.rightPanel.selection, [entry.id])
    }

    @MainActor
    func testQuickLookShortcutIsQuietForEmptyRemoteAndDirectorySelections() async throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("quick-look-unavailable-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: false)
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)

        let service = RecordingPreviewService()
        let model = AppModel(previewService: service, userDefaults: isolatedSessionDefaults())
        model.rightPanel.navigate(to: root)
        try await waitForPanel(model.rightPanel)
        model.activePanel = .right

        model.rightPanel.selection = []
        XCTAssertFalse(model.handleQuickLookShortcut(in: .right))
        XCTAssertFalse(model.canQuickLookSelection(in: .right))
        XCTAssertNil(model.errorMessage)

        let folderEntry = try XCTUnwrap(model.rightPanel.entries.first { $0.url == directory })
        model.rightPanel.selection = [folderEntry.id]
        XCTAssertFalse(model.handleQuickLookShortcut(in: .right))
        XCTAssertFalse(model.canQuickLookSelection(in: .right))
        XCTAssertNil(model.errorMessage)

        let location = try RemoteLocation(scheme: .ftp, host: "quick-look.example.test")
        model.rightPanel.attachFTPReadOnly(
            service: FTPConnectionService(backend: UnavailableFTPTransportBackend()),
            location: location,
            session: RemoteSession(location: location),
            initialEntries: [RemoteEntry(name: "remote.txt", isDirectory: false, size: 1, modified: nil)]
        )
        let remoteEntry = try XCTUnwrap(model.rightPanel.entries.first)
        model.rightPanel.selection = [remoteEntry.id]
        XCTAssertFalse(model.handleQuickLookShortcut(in: .right))
        XCTAssertFalse(model.canQuickLookSelection(in: .right))
        XCTAssertNil(model.errorMessage)

        XCTAssertNil(service.requestedPanel)
        XCTAssertTrue(service.requestedItems.isEmpty)
    }

    @MainActor
    func testAppModelDoesNotReportEmptyPreviewSelection() {
        let service = RecordingPreviewService()
        let model = AppModel(previewService: service, userDefaults: isolatedSessionDefaults())

        model.activate(.right)
        model.previewSelection()

        XCTAssertNil(service.requestedPanel)
        XCTAssertTrue(service.requestedItems.isEmpty)
        XCTAssertNil(model.errorMessage)
    }

    private func isolatedSessionDefaults() -> UserDefaults {
        let defaults = try! isolatedTestDefaults().defaults
        return defaults
    }

    @MainActor
    private func waitForPanel(_ panel: PanelModel) async throws {
        for _ in 0..<200 {
            if !panel.isLoading { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTFail("Panel did not finish loading")
    }
}

@MainActor
private final class RecordingPreviewService: PreviewService {
    private(set) var requestedItems: [FileEntry] = []
    private(set) var requestedPanel: PanelID?
    private(set) var lastError: PreviewServiceError?

    func show(items: [FileEntry], from panel: PanelID) {
        requestedItems = items
        requestedPanel = panel
        lastError = items.isEmpty ? .noPreviewableSelection : nil
    }

    func close() { }
}
