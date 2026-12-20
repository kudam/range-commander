@preconcurrency import AppKit
import Foundation
import SwiftUI
import XCTest
@testable import RangeCommander

/// Menu enablement and drag validation must not read the disk on every menu rebuild or pointer
/// move (#187). Only disposable fixtures are used; drags go through the coordinator callbacks,
/// never through mouse or drag events.
extension RangeCommanderTests {
    // MARK: Command enablement

    func testDuplicateEnablementNeverListsTheFolderAndInvocationExplainsAFailure() async throws {
        let root = try temporaryDirectory()
        try Data("report".utf8).write(to: root.appendingPathComponent("report.txt"))
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults())
        model.leftPanel.navigate(to: root)
        try await waitForPanel(model.leftPanel)
        let entry = try XCTUnwrap(model.leftPanel.entries.first { $0.name == "report.txt" })
        model.leftPanel.selection = [entry.id]
        let files = CountingFileManager()
        model.duplicateFileManager = files
        _ = NSApplication.shared

        for _ in 0..<3 { XCTAssertTrue(model.canDuplicateSelection(in: model.leftPanel)) }
        XCTAssertEqual(files.directoryReads, 0, "Enablement must not list the folder")

        // Invocation lists the folder once to propose a free name, then asks for it.
        let originalPrompt = AppModel.runPrompt
        defer { AppModel.runPrompt = originalPrompt }
        var prompts = 0
        AppModel.runPrompt = { _ in prompts += 1; return .alertSecondButtonReturn }
        model.duplicateSelection(in: model.leftPanel)
        XCTAssertEqual(files.directoryReads, 1)
        XCTAssertEqual(prompts, 1)
        XCTAssertNil(model.errorMessage)

        // When the item can no longer be duplicated, invocation says so instead of doing nothing.
        files.failsDirectoryReads = true
        XCTAssertTrue(model.canDuplicateSelection(in: model.leftPanel))
        XCTAssertEqual(files.directoryReads, 1)
        model.duplicateSelection(in: model.leftPanel)
        XCTAssertEqual(files.directoryReads, 2)
        XCTAssertEqual(prompts, 1)
        XCTAssertEqual(model.errorMessage, L10n.string("duplicate.unavailable", "report.txt"))
    }

    func testFolderSizeEnablementUsesTheListingAndInvocationChecksTheFolder() async throws {
        let root = try temporaryDirectory()
        let folder = root.appendingPathComponent("folder", isDirectory: true)
        let other = root.appendingPathComponent("other", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("folder-link"),
                                                   withDestinationURL: other)
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults())
        model.leftPanel.navigate(to: root)
        try await waitForPanel(model.leftPanel)
        let entry = try XCTUnwrap(model.leftPanel.entries.first { $0.name == "folder" })
        let link = try XCTUnwrap(model.leftPanel.entries.first { $0.name == "folder-link" })

        model.leftPanel.selection = [link.id]
        XCTAssertFalse(model.canStartFolderSize(in: model.leftPanel, capability: .localFilesystem),
                       "A link to a folder is known from the listing")

        // The listed folder is replaced by a link after the listing: only invocation can see it.
        model.leftPanel.selection = [entry.id]
        try FileManager.default.removeItem(at: folder)
        try FileManager.default.createSymbolicLink(at: folder, withDestinationURL: other)
        XCTAssertTrue(model.canStartFolderSize(in: model.leftPanel, capability: .localFilesystem),
                      "Enablement must use the listing, not the disk")

        model.startFolderSize(in: model.leftPanel, capability: .localFilesystem)
        XCTAssertNil(model.folderSizePresentation)
        XCTAssertEqual(model.errorMessage, L10n.string("folderSize.unavailable", "folder"))
    }

    func testQuickLookEnablementUsesTheListingAndInvocationChecksTheFiles() async throws {
        let root = try temporaryDirectory()
        let file = root.appendingPathComponent("note.txt")
        try Data("note".utf8).write(to: file)
        let service = CountingPreviewService()
        let model = AppModel(previewService: service, userDefaults: isolatedSessionDefaults())
        model.leftPanel.navigate(to: root)
        try await waitForPanel(model.leftPanel)
        let entry = try XCTUnwrap(model.leftPanel.entries.first { $0.name == "note.txt" })
        model.leftPanel.selection = [entry.id]

        // The listed file becomes a folder after the listing: only invocation can see it.
        try FileManager.default.removeItem(at: file)
        try FileManager.default.createDirectory(at: file, withIntermediateDirectories: false)
        XCTAssertTrue(model.canQuickLookSelection(in: .left), "Enablement must use the listing, not the disk")

        model.quickLookSelection(in: .left)
        XCTAssertEqual(service.shownItems, 0)
        XCTAssertEqual(model.errorMessage, L10n.string("quickLook.error.noSelection"))
    }

    func testFileComparisonEnablementUsesTheListingAndInvocationChecksBothFiles() async throws {
        let leftRoot = try temporaryDirectory()
        let rightRoot = try temporaryDirectory()
        let leftFile = leftRoot.appendingPathComponent("left.txt")
        let rightFile = rightRoot.appendingPathComponent("right.txt")
        try Data("left".utf8).write(to: leftFile)
        try Data("right".utf8).write(to: rightFile)
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults())
        model.leftPanel.navigate(to: leftRoot)
        model.rightPanel.navigate(to: rightRoot)
        try await waitForPanel(model.leftPanel)
        try await waitForPanel(model.rightPanel)
        model.leftPanel.selection = [leftFile.path]
        model.rightPanel.selection = [rightFile.path]

        // The listed right file is replaced by a link after the listing: only invocation can see it.
        try FileManager.default.removeItem(at: rightFile)
        try FileManager.default.createSymbolicLink(at: rightFile, withDestinationURL: leftFile)
        XCTAssertNil(model.fileContentComparisonUnavailableReason, "Enablement must use the listing, not the disk")
        XCTAssertTrue(model.canStartFileContentComparison)
        XCTAssertTrue(model.canStartFileByteComparison)

        let expected = L10n.string("contentComparison.unavailable.unsupported", L10n.string("panel.right"))
        model.startFileContentComparison()
        XCTAssertNil(model.fileContentComparisonPresentation)
        XCTAssertFalse(model.isFileContentComparisonRunning)
        XCTAssertEqual(model.errorMessage, expected)

        model.errorMessage = nil
        model.startFileByteComparison()
        XCTAssertNil(model.fileContentComparisonPresentation)
        XCTAssertFalse(model.isFileContentComparisonRunning)
        XCTAssertEqual(model.errorMessage, expected)
    }

    // MARK: Drag validation

    func testTabDropValidatesOncePerSessionAndEndpointAndDropChecksAgain() throws {
        let root = try temporaryDirectory()
        let sourceDirectory = root.appendingPathComponent("finder", isDirectory: true)
        let targets = ["first", "second"].map { root.appendingPathComponent($0, isDirectory: true) }
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: false)
        for target in targets { try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false) }
        let file = sourceDirectory.appendingPathComponent("sample.txt")
        try Data("sample".utf8).write(to: file)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([file as NSURL]))

        let tabID = UUID()
        func endpoint(_ directory: URL) -> FileTableDropEndpoint {
            FileTableDropEndpoint(panelID: .right, tabID: tabID, directory: directory, capability: .localFilesystem)
        }
        var accepted: [ExternalFileDropRequest] = []
        let view = PanelTabDropHostingView(rootView: AnyView(EmptyView()))
        view.update(endpoint: endpoint(targets[0]), onExternalDrop: { accepted.append($0); return true },
                    onHover: { _ in })
        var validations = 0
        view.dropValidator = { urls, target, directory in
            validations += 1
            return ExternalFileDropPlanner.makeRequest(urls: urls, target: target, targetDirectory: directory)
        }
        var modifiers = FileDropModifiers()
        view.dropModifiers = { modifiers }
        let info = TestDraggingInfo(sourceOperationMask: .copy, pasteboard: pasteboard, sequenceNumber: 9)

        XCTAssertEqual(view.draggingEntered(info), .copy)
        XCTAssertEqual(view.draggingUpdated(info), .copy)
        XCTAssertEqual(view.draggingUpdated(info), .copy)
        XCTAssertTrue(view.prepareForDragOperation(info))
        XCTAssertEqual(validations, 1, "One validation per drag session and endpoint")

        // Command refuses the drop without a file-system check.
        modifiers.command = true
        XCTAssertEqual(view.draggingUpdated(info), [])
        modifiers.command = false
        XCTAssertEqual(validations, 1)

        XCTAssertTrue(view.performDragOperation(info))
        XCTAssertEqual(validations, 2, "The drop checks again")
        XCTAssertEqual(accepted.count, 1)
        XCTAssertEqual(view.draggingUpdated(info), .copy)
        XCTAssertEqual(validations, 3, "The drop ends the cached check")

        view.draggingExited(info)
        XCTAssertEqual(view.draggingUpdated(info), .copy)
        XCTAssertEqual(validations, 4)
        let nextSession = TestDraggingInfo(sourceOperationMask: .copy, pasteboard: pasteboard, sequenceNumber: 10)
        XCTAssertEqual(view.draggingUpdated(nextSession), .copy)
        XCTAssertEqual(view.draggingUpdated(nextSession), .copy)
        XCTAssertEqual(validations, 5)
        view.update(endpoint: endpoint(targets[1]), onExternalDrop: { accepted.append($0); return true },
                    onHover: { _ in })
        XCTAssertEqual(view.draggingUpdated(nextSession), .copy)
        XCTAssertEqual(validations, 6, "Another endpoint validates again")
        view.concludeDragOperation(nextSession)
        XCTAssertEqual(view.draggingUpdated(nextSession), .copy)
        XCTAssertEqual(validations, 7)
    }


    func testDragValidationRunsOncePerSessionAndTargetAndFollowsModifiers() throws {
        let f = try dragFixture()
        defer { f.cleanUp() }
        var validations = 0
        f.coordinator.internalDropValidator = { sources, target, directory in
            validations += 1
            return FileDropPlanner.validate(sources: sources, target: target, targetDirectory: directory)
        }
        var modifiers = FileDropModifiers()
        f.coordinator.dropModifiers = { modifiers }
        let info = TestDraggingInfo(sourceOperationMask: [.copy, .move], pasteboard: f.pasteboard, sequenceNumber: 7)

        for _ in 0..<3 {
            XCTAssertEqual(f.validate(info, row: 0), .move, "Same volume without modifiers moves")
        }
        XCTAssertEqual(f.coordinator.validateDrop(info, row: 0), .move, "The icon grid uses the same validation")
        XCTAssertEqual(validations, 1, "One validation per drag session and target")

        // Modifier keys and the source's mask change the operation without a new file-system check.
        modifiers.option = true
        XCTAssertEqual(f.validate(info, row: 0), .copy)
        modifiers = FileDropModifiers(command: true, option: false)
        XCTAssertEqual(f.validate(info, row: 0), .move)
        modifiers = FileDropModifiers()
        let copyOnly = TestDraggingInfo(sourceOperationMask: .copy, pasteboard: f.pasteboard, sequenceNumber: 7)
        XCTAssertEqual(f.validate(copyOnly, row: 0), [], "A move is not offered when the source allows only copy")
        XCTAssertEqual(validations, 1)

        // Another row, another session or leaving the view validates again.
        XCTAssertEqual(f.validate(info, row: 1), .move)
        XCTAssertEqual(validations, 2)
        XCTAssertEqual(f.validate(info, row: 0), .move)
        XCTAssertEqual(validations, 3, "The cache holds only the last target")
        let nextSession = TestDraggingInfo(sourceOperationMask: [.copy, .move], pasteboard: f.pasteboard,
                                           sequenceNumber: 8)
        XCTAssertEqual(f.validate(nextSession, row: 0), .move)
        XCTAssertEqual(validations, 4)
        f.coordinator.dragExited()
        XCTAssertEqual(f.validate(nextSession, row: 0), .move)
        XCTAssertEqual(validations, 5)
    }

    func testDropChecksEverythingAgainAfterACachedValidation() async throws {
        let f = try dragFixture()
        defer { f.cleanUp() }
        var validations = 0
        f.coordinator.internalDropValidator = { sources, target, directory in
            validations += 1
            return FileDropPlanner.validate(sources: sources, target: target, targetDirectory: directory)
        }
        f.coordinator.dropModifiers = { FileDropModifiers() }
        let info = TestDraggingInfo(sourceOperationMask: [.copy, .move], pasteboard: f.pasteboard, sequenceNumber: 3)
        XCTAssertEqual(f.validate(info, row: 0), .move)

        // The dragged file is replaced during the drag. Hovering keeps the cached check ...
        try FileManager.default.removeItem(at: f.source)
        try Data("replacement".utf8).write(to: f.source)
        XCTAssertEqual(f.validate(info, row: 0), .move)
        XCTAssertEqual(validations, 1)

        // ... but the drop checks again, refuses and explains why.
        XCTAssertFalse(f.coordinator.tableView(f.table, acceptDrop: info, row: 0, dropOperation: .on))
        XCTAssertEqual(validations, 2)
        try await waitUntil("refusal message") { !f.messages.isEmpty }
        XCTAssertEqual(f.messages, [L10n.string("transfer.refusal.changed", "payload.txt")])
        XCTAssertTrue(f.submitted.isEmpty)

        // The drop also ends the cached check, and the refusal stays consistent with it.
        XCTAssertNotEqual(f.validate(info, row: 0), [], "A refused drag is let through to explain its refusal")
        XCTAssertEqual(validations, 3)
        XCTAssertFalse(f.coordinator.tableView(f.table, acceptDrop: info, row: 0, dropOperation: .on))
        try await waitUntil("second refusal message") { f.messages.count == 2 }
        XCTAssertEqual(f.messages.last, L10n.string("transfer.refusal.changed", "payload.txt"))
        XCTAssertTrue(f.submitted.isEmpty)
    }

    func testExternalDragValidationRunsOncePerSessionAndTargetAndDropChecksAgain() throws {
        let root = try temporaryDirectory()
        let sourceDirectory = root.appendingPathComponent("finder", isDirectory: true)
        let target = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: target, withIntermediateDirectories: false)
        let file = sourceDirectory.appendingPathComponent("sample.txt")
        try Data("sample".utf8).write(to: file)
        let pasteboard = NSPasteboard.withUniqueName()
        defer { pasteboard.releaseGlobally() }
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([file as NSURL]))
        var accepted: [ExternalFileDropRequest] = []
        let coordinator = FileTableView.Coordinator(
            entries: [],
            selection: [],
            selectionBinding: .constant([]),
            dropEndpoint: FileTableDropEndpoint(panelID: .right, tabID: UUID(), directory: target,
                                                capability: .localFilesystem),
            onExternalDrop: { accepted.append($0); return true },
            onActivate: {},
            onOpen: { _ in }
        )
        var validations = 0
        coordinator.externalDropValidator = { urls, endpoint, directory in
            validations += 1
            return ExternalFileDropPlanner.makeRequest(urls: urls, target: endpoint, targetDirectory: directory)
        }
        coordinator.dropModifiers = { FileDropModifiers() }
        let table = NSTableView()
        table.dataSource = coordinator
        table.delegate = coordinator
        table.reloadData()
        let info = TestDraggingInfo(sourceOperationMask: .copy, pasteboard: pasteboard, sequenceNumber: 5)

        for _ in 0..<3 {
            XCTAssertEqual(coordinator.tableView(table, validateDrop: info, proposedRow: -1, proposedDropOperation: .on), .copy)
        }
        XCTAssertEqual(validations, 1)
        XCTAssertTrue(coordinator.tableView(table, acceptDrop: info, row: -1, dropOperation: .on))
        XCTAssertEqual(validations, 2, "The drop checks again")
        XCTAssertEqual(accepted.count, 1)
    }

    // MARK: Helpers

    /// A file in `source` dragged by its internal token over `target` with two folders as rows.
    private func dragFixture() throws -> DragFixture {
        let root = try temporaryDirectory()
        let sourceDirectory = root.appendingPathComponent("source", isDirectory: true)
        let target = root.appendingPathComponent("target", isDirectory: true)
        let folders = ["first", "second"].map { target.appendingPathComponent($0, isDirectory: true) }
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: false)
        for folder in folders { try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true) }
        let source = sourceDirectory.appendingPathComponent("payload.txt")
        try Data("payload".utf8).write(to: source)
        let token = InternalFileDragRegistry.register(InternalFileDropSource(
            panelID: .left, tabID: UUID(), directory: sourceDirectory, capability: .localFilesystem,
            url: source, identity: try FileObjectIdentity.capture(at: source)
        ))
        let pasteboard = NSPasteboard.withUniqueName()
        pasteboard.clearContents()
        let item = NSPasteboardItem()
        item.setString(token.uuidString, forType: InternalFileDragRegistry.pasteboardType)
        XCTAssertTrue(pasteboard.writeObjects([item]))
        let fixture = DragFixture(source: source, pasteboard: pasteboard, token: token)
        fixture.coordinator = FileTableView.Coordinator(
            entries: try folders.map { try FileEntry(url: $0) },
            selection: [],
            selectionBinding: .constant([]),
            dropEndpoint: FileTableDropEndpoint(panelID: .right, tabID: UUID(), directory: target,
                                                capability: .localFilesystem),
            onInternalDrop: { [weak fixture] in fixture?.submitted.append($0); return true },
            onExternalDropRejected: { [weak fixture] in fixture?.messages.append($0) },
            onActivate: {},
            onOpen: { _ in }
        )
        fixture.table.dataSource = fixture.coordinator
        fixture.table.delegate = fixture.coordinator
        fixture.table.reloadData()
        XCTAssertEqual(fixture.table.numberOfRows, 2)
        return fixture
    }
}

@MainActor
private final class DragFixture {
    let source: URL
    let pasteboard: NSPasteboard
    let token: UUID
    let table = NSTableView()
    var coordinator: FileTableView.Coordinator!
    var submitted: [InternalFileDropRequest] = []
    var messages: [String] = []

    init(source: URL, pasteboard: NSPasteboard, token: UUID) {
        self.source = source
        self.pasteboard = pasteboard
        self.token = token
    }

    func cleanUp() {
        InternalFileDragRegistry.remove([token])
        pasteboard.releaseGlobally()
    }

    func validate(_ info: any NSDraggingInfo, row: Int) -> NSDragOperation {
        coordinator.tableView(table, validateDrop: info, proposedRow: row, proposedDropOperation: .on)
    }
}

/// Counts folder listings; can also refuse them, as an unreadable folder would.
private final class CountingFileManager: FileManager, @unchecked Sendable {
    var directoryReads = 0
    var failsDirectoryReads = false

    override func contentsOfDirectory(atPath path: String) throws -> [String] {
        directoryReads += 1
        if failsDirectoryReads { throw CocoaError(.fileReadNoPermission) }
        return try super.contentsOfDirectory(atPath: path)
    }
}

@MainActor
private final class CountingPreviewService: PreviewService {
    private(set) var lastError: PreviewServiceError?
    private(set) var shownItems = 0

    func show(items: [FileEntry], from panel: PanelID) { shownItems += items.count }
    func close() {}
}
