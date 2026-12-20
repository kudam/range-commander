import AppKit
import SwiftUI
import XCTest
@testable import RangeCommander

/// #227: Quick View shows the item under the cursor of the active panel in place of the other
/// panel. Model only: no `QLPreviewView` is created, and only disposable folders in the temporary
/// directory are used. No test touches the real Trash, Keychain, saved connections or servers.
@MainActor
final class QuickViewTests: XCTestCase {
    private struct Fixture {
        let model: AppModel
        let defaults: UserDefaults
        let left: URL
        let right: URL
        let file: URL
        let folder: URL
    }

    private func fixture(
        confirmCopyAndMove: Bool = false,
        fileClipboardPasteboard: NSPasteboard? = nil
    ) async throws -> Fixture {
        _ = NSApplication.shared
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RC227-\(UUID().uuidString)", isDirectory: true)
        let left = root.appendingPathComponent("left", isDirectory: true)
        let right = root.appendingPathComponent("right", isDirectory: true)
        let folder = left.appendingPathComponent("photos", isDirectory: true)
        for directory in [left, right, folder] {
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        }
        let file = left.appendingPathComponent("note.txt")
        try Data("quick view\n".utf8).write(to: file)
        try Data("a".utf8).write(to: right.appendingPathComponent("a.txt"))
        try Data("b".utf8).write(to: right.appendingPathComponent("b.txt"))
        let defaults = try isolatedTestDefaults().defaults
        defaults.set(confirmCopyAndMove, forKey: "confirmCopyAndMove")
        let ownedPasteboard: NSPasteboard?
        let pasteboard: NSPasteboard
        if let fileClipboardPasteboard {
            ownedPasteboard = nil
            pasteboard = fileClipboardPasteboard
        } else {
            let unique = NSPasteboard.withUniqueName()
            ownedPasteboard = unique
            pasteboard = unique
        }
        addTeardownBlock {
            ownedPasteboard?.releaseGlobally()
            try? FileManager.default.removeItem(at: root)
        }
        let model = AppModel(
            previewService: InertPreviewService(),
            userDefaults: defaults,
            fileClipboardPasteboard: pasteboard
        )
        model.leftPanel.navigate(to: left)
        model.rightPanel.navigate(to: right)
        try await waitForPanels(model)
        model.activate(.left)
        try select("note.txt", in: model.leftPanel)
        return Fixture(model: model, defaults: defaults, left: left, right: right, file: file, folder: folder)
    }

    private func waitForPanels(_ model: AppModel) async throws {
        for _ in 0..<500 where model.leftPanel.isLoading || model.rightPanel.isLoading {
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertFalse(model.leftPanel.isLoading || model.rightPanel.isLoading, "Panels did not load")
    }

    private func select(_ name: String, in panel: PanelModel) throws {
        panel.selection = [try XCTUnwrap(panel.entries.first { $0.name == name }, "Missing \(name)").id]
    }

    // MARK: Toggle

    func testQuickViewCommandTogglesPreviewInOtherPanelAndFollowsCursor() async throws {
        let f = try await fixture()
        let model = f.model
        let command = AppShortcuts.Command.quickView
        XCTAssertEqual(command.defaultShortcut, .init(.q, modifiers: .control))
        XCTAssertTrue(ShortcutSettingsGroups.all.contains { $0.key == "view" && $0.commands.contains(command) })
        XCTAssertNil(model.quickViewPanelID)

        XCTAssertTrue(model.canPerformMenuCommand(command))
        model.performMenuCommand(command)
        XCTAssertEqual(model.quickViewPanelID, .right, "The inactive panel shows the preview")
        XCTAssertEqual(model.activePanel, .left, "The active panel keeps the cursor")
        XCTAssertEqual(model.quickViewItem, .file(f.file.standardizedFileURL))

        try select("photos", in: model.leftPanel)
        XCTAssertEqual(model.quickViewItem, .folder(f.folder.standardizedFileURL))
        model.leftPanel.selection = []
        XCTAssertEqual(model.quickViewItem, .empty)
        XCTAssertEqual(model.quickViewPanelID, .right, "Moving the cursor keeps Quick View on")

        model.performMenuCommand(command)
        XCTAssertNil(model.quickViewPanelID, "The command again turns Quick View off")
    }

    func testEmptyFileShowsTheViewerEmptyMessageInsteadOfQuickLook() async throws {
        let f = try await fixture()
        let model = f.model
        let empty = f.left.appendingPathComponent("empty.txt")
        try Data().write(to: empty)
        model.leftPanel.refreshListing()
        try await waitForPanels(model)
        for _ in 0..<500 where !model.leftPanel.entries.contains(where: { $0.name == "empty.txt" }) {
            try await Task.sleep(for: .milliseconds(10))
        }

        try select("empty.txt", in: model.leftPanel)
        XCTAssertEqual(model.quickViewItem, .emptyFile(empty.standardizedFileURL), "#245: an empty file is not sent to Quick Look")
        try select("note.txt", in: model.leftPanel)
        XCTAssertEqual(model.quickViewItem, .file(f.file.standardizedFileURL))
        try select("photos", in: model.leftPanel)
        XCTAssertEqual(model.quickViewItem, .folder(f.folder.standardizedFileURL))
    }

    // MARK: Restore

    func testHiddenPanelIsUntouchedAndQuickViewIsNotRestoredAfterRestart() async throws {
        let f = try await fixture()
        let model = f.model
        model.activate(.right)
        model.createTab(in: .right)
        let secondTab = model.rightPanel
        secondTab.navigate(to: f.right)
        try await waitForPanels(model)
        try select("b.txt", in: secondTab)
        model.activate(.left)
        let tabIDs = model.tabs(for: .right).map(\.id)
        let selection = secondTab.selection

        model.performMenuCommand(.quickView)
        XCTAssertEqual(model.quickViewPanelID, .right)
        try select("photos", in: model.leftPanel)
        try select("note.txt", in: model.leftPanel)
        model.persistPanelSession()

        let restarted = AppModel(previewService: InertPreviewService(), userDefaults: f.defaults)
        XCTAssertNil(restarted.quickViewPanelID, "Quick View is never restored after a restart")

        model.performMenuCommand(.quickView)
        XCTAssertNil(model.quickViewPanelID)
        XCTAssertEqual(model.tabs(for: .right).map(\.id), tabIDs)
        XCTAssertTrue(model.rightPanel === secondTab, "The same tab comes back")
        XCTAssertEqual(secondTab.directory.standardizedFileURL, f.right.standardizedFileURL)
        XCTAssertEqual(secondTab.selection, selection)
        XCTAssertEqual(model.activePanel, .left)
    }

    // MARK: Ending Quick View

    func testTabEndsQuickViewAndActivatesTheOtherPanel() async throws {
        let f = try await fixture()
        let model = f.model
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 400, height: 300),
                              styleMask: [.titled], backing: .buffered, defer: false)
        let table = NSTableView()
        window.contentView?.addSubview(table)
        XCTAssertTrue(window.makeFirstResponder(table))
        let tabEvent = try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0,
            windowNumber: 0, context: nil, characters: "\t", charactersIgnoringModifiers: "\t",
            isARepeat: false, keyCode: 48
        ))

        model.performMenuCommand(.quickView)
        XCTAssertEqual(model.quickViewPanelID, .right)
        XCTAssertTrue(MainView.handleKeyEvent(tabEvent, model: model, keyWindow: window, toggleTerminal: {}))
        XCTAssertNil(model.quickViewPanelID, "Switching to the previewed panel ends Quick View")
        XCTAssertEqual(model.activePanel, .right)

        model.performMenuCommand(.quickView)
        XCTAssertEqual(model.quickViewPanelID, .left)
        model.activate(.left)
        XCTAssertNil(model.quickViewPanelID, "A click on the previewed panel ends Quick View too")
        XCTAssertEqual(model.activePanel, .left)
    }

    func testCopyShowsTheTargetPanelBeforeItsConfirmation() async throws {
        let f = try await fixture(confirmCopyAndMove: true)
        let model = f.model
        model.performMenuCommand(.quickView)
        XCTAssertEqual(model.quickViewPanelID, .right)
        var prompts = 0
        model.transferConfirmationPresenter = { prompt in
            prompts += 1
            XCTAssertNil(model.quickViewPanelID, "The target panel is shown again before F5 asks")
            XCTAssertEqual(prompt.destination.standardizedFileURL, f.right.standardizedFileURL)
            return nil
        }

        model.performFileCommand(.copy)
        XCTAssertEqual(prompts, 1, "F5 still asks as usual")
        XCTAssertNil(model.quickViewPanelID)
        XCTAssertEqual(model.activePanel, .left)
        XCTAssertNil(model.fileOperationTask)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.right.path).sorted(), ["a.txt", "b.txt"])
    }

    func testComparePanelsEndsQuickViewBeforeComparing() async throws {
        let f = try await fixture()
        let model = f.model
        model.performMenuCommand(.quickView)
        XCTAssertEqual(model.quickViewPanelID, .right)

        XCTAssertTrue(model.canPerformMenuCommand(.comparePanels))
        model.performMenuCommand(.comparePanels)
        XCTAssertNil(model.quickViewPanelID, "Compare Panels needs the other panel")
        let presentation = try XCTUnwrap(model.folderComparisonPresentation)
        XCTAssertEqual(presentation.snapshot.rightRoot.standardizedFileURL, f.right.standardizedFileURL)
        model.dismissFolderComparison()
    }

    // MARK: Drops onto the hidden panel (#232)

    private func finderFile(_ f: Fixture, named name: String) throws -> URL {
        let finder = f.left.deletingLastPathComponent().appendingPathComponent("finder", isDirectory: true)
        try FileManager.default.createDirectory(at: finder, withIntermediateDirectories: true)
        let file = finder.appendingPathComponent(name)
        try Data("from finder\n".utf8).write(to: file)
        return file
    }

    private func endpoint(_ model: AppModel, _ panelID: PanelID, _ directory: URL) -> FileTableDropEndpoint {
        FileTableDropEndpoint(panelID: panelID, tabID: model.activePanel(for: panelID).id,
                              directory: directory, capability: .localFilesystem)
    }

    private func waitForMutation(_ model: AppModel) async throws {
        for _ in 0..<500 where model.isMutationBusy { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(model.isMutationBusy, "The file operation did not finish")
    }

    func testDropsOntoThePanelHiddenByQuickViewAreRefusedByTheModel() async throws {
        let f = try await fixture()
        let model = f.model
        let external = try finderFile(f, named: "from-finder.txt")
        model.performMenuCommand(.quickView)
        XCTAssertEqual(model.quickViewPanelID, .right)
        let hidden = endpoint(model, .right, f.right)

        let externalRequest = try XCTUnwrap(ExternalFileDropPlanner.makeRequest(
            urls: [external], target: hidden, targetDirectory: f.right
        ))
        XCTAssertFalse(model.submitExternalFileDrop(externalRequest), "A Finder drop onto the hidden panel is refused")

        let source = InternalFileDropSource(panelID: .left, tabID: model.leftPanel.id, directory: f.left,
                                            capability: .localFilesystem, url: f.file,
                                            identity: try FileObjectIdentity.capture(at: f.file))
        // Without modifiers the drop between folders of one volume moves; Option copies.
        for modifiers in [FileDropModifiers(), FileDropModifiers(command: false, option: true)] {
            let request = try XCTUnwrap(FileDropPlanner.makeRequest(
                sources: [source], target: hidden, targetDirectory: f.right,
                modifiers: modifiers, sourceOperationMask: [.copy, .move]
            ))
            XCTAssertFalse(model.submitInternalFileDrop(request),
                           "A \(request.action) from the other panel onto the hidden panel is refused")
        }

        XCTAssertTrue(model.queuedFileOperations.isEmpty, "Nothing is queued")
        XCTAssertFalse(model.isMutationBusy, "Nothing runs")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.right.path).sorted(), ["a.txt", "b.txt"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.file.path), "The dragged file stays in place")
        XCTAssertTrue(FileManager.default.fileExists(atPath: external.path))
        XCTAssertEqual(model.quickViewPanelID, .right, "A refused drop leaves Quick View on")
    }

    func testDropsOntoTheVisiblePanelAndAfterQuickViewEndsWorkAsBefore() async throws {
        let f = try await fixture()
        let model = f.model
        model.performMenuCommand(.quickView)
        XCTAssertEqual(model.quickViewPanelID, .right)

        let ontoVisible = try finderFile(f, named: "onto-visible.txt")
        let visibleRequest = try XCTUnwrap(ExternalFileDropPlanner.makeRequest(
            urls: [ontoVisible], target: endpoint(model, .left, f.left), targetDirectory: f.left
        ))
        XCTAssertTrue(model.submitExternalFileDrop(visibleRequest), "The visible panel still accepts a drop")
        try await waitForMutation(model)
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.left.appendingPathComponent("onto-visible.txt").path))
        XCTAssertEqual(model.quickViewPanelID, .right)

        model.performMenuCommand(.quickView)
        XCTAssertNil(model.quickViewPanelID)
        let afterQuickView = try finderFile(f, named: "after-quick-view.txt")
        let externalRequest = try XCTUnwrap(ExternalFileDropPlanner.makeRequest(
            urls: [afterQuickView], target: endpoint(model, .right, f.right), targetDirectory: f.right
        ))
        XCTAssertTrue(model.submitExternalFileDrop(externalRequest), "The panel accepts drops again after Quick View ends")
        try await waitForMutation(model)
        let source = InternalFileDropSource(panelID: .left, tabID: model.leftPanel.id, directory: f.left,
                                            capability: .localFilesystem, url: f.file,
                                            identity: try FileObjectIdentity.capture(at: f.file))
        let internalRequest = try XCTUnwrap(FileDropPlanner.makeRequest(
            sources: [source], target: endpoint(model, .right, f.right), targetDirectory: f.right,
            modifiers: FileDropModifiers(command: false, option: true), sourceOperationMask: [.copy, .move]
        ))
        XCTAssertTrue(model.submitInternalFileDrop(internalRequest))
        try await waitForMutation(model)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.right.path).sorted(),
                       ["a.txt", "after-quick-view.txt", "b.txt", "note.txt"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.file.path), "Option copies and keeps the source")
    }

    func testTableGridAndBlankAreaDropValidationRefuseHiddenPanelWithoutMessagesAndResumeAfterQuickView() async throws {
        let f = try await fixture()
        let model = f.model
        let rightEndpoint = endpoint(model, .right, f.right)
        let token = InternalFileDragRegistry.register(InternalFileDropSource(
            panelID: .left, tabID: model.leftPanel.id, directory: f.left, capability: .localFilesystem,
            url: f.file, identity: try FileObjectIdentity.capture(at: f.file)
        ))
        let pasteboard = NSPasteboard.withUniqueName()
        addTeardownBlock {
            InternalFileDragRegistry.remove([token])
            pasteboard.releaseGlobally()
        }
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(token.uuidString, forType: InternalFileDragRegistry.pasteboardType)
        XCTAssertTrue(pasteboard.writeObjects([item]))

        var submitted: [InternalFileDropRequest] = []
        var messages: [String] = []
        var modifiers = FileDropModifiers()
        let tableConfig = FileTableView(
            entries: [],
            panelID: .right,
            selection: .constant([]),
            showsParentRow: false,
            parentRowSelected: false,
            quickSearchPreviewID: nil,
            isActive: false,
            exportCapability: .localFilesystem,
            dropEndpoint: rightEndpoint,
            acceptsDrops: model.acceptsFileDrop(on:),
            onInternalDrop: { submitted.append($0); return true },
            onExternalDropRejected: { messages.append($0) },
            colorScheme: .light,
            onActivate: {},
            onGoParent: {},
            onParentSelection: { _ in },
            onOpen: { _ in },
            sortOrder: .nameAscending,
            onSort: { _, _ in }
        )
        let coordinator = tableConfig.makeCoordinator()
        coordinator.dropModifiers = { modifiers }
        let gridCoordinator = FileIconGridView.Coordinator(tableConfig)
        gridCoordinator.bridge.dropModifiers = { modifiers }

        let table = NSTableView()
        table.dataSource = coordinator
        table.delegate = coordinator
        table.reloadData()
        let clipView = FileTableView.BlankAreaClipView()
        coordinator.configureBlankAreaDropTarget(clipView)
        let info = TestDraggingInfo(sourceOperationMask: [.copy, .move], pasteboard: pasteboard, sequenceNumber: 41)

        // Populate the validation cache while the panel is visible.
        XCTAssertEqual(coordinator.tableView(table, validateDrop: info, proposedRow: -1, proposedDropOperation: .on), .move)
        XCTAssertEqual(gridCoordinator.bridge.validateDrop(info, row: -1), .move)
        XCTAssertEqual(coordinator.validateBlankAreaDrop(info, endpoint: rightEndpoint), .move)

        // Turning Quick View on hides the right panel: every drop surface must refuse live, even mid-session.
        model.performMenuCommand(.quickView)
        XCTAssertEqual(model.quickViewPanelID, .right)

        XCTAssertEqual(coordinator.tableView(table, validateDrop: info, proposedRow: -1, proposedDropOperation: .on), [])
        XCTAssertFalse(coordinator.tableView(table, acceptDrop: info, row: -1, dropOperation: .on))
        XCTAssertEqual(coordinator.validateDrop(info, row: -1), [])
        XCTAssertFalse(coordinator.acceptDrop(info, row: -1))
        XCTAssertEqual(gridCoordinator.bridge.validateDrop(info, row: -1), [])
        XCTAssertFalse(gridCoordinator.bridge.acceptDrop(info, row: -1))
        XCTAssertEqual(coordinator.validateBlankAreaDrop(info, endpoint: rightEndpoint), [])
        XCTAssertFalse(coordinator.acceptBlankAreaDrop(info, endpoint: rightEndpoint))
        XCTAssertEqual(clipView.draggingEntered(info), [])
        XCTAssertEqual(clipView.draggingUpdated(info), [])
        XCTAssertFalse(clipView.prepareForDragOperation(info))
        XCTAssertFalse(clipView.performDragOperation(info))

        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(submitted.isEmpty, "No drop may be submitted while Quick View hides the panel")
        XCTAssertTrue(messages.isEmpty, "A refused drop on a hidden panel must not show an error alert")

        // Ending Quick View restores normal validation and acceptance on the same coordinator objects.
        model.performMenuCommand(.quickView)
        XCTAssertNil(model.quickViewPanelID)
        XCTAssertEqual(coordinator.tableView(table, validateDrop: info, proposedRow: -1, proposedDropOperation: .on), .move)
        modifiers = FileDropModifiers(command: false, option: true)
        XCTAssertEqual(coordinator.validateDrop(info, row: -1), .copy)
        XCTAssertEqual(gridCoordinator.bridge.validateDrop(info, row: -1), .copy)
        XCTAssertEqual(coordinator.validateBlankAreaDrop(info, endpoint: rightEndpoint), .copy)
        XCTAssertTrue(clipView.prepareForDragOperation(info))
        XCTAssertTrue(coordinator.tableView(table, acceptDrop: info, row: -1, dropOperation: .on))
        XCTAssertEqual(submitted.count, 1)
        XCTAssertEqual(submitted.first?.action, .copy)
        XCTAssertTrue(messages.isEmpty)
    }

    func testExternalDropValidationRefusesHiddenPanelEvenWhenReadOnlyWithoutCopyCursorOrMessage() async throws {
        let f = try await fixture()
        let model = f.model
        let external = try finderFile(f, named: "finder-drop.txt")
        let pasteboard = NSPasteboard.withUniqueName()
        addTeardownBlock { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([external as NSURL]))

        let localEndpoint = endpoint(model, .right, f.right)
        let archiveEndpoint = FileTableDropEndpoint(panelID: .right, tabID: model.rightPanel.id,
                                                    directory: f.right, capability: .unavailable)
        var accepted: [ExternalFileDropRequest] = []
        var messages: [String] = []
        let localCoordinator = FileTableView.Coordinator(
            entries: [],
            selection: [],
            selectionBinding: .constant([]),
            dropEndpoint: localEndpoint,
            acceptsDrops: model.acceptsFileDrop(on:),
            onExternalDrop: { accepted.append($0); return true },
            onExternalDropRejected: { messages.append($0) },
            onActivate: {},
            onOpen: { _ in }
        )
        localCoordinator.dropModifiers = { FileDropModifiers() }
        let archiveCoordinator = FileTableView.Coordinator(
            entries: [],
            selection: [],
            selectionBinding: .constant([]),
            dropEndpoint: archiveEndpoint,
            acceptsDrops: model.acceptsFileDrop(on:),
            onExternalDrop: { accepted.append($0); return true },
            onExternalDropRejected: { messages.append($0) },
            onActivate: {},
            onOpen: { _ in }
        )
        archiveCoordinator.dropModifiers = { FileDropModifiers() }

        let table = NSTableView()
        let info = TestDraggingInfo(sourceOperationMask: .copy, pasteboard: pasteboard, sequenceNumber: 52)
        model.performMenuCommand(.quickView)
        XCTAssertEqual(model.quickViewPanelID, .right)

        for (coordinator, ep) in [(localCoordinator, localEndpoint), (archiveCoordinator, archiveEndpoint)] {
            XCTAssertEqual(coordinator.tableView(table, validateDrop: info, proposedRow: -1, proposedDropOperation: .on), [],
                           "Hidden panel must never return .copy for an external Finder drag")
            XCTAssertFalse(coordinator.tableView(table, acceptDrop: info, row: -1, dropOperation: .on))
            XCTAssertEqual(coordinator.validateDrop(info, row: -1), [])
            XCTAssertFalse(coordinator.acceptDrop(info, row: -1))
            XCTAssertEqual(coordinator.validateBlankAreaDrop(info, endpoint: ep), [])
            XCTAssertFalse(coordinator.acceptBlankAreaDrop(info, endpoint: ep))
        }
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertTrue(accepted.isEmpty)
        XCTAssertTrue(messages.isEmpty, "Hidden panel refusal must not trigger drop.invalidDestination")

        // The visible left panel still validates and accepts external drops while Quick View hides the right panel.
        let leftEndpoint = endpoint(model, .left, f.left)
        let leftCoordinator = FileTableView.Coordinator(
            entries: [],
            selection: [],
            selectionBinding: .constant([]),
            dropEndpoint: leftEndpoint,
            acceptsDrops: model.acceptsFileDrop(on:),
            onExternalDrop: { accepted.append($0); return true },
            onExternalDropRejected: { messages.append($0) },
            onActivate: {},
            onOpen: { _ in }
        )
        leftCoordinator.dropModifiers = { FileDropModifiers() }
        XCTAssertEqual(leftCoordinator.tableView(table, validateDrop: info, proposedRow: -1, proposedDropOperation: .on), .copy)
        XCTAssertTrue(leftCoordinator.tableView(table, acceptDrop: info, row: -1, dropOperation: .on))
        XCTAssertEqual(accepted.count, 1)

        // Ending Quick View restores normal external drop acceptance on the right panel.
        model.performMenuCommand(.quickView)
        XCTAssertNil(model.quickViewPanelID)
        XCTAssertEqual(localCoordinator.tableView(table, validateDrop: info, proposedRow: -1, proposedDropOperation: .on), .copy)
        XCTAssertTrue(localCoordinator.tableView(table, acceptDrop: info, row: -1, dropOperation: .on))
        XCTAssertEqual(accepted.count, 2)
    }

    func testTabStripDropHostingViewRefusesHiddenPanelAndResumesAfterQuickView() async throws {
        let f = try await fixture()
        let model = f.model
        let external = try finderFile(f, named: "tab-drop.txt")
        let pasteboard = NSPasteboard.withUniqueName()
        addTeardownBlock { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([external as NSURL]))

        var rightAccepted: [ExternalFileDropRequest] = []
        var rightHoverStates: [Bool] = []
        let rightTab = PanelTabDropHostingView(rootView: AnyView(EmptyView()))
        rightTab.update(
            endpoint: endpoint(model, .right, f.right),
            acceptsDrops: model.acceptsFileDrop(on:),
            onExternalDrop: { rightAccepted.append($0); return true },
            onHover: { rightHoverStates.append($0) }
        )
        rightTab.dropModifiers = { FileDropModifiers() }

        var leftAccepted: [ExternalFileDropRequest] = []
        let leftTab = PanelTabDropHostingView(rootView: AnyView(EmptyView()))
        leftTab.update(
            endpoint: endpoint(model, .left, f.left),
            acceptsDrops: model.acceptsFileDrop(on:),
            onExternalDrop: { leftAccepted.append($0); return true },
            onHover: { _ in }
        )
        leftTab.dropModifiers = { FileDropModifiers() }

        let info = TestDraggingInfo(sourceOperationMask: .copy, pasteboard: pasteboard, sequenceNumber: 63)

        // Populate tab validation cache while visible, then hide the right panel with Quick View.
        XCTAssertEqual(rightTab.draggingEntered(info), .copy)
        rightHoverStates.removeAll()

        model.performMenuCommand(.quickView)
        XCTAssertEqual(model.quickViewPanelID, .right)

        XCTAssertEqual(rightTab.draggingEntered(info), [])
        XCTAssertEqual(rightTab.draggingUpdated(info), [])
        XCTAssertFalse(rightTab.prepareForDragOperation(info))
        XCTAssertFalse(rightTab.performDragOperation(info))
        XCTAssertTrue(rightAccepted.isEmpty)
        XCTAssertFalse(rightHoverStates.contains(true), "Hidden tab must not highlight as a drop target")

        // Visible panel's tab still accepts drops while Quick View is active.
        XCTAssertEqual(leftTab.draggingEntered(info), .copy)
        XCTAssertTrue(leftTab.prepareForDragOperation(info))
        XCTAssertTrue(leftTab.performDragOperation(info))
        XCTAssertEqual(leftAccepted.count, 1)

        // After Quick View ends, the right panel's tab accepts drops again.
        model.performMenuCommand(.quickView)
        XCTAssertNil(model.quickViewPanelID)
        XCTAssertEqual(rightTab.draggingEntered(info), .copy)
        XCTAssertEqual(rightTab.draggingUpdated(info), .copy)
        XCTAssertTrue(rightTab.prepareForDragOperation(info))
        XCTAssertTrue(rightTab.performDragOperation(info))
        XCTAssertEqual(rightAccepted.count, 1)
    }

    func testPasteClipboardIntoHiddenPanelIsRefusedAndWorksAfterQuickViewEnds() async throws {
        let pasteboard = NSPasteboard.withUniqueName()
        addTeardownBlock { pasteboard.releaseGlobally() }
        let f = try await fixture(fileClipboardPasteboard: pasteboard)
        let model = f.model
        try FileClipboard.copy([f.file], to: pasteboard)
        XCTAssertTrue(model.hasFileClipboardContents)

        model.performMenuCommand(.quickView)
        XCTAssertEqual(model.quickViewPanelID, .right)

        // Each refused paste is checked before the next one, so that without the fix the test fails
        // instead of waiting on a name conflict between an accepted copy and an accepted move.
        for moveHere in [false, true] {
            model.pasteClipboard(in: .right, moveHere: moveHere)
            let refused = model.queuedFileOperations.isEmpty && !model.isMutationBusy
            XCTAssertTrue(refused, "Nothing is queued or runs when pasting into the hidden panel (move: \(moveHere))")
            guard refused else {
                try await waitForMutation(model)
                return
            }
        }
        XCTAssertNil(model.errorMessage, "Refusing paste into the hidden panel shows no error")
        XCTAssertEqual(model.quickViewPanelID, .right, "Refused paste leaves Quick View on")
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.right.path).sorted(), ["a.txt", "b.txt"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.file.path))

        model.performMenuCommand(.quickView)
        XCTAssertNil(model.quickViewPanelID)
        model.pasteClipboard(in: .right)
        try await waitForMutation(model)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: f.right.path).sorted(),
                       ["a.txt", "b.txt", "note.txt"])
        XCTAssertTrue(FileManager.default.fileExists(atPath: f.file.path))
    }
}
