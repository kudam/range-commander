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
    func testSelectAllRowsExcludeSyntheticParentAndMapAllVisibleEntries() throws {
        let root = try temporaryDirectory()
        let entries = (0..<3).map { index in
            FileEntry(
                remoteURL: root.appendingPathComponent("select-all-\(index).txt"),
                name: "select-all-\(index).txt",
                isDirectory: false,
                size: 1,
                modified: nil
            )
        }

        let rows = FileTableSelection.rowsForSelectingAllEntries(entryCount: entries.count, showsParentRow: true)

        XCTAssertEqual(rows, IndexSet(integersIn: 1..<4))
        XCTAssertFalse(rows.contains(0))
        XCTAssertEqual(
            FileTableSelection.entryIDs(for: rows, entries: entries, showsParentRow: true),
            Set(entries.map(\.id))
        )
        XCTAssertEqual(
            FileTableSelection.rowsForSelectingAllEntries(entryCount: entries.count, showsParentRow: false),
            IndexSet(integersIn: 0..<3)
        )
        XCTAssertTrue(FileTableSelection.rowsForSelectingAllEntries(entryCount: 0, showsParentRow: true).isEmpty)
    }

    func testFileExportCapabilityOnlyAllowsLocalAndMountedSMBItems() {
        XCTAssertEqual(
            FileExportCapability.resolve(isRemoteReadOnly: false, isMountedSMB: false, isBrowsingArchive: false),
            .localFilesystem
        )
        XCTAssertEqual(
            FileExportCapability.resolve(isRemoteReadOnly: true, isMountedSMB: true, isBrowsingArchive: false),
            .mountedSMB
        )
        XCTAssertEqual(
            FileExportCapability.resolve(isRemoteReadOnly: true, isMountedSMB: false, isBrowsingArchive: false),
            .unavailable,
            "FTP and SFTP provider rows must not be exported as local files"
        )
        XCTAssertEqual(
            FileExportCapability.resolve(isRemoteReadOnly: false, isMountedSMB: false, isBrowsingArchive: true),
            .unavailable,
            "Archive members use synthetic file URLs and must not be exported as filesystem items"
        )

        let ftpEntry = FileEntry(
            remoteURL: URL(string: "ftp://files.example.test/shared/folder")!,
            name: "folder",
            isDirectory: true,
            size: 0,
            modified: nil
        )
        let archiveEntry = FileEntry(
            remoteURL: URL(fileURLWithPath: "/.__range_commander_archive_entries__/token/folder"),
            name: "folder",
            isDirectory: true,
            size: 0,
            modified: nil
        )
        XCTAssertNil(FileExportCapability.localFilesystem.fileURL(for: ftpEntry))
        XCTAssertNil(FileExportCapability.unavailable.fileURL(for: archiveEntry))
    }

    func testFileTableConfiguresCopyForExternalDragSources() {
        let table = NSTableView()

        let operationMask = FileTableView.configureExternalDragSource(on: table)

        XCTAssertEqual(operationMask, .copy)
        XCTAssertEqual(FileTableView.sourceOperationMask(forLocal: false), .copy)
        XCTAssertEqual(FileTableView.sourceOperationMask(forLocal: true), [.copy, .move])
    }

    func testInternalDropPlannerResolvesModifiersMasksAndSMBPolicy() {
        XCTAssertEqual(
            FileDropPlanner.resolveAction(sourceCapabilities: [.localFilesystem], sameKnownVolume: true,
                                          modifiers: FileDropModifiers(), sourceOperationMask: [.copy, .move]),
            .move
        )
        XCTAssertEqual(
            FileDropPlanner.resolveAction(sourceCapabilities: [.localFilesystem], sameKnownVolume: false,
                                          modifiers: FileDropModifiers(), sourceOperationMask: [.copy, .move]),
            .copy
        )
        XCTAssertEqual(
            FileDropPlanner.resolveAction(sourceCapabilities: [.localFilesystem], sameKnownVolume: true,
                                          modifiers: FileDropModifiers(command: false, option: true), sourceOperationMask: [.copy, .move]),
            .copy
        )
        XCTAssertEqual(
            FileDropPlanner.resolveAction(sourceCapabilities: [.localFilesystem], sameKnownVolume: false,
                                          modifiers: FileDropModifiers(command: true, option: false), sourceOperationMask: [.copy, .move]),
            .move
        )
        XCTAssertNil(FileDropPlanner.resolveAction(
            sourceCapabilities: [.localFilesystem], sameKnownVolume: true,
            modifiers: FileDropModifiers(command: true, option: true), sourceOperationMask: [.copy, .move]
        ))
        XCTAssertNil(FileDropPlanner.resolveAction(
            sourceCapabilities: [.localFilesystem], sameKnownVolume: true,
            modifiers: FileDropModifiers(), sourceOperationMask: .copy
        ))
        XCTAssertEqual(
            FileDropPlanner.resolveAction(sourceCapabilities: [.mountedSMB], sameKnownVolume: true,
                                          modifiers: FileDropModifiers(), sourceOperationMask: [.copy, .move]),
            .copy
        )
        XCTAssertNil(FileDropPlanner.resolveAction(
            sourceCapabilities: [.mountedSMB], sameKnownVolume: true,
            modifiers: FileDropModifiers(command: true, option: false), sourceOperationMask: [.copy, .move]
        ))
        XCTAssertNil(FileDropPlanner.resolveAction(
            sourceCapabilities: [.unavailable], sameKnownVolume: true,
            modifiers: FileDropModifiers(), sourceOperationMask: [.copy, .move]
        ))
    }

    func testInternalDropPlannerUsesCurrentFolderOrActualFolderAndRejectsParentAndFiles() throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let current = root.appendingPathComponent("current", isDirectory: true)
        let folder = current.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = current.appendingPathComponent("file.txt")
        FileManager.default.createFile(atPath: file.path, contents: Data("file".utf8))
        let entries = [try FileEntry(url: folder), try FileEntry(url: file)]

        XCTAssertEqual(FileDropPlanner.targetDirectory(proposedRow: -1, entries: entries,
                                                       showsParentRow: true, currentDirectory: current), current)
        XCTAssertEqual(FileDropPlanner.targetDirectory(proposedRow: 1, entries: entries,
                                                       showsParentRow: true, currentDirectory: current), folder)
        XCTAssertNil(FileDropPlanner.targetDirectory(proposedRow: 0, entries: entries,
                                                     showsParentRow: true, currentDirectory: current))
        XCTAssertNil(FileDropPlanner.targetDirectory(proposedRow: 2, entries: entries,
                                                     showsParentRow: true, currentDirectory: current))
        XCTAssertEqual(FileDropPlanner.targetDirectory(proposedRow: 5, entries: entries,
                                                       showsParentRow: false, currentDirectory: current), current)
    }

    func testTableRowsAndBlankClipBothAcceptInternalDropsToTheirIntendedDirectories() throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let sourceDirectory = root.appendingPathComponent("source", isDirectory: true)
        let targetDirectory = root.appendingPathComponent("target", isDirectory: true)
        let targetFolder = targetDirectory.appendingPathComponent("inside", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetFolder, withIntermediateDirectories: true)
        let sourceURL = sourceDirectory.appendingPathComponent("payload.txt")
        try Data("payload".utf8).write(to: sourceURL)

        let sourcePanelID = UUID()
        let targetPanelID = UUID()
        let source = InternalFileDropSource(
            panelID: .left,
            tabID: sourcePanelID,
            directory: sourceDirectory,
            capability: .localFilesystem,
            url: sourceURL,
            identity: try FileObjectIdentity.capture(at: sourceURL)
        )
        let token = InternalFileDragRegistry.register(source)
        defer { InternalFileDragRegistry.remove([token]) }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("internal-drop-destinations-\(UUID().uuidString)"))
        pasteboard.clearContents()
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(token.uuidString, forType: InternalFileDragRegistry.pasteboardType)
        pasteboard.writeObjects([pasteboardItem])
        let draggingInfo = TestDraggingInfo(sourceOperationMask: [.copy, .move], pasteboard: pasteboard)
        let endpoint = FileTableDropEndpoint(
            panelID: .right,
            tabID: targetPanelID,
            directory: targetDirectory,
            capability: .localFilesystem
        )
        let entry = try FileEntry(url: targetFolder)
        var acceptedRequests: [InternalFileDropRequest] = []
        let coordinator = FileTableView.Coordinator(
            entries: [entry],
            selection: [],
            selectionBinding: .constant([]),
            dropEndpoint: endpoint,
            onInternalDrop: { acceptedRequests.append($0); return true },
            onActivate: {},
            onOpen: { _ in }
        )

        let table = NSTableView()
        table.dataSource = coordinator
        table.delegate = coordinator
        table.reloadData()
        XCTAssertEqual(table.numberOfRows, 1, "The target folder must be a real table row before testing its drop callback")
        XCTAssertEqual(
            coordinator.tableView(table, validateDrop: draggingInfo, proposedRow: 0, proposedDropOperation: .on),
            NSDragOperation.move,
            "A real directory row should validate as a drop target"
        )
        XCTAssertTrue(coordinator.tableView(table, acceptDrop: draggingInfo, row: 0, dropOperation: .on))
        XCTAssertEqual(acceptedRequests.last.map { physicalFilePath($0.targetDirectory) }, physicalFilePath(targetFolder))

        let clipView = FileTableView.BlankAreaClipView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        coordinator.configureBlankAreaDropTarget(clipView)
        XCTAssertEqual(clipView.draggingEntered(draggingInfo), NSDragOperation.move)
        XCTAssertTrue(clipView.prepareForDragOperation(draggingInfo))
        XCTAssertTrue(clipView.performDragOperation(draggingInfo))
        XCTAssertEqual(acceptedRequests.last.map { physicalFilePath($0.targetDirectory) }, physicalFilePath(targetDirectory))
        XCTAssertEqual(acceptedRequests.count, 2)
    }

    func testInsertionAndEmptyTableDropsUseBlankAreaFeedbackAndCurrentDirectory() throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let sourceDirectory = root.appendingPathComponent("source", isDirectory: true)
        let targetDirectory = root.appendingPathComponent("target", isDirectory: true)
        let targetFolder = targetDirectory.appendingPathComponent("inside", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetFolder, withIntermediateDirectories: true)
        let sourceURL = sourceDirectory.appendingPathComponent("payload.txt")
        try Data("payload".utf8).write(to: sourceURL)

        let source = InternalFileDropSource(
            panelID: .left,
            tabID: UUID(),
            directory: sourceDirectory,
            capability: .localFilesystem,
            url: sourceURL,
            identity: try FileObjectIdentity.capture(at: sourceURL)
        )
        let token = InternalFileDragRegistry.register(source)
        defer { InternalFileDragRegistry.remove([token]) }
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("internal-drop-feedback-\(UUID().uuidString)"))
        pasteboard.clearContents()
        let pasteboardItem = NSPasteboardItem()
        pasteboardItem.setString(token.uuidString, forType: InternalFileDragRegistry.pasteboardType)
        pasteboard.writeObjects([pasteboardItem])
        let draggingInfo = TestDraggingInfo(sourceOperationMask: [.copy, .move], pasteboard: pasteboard)
        let endpoint = FileTableDropEndpoint(
            panelID: .right,
            tabID: UUID(),
            directory: targetDirectory,
            capability: .localFilesystem
        )
        var acceptedTargets: [URL] = []

        let insertionCoordinator = FileTableView.Coordinator(
            entries: [try FileEntry(url: targetFolder)],
            selection: [],
            selectionBinding: .constant([]),
            dropEndpoint: endpoint,
            onInternalDrop: { acceptedTargets.append($0.targetDirectory); return true },
            onActivate: {},
            onOpen: { _ in }
        )
        let insertionTable = DropFeedbackTableView()
        insertionTable.dataSource = insertionCoordinator
        insertionTable.delegate = insertionCoordinator
        insertionTable.reloadData()
        XCTAssertEqual(insertionTable.numberOfRows, 1)
        XCTAssertEqual(
            insertionCoordinator.tableView(
                insertionTable,
                validateDrop: draggingInfo,
                proposedRow: insertionTable.numberOfRows,
                proposedDropOperation: .above
            ),
            NSDragOperation.move
        )
        XCTAssertEqual(insertionTable.reportedDropRows.last, -1)
        XCTAssertEqual(insertionTable.reportedDropOperations.last, .on)
        XCTAssertTrue(insertionCoordinator.tableView(
            insertionTable,
            acceptDrop: draggingInfo,
            row: insertionTable.numberOfRows,
            dropOperation: .above
        ))
        XCTAssertEqual(acceptedTargets.last.map(physicalFilePath), physicalFilePath(targetDirectory))

        let emptyCoordinator = FileTableView.Coordinator(
            entries: [],
            selection: [],
            selectionBinding: .constant([]),
            dropEndpoint: endpoint,
            onInternalDrop: { acceptedTargets.append($0.targetDirectory); return true },
            onActivate: {},
            onOpen: { _ in }
        )
        let emptyTable = DropFeedbackTableView()
        emptyTable.dataSource = emptyCoordinator
        emptyTable.delegate = emptyCoordinator
        emptyTable.reloadData()
        XCTAssertEqual(emptyTable.numberOfRows, 0)
        XCTAssertEqual(
            emptyCoordinator.tableView(emptyTable, validateDrop: draggingInfo, proposedRow: 0, proposedDropOperation: .above),
            NSDragOperation.move
        )
        XCTAssertEqual(emptyTable.reportedDropRows.last, -1)
        XCTAssertEqual(emptyTable.reportedDropOperations.last, .on)
        XCTAssertTrue(emptyCoordinator.tableView(emptyTable, acceptDrop: draggingInfo, row: 0, dropOperation: .above))
        XCTAssertEqual(acceptedTargets.map(physicalFilePath),
                       [physicalFilePath(targetDirectory), physicalFilePath(targetDirectory)])
    }

    func testInternalDropPlannerCapturesMultipleLocalSourcesAndRejectsUnsafeLocations() throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let sourceDirectory = root.appendingPathComponent("source", isDirectory: true)
        let targetDirectory = root.appendingPathComponent("target", isDirectory: true)
        let nested = sourceDirectory.appendingPathComponent("nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: false)
        let first = sourceDirectory.appendingPathComponent("first.txt")
        let second = sourceDirectory.appendingPathComponent("second.txt")
        let child = nested.appendingPathComponent("child.txt")
        for url in [first, second, child] { FileManager.default.createFile(atPath: url.path, contents: Data(url.lastPathComponent.utf8)) }
        let leftID = UUID(), rightID = UUID()
        func source(_ url: URL, capability: FileExportCapability = .localFilesystem) throws -> InternalFileDropSource {
            InternalFileDropSource(panelID: .left, tabID: leftID, directory: sourceDirectory,
                                   capability: capability, url: url,
                                   identity: try FileObjectIdentity.capture(at: url))
        }
        let target = FileTableDropEndpoint(panelID: .right, tabID: rightID,
                                           directory: targetDirectory, capability: .localFilesystem)
        let sourceIdentities = try [FileObjectIdentity.capture(at: first), FileObjectIdentity.capture(at: second)]
        XCTAssertEqual(first.deletingLastPathComponent().standardizedFileURL.path, sourceDirectory.path)
        XCTAssertTrue(zip([first, second], sourceIdentities).allSatisfy { $0.1.matches(at: $0.0) })
        XCTAssertTrue(FileDropPlanner.hasNoSymlinkComponents(sourceDirectory, includingLeaf: true))
        XCTAssertTrue(FileDropPlanner.hasNoSymlinkComponents(targetDirectory, includingLeaf: true))
        XCTAssertNotEqual(sourceDirectory.path, targetDirectory.path)

        let request = try XCTUnwrap(FileDropPlanner.makeRequest(
            sources: [try source(first), try source(second)], target: target,
            targetDirectory: targetDirectory, modifiers: FileDropModifiers(),
            sourceOperationMask: [.copy, .move]
        ))
        XCTAssertEqual(request.action, .move)
        XCTAssertEqual(request.sourceURLs.map(physicalFilePath), [first, second].map(physicalFilePath))
        XCTAssertEqual(request.sourceIdentities.count, 2)
        XCTAssertEqual(request.targetPanelID, .right)
        XCTAssertEqual(request.targetTabID, rightID)

        let samePanelDifferentTab = try XCTUnwrap(FileDropPlanner.makeRequest(
            sources: [try source(first)],
            target: FileTableDropEndpoint(panelID: .left, tabID: UUID(), directory: targetDirectory,
                                          capability: .localFilesystem),
            targetDirectory: targetDirectory,
            modifiers: FileDropModifiers(command: false, option: true),
            sourceOperationMask: [.copy, .move]
        ))
        XCTAssertEqual(samePanelDifferentTab.sourcePanelID, samePanelDifferentTab.targetPanelID)
        XCTAssertNotEqual(samePanelDifferentTab.sourceTabID, samePanelDifferentTab.targetTabID)
        XCTAssertEqual(samePanelDifferentTab.action, .copy)

        XCTAssertNil(FileDropPlanner.makeRequest(
            sources: [try source(first)], target: target, targetDirectory: sourceDirectory,
            modifiers: FileDropModifiers(command: false, option: true), sourceOperationMask: [.copy, .move]
        ), "Dropping into the source parent is a same-location operation")
        XCTAssertNil(FileDropPlanner.makeRequest(
            sources: [try source(nested)], target: target, targetDirectory: nested,
            modifiers: FileDropModifiers(command: false, option: true), sourceOperationMask: [.copy, .move]
        ), "A directory cannot be copied or moved into itself")
        XCTAssertNil(FileDropPlanner.makeRequest(
            sources: [try source(sourceDirectory), try source(child)], target: target,
            targetDirectory: targetDirectory, modifiers: FileDropModifiers(command: false, option: true),
            sourceOperationMask: [.copy, .move]
        ), "Overlapping parent and child sources are rejected")
        XCTAssertNil(FileDropPlanner.makeRequest(
            sources: [try source(first, capability: .mountedSMB)], target: target,
            targetDirectory: targetDirectory, modifiers: FileDropModifiers(command: true, option: false),
            sourceOperationMask: [.copy, .move]
        ), "SMB sources cannot be moved")
        XCTAssertEqual(try XCTUnwrap(FileDropPlanner.makeRequest(
            sources: [try source(first, capability: .mountedSMB)], target: target,
            targetDirectory: targetDirectory, modifiers: FileDropModifiers(),
            sourceOperationMask: [.copy, .move]
        )).action, .copy)
        XCTAssertNil(FileDropPlanner.makeRequest(
            sources: [try source(first)],
            target: FileTableDropEndpoint(panelID: .right, tabID: rightID, directory: targetDirectory, capability: .mountedSMB),
            targetDirectory: targetDirectory, modifiers: FileDropModifiers(), sourceOperationMask: [.copy, .move]
        ), "SMB is read-only and cannot be a drop target")
        XCTAssertNil(FileDropPlanner.makeRequest(
            sources: [try source(first, capability: .unavailable)], target: target,
            targetDirectory: targetDirectory, modifiers: FileDropModifiers(), sourceOperationMask: [.copy, .move]
        ), "FTP, SFTP, and archive providers cannot be drop sources")

        let syntheticArchive = URL(fileURLWithPath: "/.__range_commander_archive_entries__/token/item")
        let synthetic = InternalFileDropSource(panelID: .left, tabID: leftID, directory: sourceDirectory,
                                               capability: .unavailable, url: syntheticArchive,
                                               identity: try FileObjectIdentity.capture(at: sourceDirectory))
        XCTAssertNil(FileDropPlanner.makeRequest(sources: [synthetic], target: target,
                                                 targetDirectory: targetDirectory, modifiers: FileDropModifiers(),
                                                 sourceOperationMask: [.copy, .move]))

        let alias = root.appendingPathComponent("source-alias", isDirectory: true)
        try FileManager.default.createSymbolicLink(at: alias, withDestinationURL: sourceDirectory)
        let throughAlias = alias.appendingPathComponent("first.txt")
        let symlinkSource = InternalFileDropSource(panelID: .left, tabID: leftID, directory: alias,
                                                   capability: .localFilesystem, url: throughAlias,
                                                   identity: try FileObjectIdentity.capture(at: throughAlias))
        // #186: a folder opened through a link is used by its real path.
        let throughAliasRequest = try XCTUnwrap(FileDropPlanner.makeRequest(
            sources: [symlinkSource], target: target, targetDirectory: targetDirectory,
            modifiers: FileDropModifiers(), sourceOperationMask: [.copy, .move]))
        XCTAssertEqual(throughAliasRequest.sourceURLs.map(physicalFilePath), [first].map(physicalFilePath))
    }

    func testExternalFileDropsUseFileURLsAndShareRowAndBlankAreaDestinations() throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let sourceDirectory = root.appendingPathComponent("source", isDirectory: true)
        let targetDirectory = root.appendingPathComponent("target", isDirectory: true)
        let targetFolder = targetDirectory.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetFolder, withIntermediateDirectories: true)
        let fileURL = sourceDirectory.appendingPathComponent("sample.txt")
        let folderURL = sourceDirectory.appendingPathComponent("nested", isDirectory: true)
        try Data("sample".utf8).write(to: fileURL)
        try FileManager.default.createDirectory(at: folderURL, withIntermediateDirectories: false)
        try Data("nested".utf8).write(to: folderURL.appendingPathComponent("child.txt"))

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("external-file-drop-\(UUID().uuidString)"))
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([fileURL as NSURL, folderURL as NSURL]))
        let draggingInfo = TestDraggingInfo(sourceOperationMask: .copy, pasteboard: pasteboard)
        let endpoint = FileTableDropEndpoint(panelID: .right, tabID: UUID(), directory: targetDirectory,
                                             capability: .localFilesystem)
        let folderEntry = try FileEntry(url: targetFolder)
        var acceptedRequests: [ExternalFileDropRequest] = []
        let coordinator = FileTableView.Coordinator(
            entries: [folderEntry],
            selection: [],
            selectionBinding: .constant([]),
            dropEndpoint: endpoint,
            onExternalDrop: { acceptedRequests.append($0); return true },
            onActivate: {},
            onOpen: { _ in }
        )

        let table = NSTableView()
        table.dataSource = coordinator
        table.delegate = coordinator
        table.reloadData()
        XCTAssertEqual(table.numberOfRows, 1)
        XCTAssertEqual(coordinator.tableView(table, validateDrop: draggingInfo, proposedRow: 0, proposedDropOperation: .on), .copy)
        XCTAssertTrue(coordinator.tableView(table, acceptDrop: draggingInfo, row: 0, dropOperation: .on))
        XCTAssertEqual(acceptedRequests.last?.sourceURLs.map(physicalFilePath),
                       [fileURL.standardizedFileURL, folderURL.standardizedFileURL].map(physicalFilePath))
        XCTAssertEqual(acceptedRequests.last.map { physicalFilePath($0.targetDirectory) }, physicalFilePath(targetFolder))
        XCTAssertEqual(acceptedRequests.last?.targetTabID, endpoint.tabID)

        let clipView = FileTableView.BlankAreaClipView(frame: NSRect(x: 0, y: 0, width: 300, height: 300))
        coordinator.configureBlankAreaDropTarget(clipView)
        XCTAssertEqual(clipView.draggingEntered(draggingInfo), .copy)
        XCTAssertTrue(clipView.prepareForDragOperation(draggingInfo))
        XCTAssertTrue(clipView.performDragOperation(draggingInfo))
        XCTAssertEqual(acceptedRequests.last.map { physicalFilePath($0.targetDirectory) }, physicalFilePath(targetDirectory))
        XCTAssertEqual(acceptedRequests.count, 2)
        XCTAssertTrue(FileManager.default.fileExists(atPath: fileURL.path), "Finder sources are never removed")
        XCTAssertTrue(FileManager.default.fileExists(atPath: folderURL.appendingPathComponent("child.txt").path))
    }

    func testExternalFileDropResolvesFinderReferenceAndAcceptsFileURLWithPromiseMetadata() throws {
        let root = try temporaryDirectory()
        let sourceDir = root.appendingPathComponent("source", isDirectory: true)
        let targetDir = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDir, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDir, withIntermediateDirectories: true)
        let source = sourceDir.appendingPathComponent("finder.txt")
        try Data("finder".utf8).write(to: source)
        let reference = try XCTUnwrap(CFURLCreateFileReferenceURL(nil, source as CFURL, nil)?.takeRetainedValue())
        let board = NSPasteboard(name: NSPasteboard.Name("finder-reference-\(UUID().uuidString)"))
        board.clearContents()
        let referenceItem = NSPasteboardItem()
        let referenceString = CFURLGetString(reference) as String
        XCTAssertTrue(referenceString.contains("/.file/id="))
        referenceItem.setString(referenceString, forType: .fileURL)
        XCTAssertTrue(board.writeObjects([referenceItem]))
        let endpoint = FileTableDropEndpoint(panelID: .right, tabID: UUID(), directory: targetDir, capability: .localFilesystem)
        let urls = try XCTUnwrap(ExternalFileDropPlanner.sourceURLs(from: board))
        let request = try XCTUnwrap(ExternalFileDropPlanner.makeRequest(urls: urls, target: endpoint, targetDirectory: targetDir))
        XCTAssertEqual(physicalFilePath(request.sourceURLs[0]), physicalFilePath(source))
        let aliasPath = source.path.replacingOccurrences(of: "/private/var/", with: "/var/")
        let aliasRequest = try XCTUnwrap(ExternalFileDropPlanner.makeRequest(
            urls: [URL(fileURLWithPath: aliasPath)], target: endpoint, targetDirectory: targetDir))
        XCTAssertEqual(physicalFilePath(aliasRequest.sourceURLs[0]), physicalFilePath(source))

        board.clearContents()
        let item = NSPasteboardItem()
        item.setString(source.absoluteString, forType: .fileURL)
        item.setString("metadata", forType: NSPasteboard.PasteboardType(NSFilePromiseReceiver.readableDraggedTypes[0]))
        XCTAssertTrue(board.writeObjects([item]))
        XCTAssertNotNil(ExternalFileDropPlanner.sourceURLs(from: board))
        board.clearContents()
        let promise = NSPasteboardItem()
        promise.setString("metadata", forType: NSPasteboard.PasteboardType(NSFilePromiseReceiver.readableDraggedTypes[0]))
        XCTAssertTrue(board.writeObjects([promise]))
        XCTAssertNil(ExternalFileDropPlanner.sourceURLs(from: board))
    }

    func testExternalFileDropExplainsRejectedPromise() throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let board = NSPasteboard(name: NSPasteboard.Name("promise-drop-\(UUID().uuidString)"))
        board.clearContents()
        let promise = NSPasteboardItem()
        promise.setString("metadata", forType: NSPasteboard.PasteboardType(NSFilePromiseReceiver.readableDraggedTypes[0]))
        XCTAssertTrue(board.writeObjects([promise]))
        let endpoint = FileTableDropEndpoint(panelID: .right, tabID: UUID(), directory: root, capability: .localFilesystem)
        let reported = expectation(description: "rejection explained")
        let coordinator = FileTableView.Coordinator(entries: [], selection: [], selectionBinding: .constant([]),
            dropEndpoint: endpoint, onExternalDropRejected: { message in
                XCTAssertEqual(message, L10n.string("drop.unsupportedSource"))
                reported.fulfill()
            }, onActivate: {}, onOpen: { _ in })
        let info = TestDraggingInfo(sourceOperationMask: .copy, pasteboard: board)
        XCTAssertEqual(coordinator.validateBlankAreaDrop(info, endpoint: endpoint), .copy)
        XCTAssertTrue(coordinator.acceptBlankAreaDrop(info, endpoint: endpoint))
        wait(for: [reported], timeout: 2)
    }

    func testExternalFileDropExplainsReadOnlyDestinationForRowAndBlankArea() throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let source = root.appendingPathComponent("source.txt")
        let destination = root.appendingPathComponent("target", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        try Data("preserved".utf8).write(to: source)
        let board = NSPasteboard(name: NSPasteboard.Name("read-only-drop-\(UUID().uuidString)"))
        board.clearContents()
        XCTAssertTrue(board.writeObjects([source as NSURL]))
        let endpoint = FileTableDropEndpoint(panelID: .right, tabID: UUID(), directory: destination, capability: .unavailable)
        let reported = expectation(description: "read-only destination explained")
        reported.expectedFulfillmentCount = 2
        let coordinator = FileTableView.Coordinator(entries: [], selection: [], selectionBinding: .constant([]),
            dropEndpoint: endpoint, onExternalDrop: { _ in
                XCTFail("A rejected drop must not submit a copy")
                return false
            }, onExternalDropRejected: { message in
                XCTAssertEqual(message, L10n.string("drop.invalidDestination"))
                reported.fulfill()
            }, onActivate: {}, onOpen: { _ in })
        let info = TestDraggingInfo(sourceOperationMask: .copy, pasteboard: board)
        let table = NSTableView()
        XCTAssertEqual(coordinator.tableView(table, validateDrop: info, proposedRow: -1, proposedDropOperation: .on), .copy)
        XCTAssertTrue(coordinator.tableView(table, acceptDrop: info, row: -1, dropOperation: .on))
        let clip = FileTableView.BlankAreaClipView()
        coordinator.configureBlankAreaDropTarget(clip)
        XCTAssertEqual(clip.draggingEntered(info), .copy)
        XCTAssertTrue(clip.performDragOperation(info))
        wait(for: [reported], timeout: 2)
        XCTAssertEqual(try Data(contentsOf: source), Data("preserved".utf8))
        XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
    }

    func testExternalFileDropRejectsMixedContentAndInternalTokenFallback() throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let source = root.appendingPathComponent("sample.txt")
        try Data("sample".utf8).write(to: source)
        let target = FileTableDropEndpoint(panelID: .right, tabID: UUID(), directory: root,
                                           capability: .localFilesystem)

        let mixed = NSPasteboard(name: NSPasteboard.Name("external-mixed-drop-\(UUID().uuidString)"))
        mixed.clearContents()
        XCTAssertTrue(mixed.writeObjects([source as NSURL]))
        let textItem = NSPasteboardItem()
        textItem.setString("not a file", forType: .string)
        XCTAssertTrue(mixed.writeObjects([textItem]))
        XCTAssertNil(ExternalFileDropPlanner.sourceURLs(from: mixed))

        let staleInternal = NSPasteboard(name: NSPasteboard.Name("external-stale-token-\(UUID().uuidString)"))
        staleInternal.clearContents()
        let item = NSPasteboardItem()
        item.setString(source.absoluteString, forType: .fileURL)
        item.setString(UUID().uuidString, forType: InternalFileDragRegistry.pasteboardType)
        XCTAssertTrue(staleInternal.writeObjects([item]))
        XCTAssertNil(ExternalFileDropPlanner.sourceURLs(from: staleInternal), "An invalid internal token must never fall back to an external copy")
        XCTAssertNil(ExternalFileDropPlanner.makeRequest(
            urls: [source],
            target: FileTableDropEndpoint(panelID: .right, tabID: target.tabID, directory: root,
                                          capability: .mountedSMB),
            targetDirectory: root
        ), "Mounted SMB panels are read-only drop destinations")
    }

    func testInternalDropPlannerAllowsSameTabSubfolderAndParentAndRejectsUnsafeSameTabTargets() throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let parentDir = root.appendingPathComponent("parent", isDirectory: true)
        let sourceDir = parentDir.appendingPathComponent("source", isDirectory: true)
        let subfolder = sourceDir.appendingPathComponent("subfolder", isDirectory: true)
        let draggedFolder = sourceDir.appendingPathComponent("dragged", isDirectory: true)
        let level1 = draggedFolder.appendingPathComponent("level1", isDirectory: true)
        let level2 = level1.appendingPathComponent("level2", isDirectory: true)
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: level2, withIntermediateDirectories: true)
        let file = sourceDir.appendingPathComponent("item.txt")
        let nestedFile = draggedFolder.appendingPathComponent("inside.txt")
        try Data("item".utf8).write(to: file)
        try Data("inside".utf8).write(to: nestedFile)

        let tabID = UUID()
        let otherTabID = UUID()
        func source(_ url: URL) throws -> InternalFileDropSource {
            InternalFileDropSource(
                panelID: .left,
                tabID: tabID,
                directory: sourceDir,
                capability: .localFilesystem,
                url: url,
                identity: try FileObjectIdentity.capture(at: url)
            )
        }
        let sameTabTarget = FileTableDropEndpoint(
            panelID: .left,
            tabID: tabID,
            directory: sourceDir,
            capability: .localFilesystem
        )
        let samePanelOtherTabSameFolder = FileTableDropEndpoint(
            panelID: .left,
            tabID: otherTabID,
            directory: sourceDir,
            capability: .localFilesystem
        )

        let moveRequest = try XCTUnwrap(FileDropPlanner.makeRequest(
            sources: [try source(file)],
            target: sameTabTarget,
            targetDirectory: subfolder,
            modifiers: FileDropModifiers(),
            sourceOperationMask: [.copy, .move]
        ))
        XCTAssertEqual(moveRequest.action, .move)
        XCTAssertEqual(moveRequest.sourcePanelID, .left)
        XCTAssertEqual(moveRequest.targetPanelID, .left)
        XCTAssertEqual(moveRequest.sourceTabID, tabID)
        XCTAssertEqual(moveRequest.targetTabID, tabID)
        XCTAssertEqual(physicalFilePath(moveRequest.targetDirectory), physicalFilePath(subfolder))

        let optionCopyRequest = try XCTUnwrap(FileDropPlanner.makeRequest(
            sources: [try source(file)],
            target: sameTabTarget,
            targetDirectory: subfolder,
            modifiers: FileDropModifiers(command: false, option: true),
            sourceOperationMask: [.copy, .move]
        ))
        XCTAssertEqual(optionCopyRequest.action, .copy)

        let commandMoveRequest = try XCTUnwrap(FileDropPlanner.makeRequest(
            sources: [try source(file)],
            target: sameTabTarget,
            targetDirectory: subfolder,
            modifiers: FileDropModifiers(command: true, option: false),
            sourceOperationMask: [.copy, .move]
        ))
        XCTAssertEqual(commandMoveRequest.action, .move)

        let parentTargetRequest = try XCTUnwrap(FileDropPlanner.makeRequest(
            sources: [try source(file)],
            target: sameTabTarget,
            targetDirectory: parentDir,
            modifiers: FileDropModifiers(),
            sourceOperationMask: [.copy, .move]
        ))
        XCTAssertEqual(parentTargetRequest.action, .move)
        XCTAssertEqual(physicalFilePath(parentTargetRequest.targetDirectory), physicalFilePath(parentDir))

        XCTAssertNil(FileDropPlanner.makeRequest(
            sources: [try source(file)],
            target: sameTabTarget,
            targetDirectory: sourceDir,
            modifiers: FileDropModifiers(),
            sourceOperationMask: [.copy, .move]
        ), "Dropping into the same folder (blank area / current folder) must be refused")

        XCTAssertNil(FileDropPlanner.makeRequest(
            sources: [try source(draggedFolder)],
            target: sameTabTarget,
            targetDirectory: draggedFolder,
            modifiers: FileDropModifiers(),
            sourceOperationMask: [.copy, .move]
        ), "Dropping a folder onto itself must be refused")

        XCTAssertNil(FileDropPlanner.makeRequest(
            sources: [try source(draggedFolder)],
            target: sameTabTarget,
            targetDirectory: level2,
            modifiers: FileDropModifiers(),
            sourceOperationMask: [.copy, .move]
        ), "Dropping a folder into its own subfolder two levels deep must be refused")

        XCTAssertNil(FileDropPlanner.makeRequest(
            sources: [try source(file)],
            target: samePanelOtherTabSameFolder,
            targetDirectory: sourceDir,
            modifiers: FileDropModifiers(),
            sourceOperationMask: [.copy, .move]
        ), "Dropping into another tab showing the same folder must be refused")

        XCTAssertNil(FileDropPlanner.makeRequest(
            sources: [try source(draggedFolder), try source(nestedFile)],
            target: sameTabTarget,
            targetDirectory: subfolder,
            modifiers: FileDropModifiers(),
            sourceOperationMask: [.copy, .move]
        ), "Overlapping sources must be refused")
    }

    func testSubmitInternalFileDropAcceptsSameTabSubfolderAndRejectsUnsafeHandBuiltRequests() async throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let sourceDir = root.appendingPathComponent("source", isDirectory: true)
        let subfolder = sourceDir.appendingPathComponent("subfolder", isDirectory: true)
        let draggedFolder = sourceDir.appendingPathComponent("dragged", isDirectory: true)
        let deepSubfolder = draggedFolder.appendingPathComponent("a/b", isDirectory: true)
        try FileManager.default.createDirectory(at: subfolder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: deepSubfolder, withIntermediateDirectories: true)
        let file = sourceDir.appendingPathComponent("item.txt")
        try Data("item".utf8).write(to: file)

        let runner = ControlledFileOperationRunner()
        let model = AppModel(
            previewService: InertPreviewService(),
            userDefaults: isolatedSessionDefaults(),
            fileOperationRunner: runner
        )
        model.leftPanel.navigate(to: sourceDir)
        try await waitForPanel(model.leftPanel)
        let tabID = model.leftPanel.id

        let fileSource = InternalFileDropSource(
            panelID: .left,
            tabID: tabID,
            directory: sourceDir,
            capability: .localFilesystem,
            url: file,
            identity: try FileObjectIdentity.capture(at: file)
        )
        let folderSource = InternalFileDropSource(
            panelID: .left,
            tabID: tabID,
            directory: sourceDir,
            capability: .localFilesystem,
            url: draggedFolder,
            identity: try FileObjectIdentity.capture(at: draggedFolder)
        )

        let sameFolderRequest = InternalFileDropRequest(
            action: .move,
            sourcePanelID: .left,
            sourceTabID: tabID,
            sources: [fileSource],
            targetPanelID: .left,
            targetTabID: tabID,
            targetDirectory: URL(fileURLWithPath: sourceDir.path.replacingOccurrences(of: "/private/var/", with: "/var/")),
            targetIdentity: try FileObjectIdentity.capture(at: sourceDir)
        )
        XCTAssertFalse(model.submitInternalFileDrop(sameFolderRequest), "Hand-built request targeting source folder must be refused")

        let ontoSelfRequest = InternalFileDropRequest(
            action: .move,
            sourcePanelID: .left,
            sourceTabID: tabID,
            sources: [folderSource],
            targetPanelID: .left,
            targetTabID: tabID,
            targetDirectory: draggedFolder,
            targetIdentity: try FileObjectIdentity.capture(at: draggedFolder)
        )
        XCTAssertFalse(model.submitInternalFileDrop(ontoSelfRequest), "Hand-built request targeting a source itself must be refused")

        let belowSourceRequest = InternalFileDropRequest(
            action: .move,
            sourcePanelID: .left,
            sourceTabID: tabID,
            sources: [folderSource],
            targetPanelID: .left,
            targetTabID: tabID,
            targetDirectory: deepSubfolder,
            targetIdentity: try FileObjectIdentity.capture(at: deepSubfolder)
        )
        XCTAssertFalse(model.submitInternalFileDrop(belowSourceRequest), "Hand-built request targeting a path below a dragged folder must be refused")
        XCTAssertNil(model.mutationState)
        XCTAssertTrue(model.queuedFileOperations.isEmpty)
        XCTAssertTrue(runner.invocations.isEmpty)

        let validEndpoint = FileTableDropEndpoint(
            panelID: .left,
            tabID: tabID,
            directory: sourceDir,
            capability: .localFilesystem
        )
        let validRequest = try XCTUnwrap(FileDropPlanner.makeRequest(
            sources: [fileSource],
            target: validEndpoint,
            targetDirectory: subfolder,
            modifiers: FileDropModifiers(),
            sourceOperationMask: [.copy, .move]
        ))
        XCTAssertTrue(model.submitInternalFileDrop(validRequest), "Same-tab drop into subfolder must be accepted")
        try await waitForInvocationCount(1, runner: runner)
        runner.finishNext()
        try await waitForMutationToFinish(model)
    }
}
