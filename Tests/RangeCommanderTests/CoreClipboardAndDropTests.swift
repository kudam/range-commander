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
    func testFileClipboardSupportsFinderCopyButNeverFinderMove() throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let sourceDirectory = root.appendingPathComponent("finder-clipboard", isDirectory: true)
        let targetDirectory = root.appendingPathComponent("finder-target", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        let source = sourceDirectory.appendingPathComponent("from-finder.txt")
        try Data("Finder content".utf8).write(to: source)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("finder-clipboard-\(UUID().uuidString)"))
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([source as NSURL]))

        let target = FileTableDropEndpoint(panelID: .left, tabID: UUID(), directory: targetDirectory,
                                           capability: .localFilesystem)
        let request = try FileClipboard.request(from: pasteboard, target: target, operation: .copy)
        XCTAssertNil(request.ownershipID)
        XCTAssertEqual(request.sourceURLs.map(physicalFilePath), [source].map(physicalFilePath))
        XCTAssertThrowsError(try FileClipboard.request(from: pasteboard, target: target, operation: .move))

        let invalidOwned = NSPasteboard(name: NSPasteboard.Name("invalid-owned-clipboard-\(UUID().uuidString)"))
        try FileClipboard.copy([source], to: invalidOwned)
        XCTAssertNil(ExternalFileDropPlanner.sourceURLs(from: invalidOwned),
                     "Owned clipboard entries must never fall back to external drag-copy parsing")
    }

    func testFileContextMenuEligibilityExcludesRemoteAndArchiveEntries() throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let fileURL = root.appendingPathComponent("context-file.txt")
        let directoryURL = root.appendingPathComponent("context-folder", isDirectory: true)
        try Data("context".utf8).write(to: fileURL)
        try FileManager.default.createDirectory(at: directoryURL, withIntermediateDirectories: false)
        let file = try FileEntry(url: fileURL)
        let directory = try FileEntry(url: directoryURL)
        let ftp = FileEntry(remoteURL: URL(string: "ftp://example.test/file.txt")!, name: "file.txt",
                            isDirectory: false, size: 1, modified: nil)
        let archiveMember = FileEntry(remoteURL: URL(fileURLWithPath: "/.__range_commander_archive_entries__/member"),
                                      name: "member.txt", isDirectory: false, size: 1, modified: nil)

        XCTAssertEqual(FileContextMenuEligibility.openWithURL(for: [file], capability: .localFilesystem), fileURL)
        XCTAssertNil(FileContextMenuEligibility.openWithURL(for: [directory], capability: .localFilesystem))
        XCTAssertEqual(FileContextMenuEligibility.filesystemURLs(for: [file, directory], capability: .localFilesystem),
                       [fileURL, directoryURL])
        XCTAssertEqual(FileContextMenuEligibility.filesystemURLs(for: [ftp], capability: .localFilesystem), [])
        XCTAssertEqual(FileContextMenuEligibility.filesystemURLs(for: [archiveMember], capability: .unavailable), [])
        XCTAssertNil(FileContextMenuEligibility.openWithURL(for: [file, directory], capability: .localFilesystem))
    }

    func testItemInformationReportsRegularFilePathAndLogicalSize() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileURL = root.appendingPathComponent("item-info.txt")
        try Data("inspector".utf8).write(to: fileURL)

        let information = try ItemInformationReader().read(at: fileURL)
        XCTAssertEqual(information.name, "item-info.txt")
        XCTAssertEqual(information.path, fileURL.standardizedFileURL.path)
        XCTAssertEqual(information.kind, .file)
        XCTAssertEqual(information.logicalSize, 9)
        XCTAssertNotNil(information.creationDate)
        XCTAssertNotNil(information.modificationDate)
        XCTAssertNil(information.symbolicLinkTarget)
    }

    func testItemInformationDoesNotReportDirectoryEntrySizeAsContentSize() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let directory = root.appendingPathComponent("folder", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try Data(repeating: 1, count: 8192).write(to: directory.appendingPathComponent("large.bin"))

        let information = try ItemInformationReader().read(at: directory)
        XCTAssertEqual(information.kind, .folder)
        XCTAssertNil(information.logicalSize)
    }

    func testItemInformationReadsSymlinkTargetWithoutFollowingItForSize() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let target = root.appendingPathComponent("large-target.bin")
        let link = root.appendingPathComponent("target-link")
        try Data(repeating: 1, count: 16_384).write(to: target)
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: target)

        let information = try ItemInformationReader().read(at: link)
        XCTAssertEqual(information.path, link.standardizedFileURL.path)
        XCTAssertEqual(information.kind, .symbolicLink)
        XCTAssertNil(information.logicalSize)
        XCTAssertEqual(information.symbolicLinkTarget, target.path)
    }

    func testItemInformationReportsUnavailableAfterCapturedPathIsRemoved() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileURL = root.appendingPathComponent("removed.txt")
        try Data("gone".utf8).write(to: fileURL)
        let capturedURL = fileURL.standardizedFileURL
        try FileManager.default.removeItem(at: fileURL)

        XCTAssertThrowsError(try ItemInformationReader().read(at: capturedURL)) { error in
            XCTAssertEqual(error as? ItemInformationError, .itemUnavailable)
        }
    }

    func testItemInformationEligibilityRejectsVirtualItemsAndMultiSelection() throws {
        let root = try temporaryDirectory()
        defer { try? FileManager.default.removeItem(at: root) }
        let fileURL = root.appendingPathComponent("inspect.txt")
        try Data("data".utf8).write(to: fileURL)
        let local = try FileEntry(url: fileURL)
        let ftp = FileEntry(remoteURL: URL(string: "ftp://example.test/inspect.txt")!, name: "inspect.txt",
                            isDirectory: false, size: 4, modified: nil)
        let archive = FileEntry(remoteURL: URL(fileURLWithPath: "/.__range_commander_archive_entries__/inspect.txt"),
                                name: "inspect.txt", isDirectory: false, size: 4, modified: nil)

        XCTAssertEqual(FileContextMenuEligibility.informationURL(for: [local], capability: .localFilesystem), fileURL)
        XCTAssertEqual(FileContextMenuEligibility.informationURL(for: [local], capability: .mountedSMB), fileURL)
        XCTAssertNil(FileContextMenuEligibility.informationURL(for: [ftp], capability: .unavailable))
        XCTAssertNil(FileContextMenuEligibility.informationURL(for: [archive], capability: .unavailable))
        XCTAssertNil(FileContextMenuEligibility.informationURL(for: [local, local], capability: .localFilesystem))
    }

    func testItemInformationKeepsCapturedPanelAndTabAfterActivePanelChanges() async throws {
        let root = try temporaryDirectory()
        let other = try temporaryDirectory()
        defer {
            try? FileManager.default.removeItem(at: root)
            try? FileManager.default.removeItem(at: other)
        }
        let fileURL = root.appendingPathComponent("captured.txt")
        try Data("capture".utf8).write(to: fileURL)
        let model = AppModel(userDefaults: isolatedSessionDefaults())
        model.leftPanel.navigate(to: root)
        try await waitForPanel(model.leftPanel)
        let entry = try FileEntry(url: fileURL)
        model.leftPanel.selection = [entry.id]

        model.showItemInformation(in: model.leftPanel, panelID: .left, capability: .localFilesystem)
        let capturedTabID = model.leftPanel.id
        model.activate(.right)
        model.rightPanel.navigate(to: other)

        for _ in 0..<100 {
            if case .loaded = model.itemInformationPresentation?.status { break }
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        let presentation = try XCTUnwrap(model.itemInformationPresentation)
        XCTAssertEqual(presentation.url, fileURL.standardizedFileURL)
        XCTAssertEqual(presentation.sourcePanelID, .left)
        XCTAssertEqual(presentation.sourceTabID, capturedTabID)
        guard case .loaded(let information) = presentation.status else {
            return XCTFail("Expected captured item information to finish loading")
        }
        XCTAssertEqual(information.path, fileURL.standardizedFileURL.path)
        model.dismissItemInformation()
    }

    func testFileContextMenuRightClickRoutingPreservesMultiSelectionAndParentRow() {
        let selectedRows = IndexSet([1, 3])
        XCTAssertNil(FileContextMenuEventRouting.rowsToSelect(onRightClick: 1, selectedRows: selectedRows),
                     "Right-clicking a selected row preserves the whole selection")
        XCTAssertEqual(FileContextMenuEventRouting.rowsToSelect(onRightClick: 2, selectedRows: selectedRows),
                       IndexSet(integer: 2), "Right-clicking an unselected row selects only that row")
        XCTAssertNil(FileContextMenuEventRouting.rowsToSelect(onRightClick: -1, selectedRows: selectedRows),
                     "Blank areas are handled by the clip view")
        XCTAssertTrue(FileContextMenuEventRouting.clearsSelectionOnRightClick(tableRow: -1))
        XCTAssertFalse(FileContextMenuEventRouting.clearsSelectionOnRightClick(tableRow: 0))
        XCTAssertEqual(FileTableSelection.entryIDs(for: IndexSet(integer: 0), entries: [], showsParentRow: true), [],
                       "The parent row does not become a selected file entry")
    }

    func testContextMenuPasteTargetsItsPaneWhenAnotherPaneIsActive() async throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let sourceDirectory = root.appendingPathComponent("context-paste-source", isDirectory: true)
        let leftTarget = root.appendingPathComponent("context-paste-left", isDirectory: true)
        let rightTarget = root.appendingPathComponent("context-paste-right", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: leftTarget, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: rightTarget, withIntermediateDirectories: true)
        let source = sourceDirectory.appendingPathComponent("context.txt")
        try Data("context paste".utf8).write(to: source)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("context-paste-\(UUID().uuidString)"))
        try FileClipboard.copy([source], to: pasteboard)
        let model = AppModel(previewService: QuickLookPreviewService(), userDefaults: isolatedSessionDefaults(), fileClipboardPasteboard: pasteboard)
        model.activePanel(for: .left).navigate(to: leftTarget)
        model.activePanel(for: .right).navigate(to: rightTarget)
        try await waitForPanel(model.activePanel(for: .left))
        try await waitForPanel(model.activePanel(for: .right))
        model.activate(.right)

        model.pasteClipboard(in: .left)
        try await waitForMutationToFinish(model)

        XCTAssertEqual(try Data(contentsOf: leftTarget.appendingPathComponent("context.txt")), Data("context paste".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: rightTarget.appendingPathComponent("context.txt").path))
    }

    func testFileClipboardPrivateEntryTypesCannotFallBackToExternalImport() throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let sourceDirectory = root.appendingPathComponent("private-clipboard-source", isDirectory: true)
        let targetDirectory = root.appendingPathComponent("private-clipboard-target", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        let target = FileTableDropEndpoint(panelID: .right, tabID: UUID(), directory: targetDirectory,
                                           capability: .localFilesystem)

        func replaceSourceInode(_ source: URL) throws {
            let originalIdentity = try FileObjectIdentity.capture(at: source)
            let replacement = sourceDirectory.appendingPathComponent("replacement-\(UUID().uuidString).tmp")
            try Data("replacement content".utf8).write(to: replacement)
            try FileManager.default.removeItem(at: source)
            try FileManager.default.moveItem(at: replacement, to: source)
            XCTAssertNotEqual(try FileObjectIdentity.capture(at: source), originalIdentity)
        }

        func assertStale(_ pasteboard: NSPasteboard, operation: ClipboardFileOperation,
                         file: StaticString = #filePath, line: UInt = #line) {
            XCTAssertThrowsError(try FileClipboard.request(from: pasteboard, target: target, operation: operation),
                                 "Private clipboard representations must never become external imports",
                                 file: file, line: line) { error in
                guard let clipboardError = error as? FileClipboardError else {
                    return XCTFail("Expected FileClipboardError.staleContents, got \(String(reflecting: type(of: error)))",
                                   file: file, line: line)
                }
                guard case .staleContents = clipboardError else {
                    return XCTFail("Expected staleContents, got \(String(reflecting: clipboardError))",
                                   file: file, line: line)
                }
            }
        }

        let missingOwnerSource = sourceDirectory.appendingPathComponent("missing-owner.txt")
        try Data("original missing-owner".utf8).write(to: missingOwnerSource)
        let missingOwnerBoard = NSPasteboard(name: NSPasteboard.Name("missing-owner-\(UUID().uuidString)"))
        try FileClipboard.copy([missingOwnerSource], to: missingOwnerBoard)
        let originalMissingOwnerItem = try XCTUnwrap(missingOwnerBoard.pasteboardItems?.first)
        let missingOwnerURL = try XCTUnwrap(originalMissingOwnerItem.string(forType: .fileURL))
        let missingOwnerEntryID = try XCTUnwrap(originalMissingOwnerItem.string(forType: FileClipboard.entryType))
        let missingOwnerItem = NSPasteboardItem()
        missingOwnerItem.setString(missingOwnerURL, forType: .fileURL)
        missingOwnerItem.setString(missingOwnerEntryID, forType: FileClipboard.entryType)
        missingOwnerBoard.clearContents()
        XCTAssertTrue(missingOwnerBoard.writeObjects([missingOwnerItem]))
        try replaceSourceInode(missingOwnerSource)
        assertStale(missingOwnerBoard, operation: .copy)
        assertStale(missingOwnerBoard, operation: .move)

        let unreadableOwnerSource = sourceDirectory.appendingPathComponent("unreadable-owner.txt")
        try Data("original unreadable-owner".utf8).write(to: unreadableOwnerSource)
        let unreadableOwnerBoard = NSPasteboard(name: NSPasteboard.Name("unreadable-owner-\(UUID().uuidString)"))
        try FileClipboard.copy([unreadableOwnerSource], to: unreadableOwnerBoard)
        let originalUnreadableItem = try XCTUnwrap(unreadableOwnerBoard.pasteboardItems?.first)
        let unreadableURL = try XCTUnwrap(originalUnreadableItem.string(forType: .fileURL))
        let unreadableEntryID = try XCTUnwrap(originalUnreadableItem.string(forType: FileClipboard.entryType))
        let unreadableOwnerItem = NSPasteboardItem()
        unreadableOwnerItem.setString(unreadableURL, forType: .fileURL)
        unreadableOwnerItem.setString(unreadableEntryID, forType: FileClipboard.entryType)
        unreadableOwnerItem.setData(Data([0xff, 0xfe]), forType: FileClipboard.ownershipType)
        unreadableOwnerBoard.clearContents()
        XCTAssertTrue(unreadableOwnerBoard.writeObjects([unreadableOwnerItem]))
        let declaredUnreadableItem = try XCTUnwrap(unreadableOwnerBoard.pasteboardItems?.first)
        XCTAssertTrue(declaredUnreadableItem.types.contains(FileClipboard.ownershipType))
        XCTAssertNil(declaredUnreadableItem.string(forType: FileClipboard.ownershipType))
        try replaceSourceInode(unreadableOwnerSource)
        assertStale(unreadableOwnerBoard, operation: .copy)
        assertStale(unreadableOwnerBoard, operation: .move)
    }

    func testFileClipboardBindsMoveAuthorityToExactContentsAndSourceIdentity() throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let sourceDirectory = root.appendingPathComponent("owned-clipboard", isDirectory: true)
        let targetDirectory = root.appendingPathComponent("owned-target", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        let first = sourceDirectory.appendingPathComponent("first.txt")
        let second = sourceDirectory.appendingPathComponent("second.txt")
        let folder = sourceDirectory.appendingPathComponent("folder", isDirectory: true)
        try Data("first".utf8).write(to: first)
        try Data("second".utf8).write(to: second)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data("child".utf8).write(to: folder.appendingPathComponent("child.txt"))
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("owned-clipboard-\(UUID().uuidString)"))
        try FileClipboard.copy([first, folder], to: pasteboard)
        let target = FileTableDropEndpoint(panelID: .right, tabID: UUID(), directory: targetDirectory,
                                           capability: .localFilesystem)

        let move = try FileClipboard.request(from: pasteboard, target: target, operation: .move)
        XCTAssertNotNil(move.ownershipID)
        XCTAssertEqual(move.sourceURLs.map(physicalFilePath), [first, folder].map(physicalFilePath))
        let initialCount = pasteboard.changeCount
        let initialRepresentations = pasteboard.pasteboardItems?.compactMap { $0.string(forType: .fileURL) }
        let firstAliasPath = first.path.replacingOccurrences(of: "/private/var/", with: "/var/")
        let firstAlias = URL(fileURLWithPath: firstAliasPath)
        let partialMove = ClipboardFileOperationRequest(
            operation: .move,
            sourceURLs: [firstAlias],
            sourceIdentities: [move.sourceIdentities[0]],
            targetDirectory: move.targetDirectory,
            targetIdentity: move.targetIdentity,
            ownershipID: move.ownershipID,
            pasteboardIdentity: move.pasteboardIdentity,
            pasteboardChangeCount: move.pasteboardChangeCount,
            entryIDs: [move.entryIDs[0]],
            reservationID: nil
        )
        let reservation = try XCTUnwrap(FileClipboard.reserveMove(partialMove, pasteboard: pasteboard))
        FileClipboard.completeReservation(reservation)
        XCTAssertEqual(pasteboard.changeCount, initialCount, "Move completion must not rewrite the system pasteboard")
        XCTAssertEqual(pasteboard.pasteboardItems?.compactMap { $0.string(forType: .fileURL) }, initialRepresentations)
        let remaining = try FileClipboard.request(from: pasteboard, target: target, operation: .move)
        XCTAssertEqual(remaining.sourceURLs.map(physicalFilePath), [folder].map(physicalFilePath),
                       "Consuming one moved item preserves unrelated owned clipboard entries")

        FileClipboard.releaseReservation(try XCTUnwrap(FileClipboard.reserveMove(remaining, pasteboard: pasteboard)), invalidate: false)
        let copy = try FileClipboard.request(from: pasteboard, target: target, operation: .copy)
        XCTAssertEqual(copy.sourceURLs.map(physicalFilePath), [folder].map(physicalFilePath),
                       "Consumed entries remain unavailable to subsequent copy requests")

        let replacementBoard = NSPasteboard(name: NSPasteboard.Name("replaced-clipboard-\(UUID().uuidString)"))
        try FileClipboard.copy([second], to: replacementBoard)
        replacementBoard.clearContents()
        XCTAssertTrue(replacementBoard.writeObjects([second as NSURL]))
        XCTAssertThrowsError(try FileClipboard.request(from: replacementBoard, target: target, operation: .move),
                             "Replacing the pasteboard contents must revoke Move Here authority")

        let staleBoard = NSPasteboard(name: NSPasteboard.Name("stale-source-clipboard-\(UUID().uuidString)"))
        try FileClipboard.copy([second], to: staleBoard)
        try FileManager.default.removeItem(at: second)
        try Data("new inode".utf8).write(to: second)
        XCTAssertThrowsError(try FileClipboard.request(from: staleBoard, target: target, operation: .copy),
                             "An app-owned item whose identity changed cannot fall back to imported file URLs")
    }

    func testClipboardPasteUsesCapturedDestinationAndSupportsUndo() async throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let sourceDirectory = root.appendingPathComponent("clipboard-source", isDirectory: true)
        let targetDirectory = root.appendingPathComponent("clipboard-destination", isDirectory: true)
        let otherDirectory = root.appendingPathComponent("clipboard-other", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherDirectory, withIntermediateDirectories: true)
        let first = sourceDirectory.appendingPathComponent("one.txt")
        let second = sourceDirectory.appendingPathComponent("two.txt")
        try Data("one".utf8).write(to: first)
        try Data("two".utf8).write(to: second)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("clipboard-paste-\(UUID().uuidString)"))
        try FileClipboard.copy([first, second], to: pasteboard)

        let model = AppModel(userDefaults: isolatedSessionDefaults())
        model.activePanel(for: .right).navigate(to: targetDirectory)
        try await waitForPanel(model.activePanel(for: .right))
        let endpoint = FileTableDropEndpoint(panelID: .right, tabID: model.activePanel(for: .right).id,
                                             directory: targetDirectory, capability: .localFilesystem)
        let request = try FileClipboard.request(from: pasteboard, target: endpoint, operation: .copy)
        XCTAssertTrue(model.submitClipboardFileOperation(request))
        model.activePanel(for: .right).navigate(to: otherDirectory)
        try await waitForPanel(model.activePanel(for: .right))
        try await waitForMutationToFinish(model)

        XCTAssertEqual(try Data(contentsOf: targetDirectory.appendingPathComponent("one.txt")), Data("one".utf8))
        XCTAssertEqual(try Data(contentsOf: targetDirectory.appendingPathComponent("two.txt")), Data("two".utf8))
        XCTAssertFalse(FileManager.default.fileExists(atPath: otherDirectory.appendingPathComponent("one.txt").path))
        XCTAssertEqual(try Data(contentsOf: first), Data("one".utf8))
        XCTAssertTrue(model.history.canUndo)
        model.undo()
        try await waitForMutationToFinish(model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetDirectory.appendingPathComponent("one.txt").path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: targetDirectory.appendingPathComponent("two.txt").path))
    }

    func testMoveHereCannotBeQueuedTwiceAndConsumesOnlyItsOwnedEntry() async throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let sourceDirectory = root.appendingPathComponent("move-clipboard-source", isDirectory: true)
        let targetDirectory = root.appendingPathComponent("move-clipboard-target", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        let first = sourceDirectory.appendingPathComponent("first.txt")
        let second = sourceDirectory.appendingPathComponent("second.txt")
        try Data("first".utf8).write(to: first)
        try Data("second".utf8).write(to: second)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("clipboard-move-\(UUID().uuidString)"))
        try FileClipboard.copy([first, second], to: pasteboard)
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                             fileClipboardPasteboard: pasteboard)
        let secondWindowModel = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                                         fileClipboardPasteboard: pasteboard)
        let endpoint = FileTableDropEndpoint(panelID: .right, tabID: model.rightPanel.id,
                                             directory: targetDirectory, capability: .localFilesystem)
        let request = try FileClipboard.request(from: pasteboard, target: endpoint, operation: .move)

        XCTAssertTrue(model.submitClipboardFileOperation(request))
        XCTAssertFalse(model.submitClipboardFileOperation(request), "A second move request for the same clipboard cannot be queued")
        XCTAssertFalse(secondWindowModel.submitClipboardFileOperation(request), "Shared move authority must reject the same request from another window")
        try await waitForMutationToFinish(model)

        XCTAssertFalse(FileManager.default.fileExists(atPath: first.path))
        XCTAssertFalse(FileManager.default.fileExists(atPath: second.path))
        XCTAssertEqual(try Data(contentsOf: targetDirectory.appendingPathComponent("first.txt")), Data("first".utf8))
        XCTAssertEqual(try Data(contentsOf: targetDirectory.appendingPathComponent("second.txt")), Data("second".utf8))
        XCTAssertTrue(FileClipboard.isFileURLClipboard(pasteboard), "Move Here preserves the exact system clipboard contents")
        XCTAssertTrue(model.history.canUndo)
        model.undo()
        try await waitForMutationToFinish(model)
        XCTAssertTrue(FileManager.default.fileExists(atPath: first.path), "Undo restores the moved source")
        XCTAssertThrowsError(try FileClipboard.request(from: pasteboard, target: endpoint, operation: .copy),
                             "Undo does not restore clipboard authority, even though the source path now exists again")
    }

    func testCancelledMoveInvalidatesAuthorityAndQueuedRemovalReleasesReservation() async throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let sourceDirectory = root.appendingPathComponent("clipboard-reservation-source", isDirectory: true)
        let targetDirectory = root.appendingPathComponent("clipboard-reservation-target", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        let first = sourceDirectory.appendingPathComponent("first.txt")
        let second = sourceDirectory.appendingPathComponent("second.txt")
        try Data("first".utf8).write(to: first)
        try Data("second".utf8).write(to: second)
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("clipboard-reservation-\(UUID().uuidString)"))
        let runner = ControlledFileOperationRunner()
        let model = AppModel(previewService: InertPreviewService(), userDefaults: isolatedSessionDefaults(),
                             fileOperationRunner: runner, fileClipboardPasteboard: pasteboard)
        let endpoint = FileTableDropEndpoint(panelID: .right, tabID: model.rightPanel.id,
                                             directory: targetDirectory, capability: .localFilesystem)

        try FileClipboard.copy([first], to: pasteboard)
        let cancelledRequest = try FileClipboard.request(from: pasteboard, target: endpoint, operation: .move)
        XCTAssertTrue(model.submitClipboardFileOperation(cancelledRequest))
        for _ in 0..<200 where runner.invocations.isEmpty { try await Task.sleep(nanoseconds: 5_000_000) }
        XCTAssertEqual(runner.invocations.count, 1)
        model.cancelFileOperation()
        for _ in 0..<500 where model.mutationState != nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(model.mutationState, "Cancelled move should leave the active mutation state")
        XCTAssertThrowsError(try FileClipboard.request(from: pasteboard, target: endpoint, operation: .move),
                             "A cancelled move requires a fresh Copy before Move Here can be used")

        try FileClipboard.copy([first], to: pasteboard)
        let activeRequest = try FileClipboard.request(from: pasteboard, target: endpoint, operation: .move)
        XCTAssertTrue(model.submitClipboardFileOperation(activeRequest))
        for _ in 0..<200 where runner.invocations.count < 2 { try await Task.sleep(nanoseconds: 5_000_000) }
        try FileClipboard.copy([second], to: pasteboard)
        let queuedRequest = try FileClipboard.request(from: pasteboard, target: endpoint, operation: .move)
        XCTAssertTrue(model.submitClipboardFileOperation(queuedRequest))
        runner.finishNext(error: NSError(domain: "ClipboardTest", code: 1))
        for _ in 0..<500 where model.mutationState != nil { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertNil(model.mutationState, "Failed move should leave the active mutation state")
        XCTAssertTrue(model.isFileOperationQueuePaused)
        model.discardFileOperationQueue()

        let released = try FileClipboard.request(from: pasteboard, target: endpoint, operation: .move)
        XCTAssertEqual(released.sourceURLs.map(physicalFilePath), [second].map(physicalFilePath),
                       "Removing a queued move releases its reserved entries")
    }

    func testExternalFileDropQueuesIdentityCheckedCopyToCapturedTabAndPath() async throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let sourceDirectory = root.appendingPathComponent("finder-source", isDirectory: true)
        let targetDirectory = root.appendingPathComponent("captured-target", isDirectory: true)
        let otherDirectory = root.appendingPathComponent("other-active-tab", isDirectory: true)
        try FileManager.default.createDirectory(at: sourceDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: targetDirectory, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherDirectory, withIntermediateDirectories: true)
        let source = sourceDirectory.appendingPathComponent("sample.txt")
        let bytes = Data("Finder copy".utf8)
        try bytes.write(to: source)

        let model = AppModel(userDefaults: isolatedSessionDefaults())
        model.rightPanel.navigate(to: targetDirectory)
        try await waitForPanel(model.rightPanel)
        let targetTabID = model.rightPanel.id
        let endpoint = FileTableDropEndpoint(panelID: .right, tabID: targetTabID,
                                             directory: targetDirectory, capability: .localFilesystem)
        let request = try XCTUnwrap(ExternalFileDropPlanner.makeRequest(
            urls: [source], target: endpoint, targetDirectory: targetDirectory
        ))
        model.createTab(in: .right)
        let alternateTab = model.activePanel(for: .right)
        alternateTab.navigate(to: otherDirectory)
        try await waitForPanel(alternateTab)
        XCTAssertNotEqual(alternateTab.id, request.targetTabID)
        XCTAssertEqual(model.activePanel(for: .right).id, alternateTab.id)
        XCTAssertTrue(model.submitExternalFileDrop(request))
        try await waitForMutationToFinish(model)

        XCTAssertEqual(try Data(contentsOf: targetDirectory.appendingPathComponent("sample.txt")), bytes)
        XCTAssertEqual(try Data(contentsOf: source), bytes, "External drop copies and preserves its source")
        XCTAssertEqual(request.targetTabID, targetTabID, "The drop keeps its original tab after a different tab becomes active")
        XCTAssertEqual(request.targetDirectory.path, FileDropPlanner.physicalSystemAliasURL(targetDirectory).path)
        XCTAssertTrue(model.queuedFileOperations.isEmpty)
        XCTAssertNil(model.mutationState)
    }

    func testFileClipboardRequestSameFolderCopyDuplicatesAndRejectsMoveAndMixedFolders() throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let folder = root.appendingPathComponent("same-folder", isDirectory: true)
        let otherFolder = root.appendingPathComponent("other-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: otherFolder, withIntermediateDirectories: true)
        let first = folder.appendingPathComponent("a.txt")
        let second = folder.appendingPathComponent("b.txt")
        let external = otherFolder.appendingPathComponent("c.txt")
        try Data("a".utf8).write(to: first)
        try Data("b".utf8).write(to: second)
        try Data("c".utf8).write(to: external)

        let target = FileTableDropEndpoint(panelID: .left, tabID: UUID(), directory: folder,
                                           capability: .localFilesystem)

        let sameFolderBoard = NSPasteboard(name: NSPasteboard.Name("same-folder-copy-\(UUID().uuidString)"))
        try FileClipboard.copy([first, second], to: sameFolderBoard)
        let duplicateRequest = try FileClipboard.request(from: sameFolderBoard, target: target, operation: .copy)
        XCTAssertTrue(duplicateRequest.duplicatesInPlace)
        XCTAssertEqual(duplicateRequest.operation, .copy)
        XCTAssertEqual(duplicateRequest.sourceURLs.map(physicalFilePath), [first, second].map(physicalFilePath))
        XCTAssertEqual(physicalFilePath(duplicateRequest.targetDirectory), physicalFilePath(folder))

        XCTAssertThrowsError(try FileClipboard.request(from: sameFolderBoard, target: target, operation: .move)) { error in
            guard let clipboardError = error as? FileClipboardError, case .unsupportedItems = clipboardError else {
                return XCTFail("Expected FileClipboardError.unsupportedItems, got \(String(reflecting: error))")
            }
        }

        let mixedBoard = NSPasteboard(name: NSPasteboard.Name("mixed-folder-copy-\(UUID().uuidString)"))
        try FileClipboard.copy([first, external], to: mixedBoard)
        XCTAssertThrowsError(try FileClipboard.request(from: mixedBoard, target: target, operation: .copy)) { error in
            guard let clipboardError = error as? FileClipboardError, case .unsupportedItems = clipboardError else {
                return XCTFail("Expected FileClipboardError.unsupportedItems for mixed folders, got \(String(reflecting: error))")
            }
        }

        XCTAssertNil(ExternalFileDropPlanner.makeRequest(urls: [first], target: target, targetDirectory: folder),
                     "External drops into the same folder must remain refused")
    }

    func testClipboardSameFolderPasteDuplicatesWithNamingAndUndoAndRejectsMoveHere() async throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let folder = root.appendingPathComponent("paste-dup", isDirectory: true)
        let subFolder = folder.appendingPathComponent("f", isDirectory: true)
        try FileManager.default.createDirectory(at: subFolder, withIntermediateDirectories: true)
        let file = folder.appendingPathComponent("a.txt")
        let nestedFile = subFolder.appendingPathComponent("inside.txt")
        try Data("alpha".utf8).write(to: file)
        try Data("inside-folder".utf8).write(to: nestedFile)

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("same-folder-paste-\(UUID().uuidString)"))
        try FileClipboard.copy([file, subFolder], to: pasteboard)
        let model = AppModel(
            previewService: InertPreviewService(),
            userDefaults: isolatedSessionDefaults(),
            fileClipboardPasteboard: pasteboard
        )
        model.activePanel(for: .left).navigate(to: folder)
        try await waitForPanel(model.activePanel(for: .left))
        model.activate(.left)

        model.pasteClipboard(in: .left)
        try await waitUntil("all duplicate paste copies to finish") {
            !model.isMutationBusy && model.queuedFileOperations.isEmpty
        }

        let firstCopy = folder.appendingPathComponent("a copy.txt")
        let folderCopy = folder.appendingPathComponent("f copy", isDirectory: true)
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(try Data(contentsOf: file), Data("alpha".utf8))
        XCTAssertEqual(try Data(contentsOf: nestedFile), Data("inside-folder".utf8))
        XCTAssertEqual(try Data(contentsOf: firstCopy), Data("alpha".utf8))
        XCTAssertEqual(try Data(contentsOf: folderCopy.appendingPathComponent("inside.txt")), Data("inside-folder".utf8))

        // Overwrite `a copy.txt` with distinct content, then paste again -> must create `a copy 2.txt` and leave `a copy.txt` untouched.
        try Data("existing-copy-content".utf8).write(to: firstCopy)
        let existingCopyIdentity = try FileObjectIdentity.capture(at: firstCopy)
        try FileClipboard.copy([file], to: pasteboard)

        model.pasteClipboard(in: .left)
        try await waitUntil("second duplicate paste to finish") {
            !model.isMutationBusy && model.queuedFileOperations.isEmpty
        }

        let secondCopy = folder.appendingPathComponent("a copy 2.txt")
        XCTAssertEqual(try Data(contentsOf: secondCopy), Data("alpha".utf8))
        XCTAssertEqual(try Data(contentsOf: firstCopy), Data("existing-copy-content".utf8))
        XCTAssertEqual(try FileObjectIdentity.capture(at: firstCopy), existingCopyIdentity)

        // Undo removes `a copy 2.txt`, then `f copy` (one Undo step per duplicated item).
        XCTAssertTrue(model.history.canUndo)
        model.undo()
        try await waitForMutationToFinish(model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: secondCopy.path))
        XCTAssertEqual(try Data(contentsOf: firstCopy), Data("existing-copy-content".utf8))
        XCTAssertTrue(FileManager.default.fileExists(atPath: folderCopy.path))

        XCTAssertTrue(model.history.canUndo)
        model.undo()
        try await waitForMutationToFinish(model)
        XCTAssertFalse(FileManager.default.fileExists(atPath: folderCopy.path))
        XCTAssertEqual(try Data(contentsOf: file), Data("alpha".utf8))
        XCTAssertEqual(try Data(contentsOf: nestedFile), Data("inside-folder".utf8))

        // Move Here in the same folder is still refused and changes nothing.
        model.errorMessage = nil
        model.pasteClipboard(in: .left, moveHere: true)
        XCTAssertNotNil(model.errorMessage)
        XCTAssertFalse(model.isMutationBusy)
        XCTAssertTrue(model.queuedFileOperations.isEmpty)
        XCTAssertEqual(try Data(contentsOf: file), Data("alpha".utf8))
        XCTAssertEqual(try Data(contentsOf: firstCopy), Data("existing-copy-content".utf8))
    }

    func testClipboardSameFolderPasteKeepBothWhenChosenNameBecomesOccupiedWithoutPrompt() async throws {
        let root = try temporaryDirectory().resolvingSymlinksInPath()
        let folder = root.appendingPathComponent("paste-race", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let source = folder.appendingPathComponent("a.txt")
        try Data("original".utf8).write(to: source)
        let occupied = folder.appendingPathComponent("a copy.txt")

        let history = OperationHistory()
        let safeOperations = SafeFileOperations(history: history, calls: FileOperationCalls(trash: { item in
            XCTFail("Duplicate paste with keepBothOnConflict must never send anything to Trash: \(item.path)")
            throw CocoaError(.featureUnsupported)
        }))
        var occupiedIdentity: FileObjectIdentity?
        let runner = BeforeCopyInterceptingRunner(operations: safeOperations) {
            try Data("occupied-before-run".utf8).write(to: occupied)
            occupiedIdentity = try FileObjectIdentity.capture(at: occupied)
        }

        let previousRunPrompt = AppModel.runPrompt
        var promptCount = 0
        AppModel.runPrompt = { _ in
            promptCount += 1
            XCTFail("Duplicate paste must never open a conflict prompt")
            return .cancel
        }
        defer { AppModel.runPrompt = previousRunPrompt }

        let resolverCalls = LockedFlag()
        let pasteboard = NSPasteboard(name: NSPasteboard.Name("same-folder-race-\(UUID().uuidString)"))
        try FileClipboard.copy([source], to: pasteboard)
        let model = AppModel(
            previewService: InertPreviewService(),
            userDefaults: isolatedSessionDefaults(),
            fileOperationRunner: runner,
            fileClipboardPasteboard: pasteboard,
            copyConflictResolver: { _, _ in
                resolverCalls.mark()
                XCTFail("Duplicate paste must not invoke the default conflict resolver")
                return CopyConflictDecision(choice: .cancel)
            }
        )
        model.activePanel(for: .left).navigate(to: folder)
        try await waitForPanel(model.activePanel(for: .left))
        model.activate(.left)

        model.pasteClipboard(in: .left)
        try await waitUntil("race duplicate paste to finish") {
            !model.isMutationBusy && model.queuedFileOperations.isEmpty
        }

        let keptBoth = folder.appendingPathComponent("a copy (2).txt")
        XCTAssertNil(model.errorMessage)
        XCTAssertEqual(promptCount, 0)
        XCTAssertFalse(resolverCalls.value)
        XCTAssertEqual(try Data(contentsOf: source), Data("original".utf8))
        XCTAssertEqual(try Data(contentsOf: occupied), Data("occupied-before-run".utf8))
        XCTAssertEqual(try FileObjectIdentity.capture(at: occupied), occupiedIdentity)
        XCTAssertEqual(try Data(contentsOf: keptBoth), Data("original".utf8))
    }
}

private final class LockedFlag: @unchecked Sendable {
    private let lock = NSLock()
    private var flag = false

    func mark() {
        lock.lock()
        flag = true
        lock.unlock()
    }

    var value: Bool {
        lock.lock()
        defer { lock.unlock() }
        return flag
    }
}

private final class BeforeCopyInterceptingRunner: FileOperationRunning {
    private let operations: SafeFileOperations
    private let onBeforeCopy: () throws -> Void

    init(operations: SafeFileOperations, onBeforeCopy: @escaping () throws -> Void) {
        self.operations = operations
        self.onBeforeCopy = onBeforeCopy
    }

    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws -> [CopyItemResult] {
        try await operations.copyAsync(sources, to: targetDirectory, progress: progress)
    }

    func copyAsync(_ sources: [URL], to targetDirectory: URL, expectedTargetIdentity: FileObjectIdentity,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws -> [CopyItemResult] {
        try await operations.copyAsync(sources, to: targetDirectory, expectedTargetIdentity: expectedTargetIdentity, progress: progress)
    }

    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult] {
        try await operations.copyAsync(sources, to: targetDirectory, progress: progress, resolveConflict: resolveConflict)
    }

    func copyAsync(_ sources: [URL], to targetDirectory: URL, destinationName: String?,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult] {
        try await operations.copyAsync(sources, to: targetDirectory, destinationName: destinationName,
                                       progress: progress, resolveConflict: resolveConflict)
    }

    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedSourceIdentities: [FileObjectIdentity], expectedTargetIdentity: FileObjectIdentity,
                   destinationName: String?, progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult] {
        try onBeforeCopy()
        return try await operations.copyAsync(
            sources,
            to: targetDirectory,
            expectedSourceIdentities: expectedSourceIdentities,
            expectedTargetIdentity: expectedTargetIdentity,
            destinationName: destinationName,
            progress: progress,
            resolveConflict: resolveConflict
        )
    }

    func moveAsync(_ sources: [URL], to targetDirectory: URL,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws {
        try await operations.moveAsync(sources, to: targetDirectory, progress: progress)
    }

    func copyAsync(_ sources: [URL], to targetDirectory: URL, quarantine: FileQuarantine?,
                   expectedSourceIdentities: [FileObjectIdentity]?, expectedTargetIdentity: FileObjectIdentity,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: CopyConflictResolver?) async throws -> [CopyItemResult] {
        try await operations.copyAsync(sources, to: targetDirectory, quarantine: quarantine,
                                       expectedSourceIdentities: expectedSourceIdentities,
                                       expectedTargetIdentity: expectedTargetIdentity,
                                       progress: progress, resolveConflict: resolveConflict)
    }

    func copyBatchAsync(_ plan: FolderCopyPlan,
                        progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws {
        try await operations.copyBatchAsync(plan, progress: progress)
    }

    func copyBatchAsync(_ plan: FolderCopyPlan,
                        progress: @Sendable @escaping (FileOperationProgress) -> Void,
                        resolveConflict: @escaping CopyConflictResolver) async throws {
        try await operations.copyBatchAsync(plan, progress: progress, resolveConflict: resolveConflict)
    }
}
