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
    func testFileTableExportsActualFileURLAndExcludesParentRow() throws {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("RangeCommanderDragOut-\(UUID().uuidString)", isDirectory: true)
        let nested = root.appendingPathComponent("Nested", isDirectory: true)
        try FileManager.default.createDirectory(at: nested, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }

        let entry = try FileEntry(url: nested)
        var selection: Set<String> = [entry.id]
        var activationCount = 0
        let coordinator = FileTableView.Coordinator(
            entries: [entry],
            selection: [],
            selectionBinding: Binding(get: { selection }, set: { selection = $0 }),
            parentRowSelected: false,
            quickSearchPreviewID: nil,
            isActive: false,
            exportCapability: .localFilesystem,
            colorScheme: .light,
            onActivate: { activationCount += 1 },
            onGoParent: {},
            onParentSelection: { _ in },
            onOpen: { _ in },
            showsParentRow: true
        )
        let table = NSTableView()

        XCTAssertNil(coordinator.tableView(table, pasteboardWriterForRow: 0), "The synthetic parent row is not draggable")
        XCTAssertNil(coordinator.tableView(table, pasteboardWriterForRow: 2), "Empty space is not draggable")
        guard let writer = coordinator.tableView(table, pasteboardWriterForRow: 1) else {
            return XCTFail("Expected a file URL pasteboard writer for the local directory")
        }

        let pasteboard = NSPasteboard(name: NSPasteboard.Name("RangeCommanderDragOut-\(UUID().uuidString)"))
        pasteboard.clearContents()
        XCTAssertTrue(pasteboard.writeObjects([writer]))
        XCTAssertEqual(pasteboard.string(forType: .fileURL), entry.url.absoluteString)
        XCTAssertEqual(activationCount, 1, "Dragging from an inactive panel activates it")
        XCTAssertEqual(selection, [entry.id], "Starting a drag preserves the existing selection")
    }

    func testSelectAllClearsParentStateAndKeepsNativeAndPanelSelectionsConsistent() throws {
        let root = try temporaryDirectory()
        let entries = (0..<3).map { index in
            FileEntry(remoteURL: root.appendingPathComponent("select-all-\(index).txt"),
                      name: "select-all-\(index).txt", isDirectory: false, size: 1, modified: nil)
        }
        let panel = PanelModel(directory: root)
        panel.setParentRowSelected(true)
        var activated = false
        let coordinator = FileTableView.Coordinator(
            entries: entries,
            selection: [],
            selectionBinding: Binding(get: { panel.selection }, set: { panel.selection = $0 }),
            parentRowSelected: true,
            onActivate: { activated = true },
            onParentSelection: panel.setParentRowSelected,
            onOpen: { _ in },
            showsParentRow: true
        )
        let table = NSTableView()
        table.allowsMultipleSelection = true
        table.dataSource = coordinator
        table.delegate = coordinator
        coordinator.tableView = table
        table.reloadData()
        table.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)

        coordinator.selectAllEntries()

        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integersIn: 1..<4))
        XCTAssertEqual(panel.selection, Set(entries.map(\.id)))
        XCTAssertFalse(panel.parentRowSelected)
        XCTAssertFalse(coordinator.parentRowSelected)
        XCTAssertTrue(activated)
        // Subsequent SwiftUI synchronization must retain all ordinary rows.
        coordinator.applySelection()
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integersIn: 1..<4))
    }

    func testSpaceTogglesPreviewWithoutDroppingHiddenCommittedSelection() throws {
        let root = try temporaryDirectory()
        let visible = FileEntry(remoteURL: root.appendingPathComponent("visible.txt"),
                                name: "visible.txt", isDirectory: false, size: 1, modified: nil)
        let hiddenID = root.appendingPathComponent("hidden.txt").path
        var committed: Set<String> = [hiddenID]
        let coordinator = FileTableView.Coordinator(
            entries: [visible], selection: committed,
            selectionBinding: Binding(get: { committed }, set: { committed = $0 }),
            quickSearchPreviewID: visible.id,
            onActivate: {}, onOpen: { _ in }, showsParentRow: true
        )
        let table = NSTableView()
        table.allowsMultipleSelection = true
        table.dataSource = coordinator
        table.delegate = coordinator
        coordinator.tableView = table
        coordinator.reloadRows()
        coordinator.applySelection()

        coordinator.toggleFocusedSelection()
        XCTAssertEqual(committed, [visible.id, hiddenID])
        XCTAssertEqual(table.selectedRowIndexes, IndexSet(integer: 1))
        coordinator.reloadRows()
        coordinator.applySelection()
        XCTAssertEqual(committed, [visible.id, hiddenID], "Reloading filtered rows must not rewrite selection")
        coordinator.toggleFocusedSelection()
        XCTAssertEqual(committed, [hiddenID])
        XCTAssertTrue(table.selectedRowIndexes.isEmpty)
    }

    func testSelectionSummaryDistinguishesKnownZeroUnknownFoldersAndOverflow() {
        let entries = [
            FileEntry(remoteURL: URL(fileURLWithPath: "/summary/zero"), name: "zero", isDirectory: false, size: 0, modified: nil),
            FileEntry(remoteURL: URL(fileURLWithPath: "/summary/known"), name: "known", isDirectory: false, size: 7, modified: nil),
            FileEntry(remoteURL: URL(fileURLWithPath: "/summary/missing"), name: "missing", isDirectory: false, size: nil, modified: nil),
            FileEntry(remoteURL: URL(fileURLWithPath: "/summary/folder"), name: "folder", isDirectory: true, size: 99_999, modified: nil),
            FileEntry(remoteURL: URL(fileURLWithPath: "/summary/special"), name: "special", isDirectory: false, size: 999, modified: nil, isRegularFile: false)
        ]
        let summary = PanelSelectionSummary.summarize(entries: entries, selectedIDs: Set(entries.map(\.id)), filter: "")
        XCTAssertEqual(summary.visibleCount, 5)
        XCTAssertEqual(summary.knownFileCount, 2)
        XCTAssertEqual(summary.knownFileBytes, 7)
        XCTAssertEqual(summary.folderCount, 1)
        XCTAssertEqual(summary.unavailableCount, 2)
        XCTAssertFalse(summary.sizeOverflowed)
        let huge = FileEntry(remoteURL: URL(fileURLWithPath: "/summary/huge"), name: "huge", isDirectory: false, size: Int64.max, modified: nil)
        let overflow = PanelSelectionSummary.summarize(entries: [huge, entries[1]], selectedIDs: [huge.id, entries[1].id], filter: "")
        XCTAssertEqual(overflow.knownFileBytes, Int64.max)
        XCTAssertTrue(overflow.sizeOverflowed)
    }

    /// #274: items without a known size are counted as such and never read as a known 0 bytes.
    func testSelectionSummaryTextNamesUnknownSizes() {
        func summary(visible: Int = 1, folders: Int = 0, unknown: Int = 0, files: Int = 0, bytes: Int64 = 0) -> PanelSelectionSummary {
            PanelSelectionSummary(visibleCount: visible, hiddenCount: 0, folderCount: folders, unavailableCount: unknown,
                                  knownFileCount: files, knownFileBytes: bytes, sizeOverflowed: false)
        }
        let cases: [(PanelSelectionSummary, en: String, cs: String)] = [
            (summary(visible: 2, files: 2, bytes: 12), "2 of 9 selected · 12 bytes", "Vybráno 2 z 9 · 12 bajtů"),
            (summary(files: 1), "1 of 9 selected · 0 bytes", "Vybráno 1 z 9 · 0 bajtů"),
            (summary(unknown: 1), "1 of 9 selected · Unknown size: 1 item", "Vybráno 1 z 9 · Neznámá velikost: 1 položka"),
            (summary(visible: 3, unknown: 3), "3 of 9 selected · Unknown size: 3 items", "Vybráno 3 z 9 · Neznámá velikost: 3 položky"),
            (summary(visible: 5, unknown: 5), "5 of 9 selected · Unknown size: 5 items", "Vybráno 5 z 9 · Neznámá velikost: 5 položek"),
            (summary(visible: 3, unknown: 2, files: 1, bytes: 0),
             "3 of 9 selected · Known size: 0 bytes · Unknown size: 2 items", "Vybráno 3 z 9 · Známá velikost: 0 bajtů · Neznámá velikost: 2 položky"),
            (summary(visible: 3, folders: 1, unknown: 1, files: 1, bytes: 1),
             "3 of 9 selected · Known size: 1 byte · Folders: 1 · Unknown size: 1 item",
             "Vybráno 3 z 9 · Známá velikost: 1 bajt · Složky: 1 · Neznámá velikost: 1 položka"),
            (summary(folders: 1), "1 of 9 selected · Folders: 1", "Vybráno 1 z 9 · Složky: 1")
        ]
        for (value, english, czech) in cases {
            XCTAssertEqual(value.text(totalCount: 9, showsHidden: false, locale: Locale(identifier: "en")), english)
            XCTAssertEqual(value.text(totalCount: 9, showsHidden: false, locale: Locale(identifier: "cs")), czech)
        }
        let hidden = PanelSelectionSummary(visibleCount: 0, hiddenCount: 2, folderCount: 0, unavailableCount: 0,
                                           knownFileCount: 0, knownFileBytes: 0, sizeOverflowed: false)
        XCTAssertEqual(hidden.text(totalCount: 9, showsHidden: true, locale: Locale(identifier: "en")),
                       "0 of 9 selected · 0 bytes · Hidden: 2")
    }

    func testPanelSummaryTracksVisibleSelectionWithoutTraversingFoldersOrFollowingLinks() async throws {
        let root = try temporaryDirectory()
        let folder = root.appendingPathComponent("visible-folder", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try Data(repeating: 1, count: 8_192).write(to: folder.appendingPathComponent("nested.dat"))
        try Data([1, 2, 3]).write(to: root.appendingPathComponent("visible.txt"))
        try Data(repeating: 1, count: 10).write(to: root.appendingPathComponent("hidden.dat"))
        let link = root.appendingPathComponent("visible-link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: folder)
        let panel = PanelModel(directory: root)
        for _ in 0..<200 where panel.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(panel.isLoading)
        panel.selection = Set(panel.entries.map(\.id))
        panel.quickSearchQuery = "visible"
        let summary = panel.selectionSummary
        XCTAssertEqual(summary.visibleCount, 3)
        XCTAssertEqual(summary.hiddenCount, 1)
        XCTAssertEqual(summary.knownFileBytes, 3)
        XCTAssertEqual(summary.folderCount, 1)
        XCTAssertEqual(summary.unavailableCount, 1, "A link to a directory is not a recursively sized folder")
        panel.quickSearchQuery = "nothing-matches"
        XCTAssertEqual(panel.selectionSummary.visibleCount, 0)
        XCTAssertEqual(panel.selectionSummary.knownFileBytes, 0)
        XCTAssertEqual(panel.selectionSummary.hiddenCount, 4)
        panel.quickSearchQuery = ""
        XCTAssertEqual(panel.selectionSummary.knownFileBytes, 13)
        panel.setParentRowSelected(true)
        XCTAssertEqual(panel.selectionSummary.visibleCount, 0)
        XCTAssertEqual(panel.selectionSummary.knownFileBytes, 0)
    }

    func testArchiveAndFTPLinkMetadataNeverContributesKnownFileBytes() throws {
        let members = [
            ArchiveItem(path: "file", name: "visible-file", kind: .file, size: 23),
            ArchiveItem(path: "folder", name: "visible-folder", kind: .directory, size: 0),
            ArchiveItem(path: "link", name: "visible-link", kind: .link, size: 500),
            ArchiveItem(path: "special", name: "visible-special", kind: .special, size: 1_000),
            ArchiveItem(path: "hidden", name: "hidden-file", kind: .file, size: 100)
        ]
        let entries = members.map { ArchivePanelTableRow.archive($0).entry }
        let summary = PanelSelectionSummary.summarize(entries: entries, selectedIDs: Set(entries.map(\.id)), filter: "visible")
        XCTAssertEqual(summary.visibleCount, 4)
        XCTAssertEqual(summary.hiddenCount, 1)
        XCTAssertEqual(summary.knownFileBytes, 23)
        XCTAssertEqual(summary.folderCount, 1)
        XCTAssertEqual(summary.unavailableCount, 2)
        let listing = Data("lrwxrwxrwx 1 user group 11 Jan 1 2026 alias -> target\n-rw-r--r-- 1 user group 23 Jan 1 2026 file.txt\n".utf8)
        let remote = try FTPDirectoryListingParser.parse(listing)
        XCTAssertEqual(remote.first { $0.name.contains("alias") }?.isRegularFile, false)
        XCTAssertEqual(remote.first { $0.name == "file.txt" }?.isRegularFile, true)
    }

    func testFileTableWritesSelectionBackToSwiftUIBinding() throws {
        let directory = try temporaryDirectory()
        let firstURL = directory.appendingPathComponent("first.txt")
        let secondURL = directory.appendingPathComponent("second.txt")
        FileManager.default.createFile(atPath: firstURL.path, contents: Data())
        FileManager.default.createFile(atPath: secondURL.path, contents: Data())
        let entries = try [FileEntry(url: firstURL), FileEntry(url: secondURL)]

        var writtenSelection = Set<String>()
        let binding = Binding<Set<String>>(
            get: { writtenSelection },
            set: { writtenSelection = $0 }
        )
        let coordinator = FileTableView.Coordinator(
            entries: entries,
            selection: [],
            selectionBinding: binding,
            onActivate: {},
            onOpen: { _ in }
        )
        // The same write-back path is used by both the NSTableView delegate and
        // the double-click handler; testing it avoids requiring a live AppKit window.
        coordinator.writeSelection([entries[1].id])

        XCTAssertEqual(writtenSelection, [entries[1].id])
        XCTAssertEqual(coordinator.selection, [entries[1].id])
    }

    func testFileTableReloadPolicyOnlyTracksRowContentParentRowAndSort() throws {
        let directory = try temporaryDirectory()
        let firstURL = directory.appendingPathComponent("first.txt")
        let secondURL = directory.appendingPathComponent("second.txt")
        FileManager.default.createFile(atPath: firstURL.path, contents: Data())
        FileManager.default.createFile(atPath: secondURL.path, contents: Data())
        let first = try FileEntry(url: firstURL)
        let second = try FileEntry(url: secondURL)

        XCTAssertFalse(FileTableView.rowsRequireReload(
            previousEntries: [first, second], entries: [first, second],
            previousShowsParentRow: true, showsParentRow: true,
            previousSortOrder: .nameAscending, sortOrder: .nameAscending
        ))
        XCTAssertTrue(FileTableView.rowsRequireReload(
            previousEntries: [first, second], entries: [second, first],
            previousShowsParentRow: true, showsParentRow: true,
            previousSortOrder: .nameAscending, sortOrder: .nameAscending
        ))
        XCTAssertTrue(FileTableView.rowsRequireReload(
            previousEntries: [first, second], entries: [first, second],
            previousShowsParentRow: false, showsParentRow: true,
            previousSortOrder: .nameAscending, sortOrder: .nameAscending
        ))
        XCTAssertTrue(FileTableView.rowsRequireReload(
            previousEntries: [first, second], entries: [first, second],
            previousShowsParentRow: true, showsParentRow: true,
            previousSortOrder: .nameAscending,
            sortOrder: FileSortOrder(key: .size, ascending: false)
        ))
    }

    func testFileTableUserSelectionTakesFocusWithoutStealingProgrammaticSelectionFocus() throws {
        let directory = try temporaryDirectory()
        let firstURL = directory.appendingPathComponent("first.txt")
        let secondURL = directory.appendingPathComponent("second.txt")
        FileManager.default.createFile(atPath: firstURL.path, contents: Data())
        FileManager.default.createFile(atPath: secondURL.path, contents: Data())
        let entries = try [FileEntry(url: firstURL), FileEntry(url: secondURL)]
        var writtenSelection = Set<String>()
        var activationCount = 0
        let coordinator = FileTableView.Coordinator(
            entries: entries,
            selection: [],
            selectionBinding: Binding(
                get: { writtenSelection },
                set: { writtenSelection = $0 }
            ),
            onActivate: { activationCount += 1 },
            onOpen: { _ in }
        )
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 320, height: 240),
            styleMask: [.titled],
            backing: .buffered,
            defer: false
        )
        let pathField = NSTextField(frame: NSRect(x: 0, y: 200, width: 300, height: 24))
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 300, height: 190))
        let tableView = NSTableView()
        tableView.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name")))
        tableView.allowsMultipleSelection = true
        tableView.delegate = coordinator
        tableView.dataSource = coordinator
        scrollView.documentView = tableView
        window.contentView?.addSubview(pathField)
        window.contentView?.addSubview(scrollView)
        coordinator.tableView = tableView

        XCTAssertTrue(window.makeFirstResponder(pathField))
        tableView.selectRowIndexes(IndexSet(integer: 0), byExtendingSelection: false)
        XCTAssertTrue(window.firstResponder === tableView)
        XCTAssertEqual(writtenSelection, [entries[0].id])

        XCTAssertTrue(window.makeFirstResponder(pathField))
        let previousActivationCount = activationCount
        coordinator.selection = [entries[1].id]
        coordinator.applySelection()
        XCTAssertFalse(window.firstResponder === tableView)
        XCTAssertEqual(activationCount, previousActivationCount)
        XCTAssertEqual(tableView.selectedRowIndexes, IndexSet(integer: 1))

        tableView.selectRowIndexes(IndexSet(integersIn: 0..<2), byExtendingSelection: false)
        XCTAssertTrue(window.firstResponder === tableView)
        XCTAssertEqual(writtenSelection, Set(entries.map(\.id)))
    }

    func testLocationFocusResetPreventsSpaceFromReusingOldFocusedItem() throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("same-location.txt")
        try Data("fixture".utf8).write(to: url)
        let entry = try FileEntry(url: url)
        var selection: Set<String> = [entry.id]
        let coordinator = FileTableView.Coordinator(
            entries: [entry], selection: selection,
            selectionBinding: Binding(get: { selection }, set: { selection = $0 }),
            onActivate: {}, onOpen: { _ in }
        )
        let table = NSTableView()
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name")))
        table.dataSource = coordinator
        table.delegate = coordinator
        coordinator.tableView = table
        table.reloadData()
        coordinator.applySelection()
        coordinator.toggleFocusedSelection()
        XCTAssertTrue(selection.isEmpty)
        // Space has retained keyboard focus on this row, even after deselection.
        coordinator.toggleFocusedSelection()
        XCTAssertEqual(selection, [entry.id])
        coordinator.writeSelection([])
        coordinator.applySelection()
        coordinator.resetFocus(ifRequested: UUID())
        coordinator.toggleFocusedSelection()
        XCTAssertTrue(selection.isEmpty)
    }

    func testFirstMouseDownInInactiveTableSelectsRowBeforeActivating() async throws {
        let directory = try temporaryDirectory()
        let url = directory.appendingPathComponent("right-row.txt")
        try Data("fixture".utf8).write(to: url)
        let entry = try FileEntry(url: url)
        var activeSide = PanelID.left
        var selectedIDs = Set<String>()
        var selectionSeenDuringActivation = Set<String>()
        let activate = {
            selectionSeenDuringActivation = selectedIDs
            activeSide = .right
        }
        let coordinator = FileTableView.Coordinator(
            entries: [entry], selection: [],
            selectionBinding: Binding(get: { selectedIDs }, set: { selectedIDs = $0 }),
            isActive: false, onActivate: activate, onOpen: { _ in }
        )
        // A non-activating panel can become key when swift test runs in the
        // background, so AppKit's native NSTableView click recognizers fire.
        let window = NSPanel(contentRect: NSRect(x: 0, y: 0, width: 320, height: 200),
                             styleMask: [.titled, .nonactivatingPanel], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let table = FileTableView.ContextFileTableView(frame: window.contentView!.bounds)
        table.headerView = nil
        table.addTableColumn(NSTableColumn(identifier: NSUserInterfaceItemIdentifier("name")))
        table.delegate = coordinator
        table.dataSource = coordinator
        table.allowsEmptySelection = true
        table.onContextActivate = activate
        coordinator.installClickObserver(on: table)
        coordinator.tableView = table
        window.contentView?.addSubview(table)
        table.reloadData()
        window.makeKeyAndOrderFront(nil)
        defer { window.orderOut(nil); window.close() }
        window.contentView?.layoutSubtreeIfNeeded()
        let point = table.convert(NSPoint(x: 20, y: table.rect(ofRow: 0).midY), to: nil)
        let down = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: point, modifierFlags: [], timestamp: 0,
            windowNumber: window.windowNumber, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))
        let up = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseUp, location: point, modifierFlags: [], timestamp: 0.01,
            windowNumber: window.windowNumber, context: nil, eventNumber: 2, clickCount: 1, pressure: 0
        ))
        // Route through the window, which delivers events to AppKit's native
        // table recognizers. Calling table.mouseDown directly bypasses them.
        window.sendEvent(down)
        window.sendEvent(up)
        try await waitUntil("native row selection and panel activation") {
            selectedIDs == [entry.id] && selectionSeenDuringActivation == [entry.id] && activeSide == .right
        }
        XCTAssertEqual(selectedIDs, [entry.id])
        XCTAssertEqual(selectionSeenDuringActivation, [entry.id])
        XCTAssertEqual(activeSide, .right)
    }

    func testBlankAreaMouseDownActivatesBothPanelsEvenWithAlreadyEmptySelection() throws {
        var activeSide = PanelID.right
        var activations: [PanelID] = []
        var leftSelection: Set<String> = ["left-existing"]
        var rightSelection = Set<String>()
        let left = FileTableView.Coordinator(
            entries: [], selection: leftSelection,
            selectionBinding: Binding(get: { leftSelection }, set: { leftSelection = $0 }),
            onActivate: { activeSide = .left; activations.append(.left) }, onOpen: { _ in }
        )
        let right = FileTableView.Coordinator(
            entries: [], selection: [],
            selectionBinding: Binding(get: { rightSelection }, set: { rightSelection = $0 }),
            onActivate: { activeSide = .right; activations.append(.right) }, onOpen: { _ in }
        )
        let leftTable = FileTableView.ContextFileTableView(frame: NSRect(x: 0, y: 0, width: 100, height: 100))
        let rightTable = FileTableView.ContextFileTableView(frame: leftTable.frame)
        left.tableView = leftTable
        right.tableView = rightTable
        let leftClip = FileTableView.BlankAreaClipView(frame: leftTable.frame)
        let rightClip = FileTableView.BlankAreaClipView(frame: leftTable.frame)
        leftClip.onBlankMouseDown = { left.clearSelectionOnBlankArea() }
        rightClip.onBlankMouseDown = { right.clearSelectionOnBlankArea() }
        let event = try XCTUnwrap(NSEvent.mouseEvent(
            with: .leftMouseDown, location: NSPoint(x: 20, y: 80), modifierFlags: [],
            timestamp: 0, windowNumber: 0, context: nil, eventNumber: 1, clickCount: 1, pressure: 1
        ))

        // Exercise repeated clip-area mouse delivery with already-empty
        // selection; table row recognition is covered by the native click test.
        leftClip.mouseDown(with: event)
        XCTAssertEqual(activeSide, .left)
        rightClip.mouseDown(with: event)
        XCTAssertEqual(activeSide, .right)
        leftClip.mouseDown(with: event)
        XCTAssertEqual(activeSide, .left)
        rightClip.mouseDown(with: event)
        XCTAssertEqual(activeSide, .right)
        XCTAssertEqual(activations, [.left, .right, .left, .right])
        XCTAssertTrue(leftSelection.isEmpty)
        XCTAssertTrue(rightSelection.isEmpty)
    }

    func testFileTableNameHeaderUsesTheSameInsetAsTheRowIconAndLabel() {
        XCTAssertEqual(FileTableView.nameColumnTextInset, 28)
    }

    func testFileTableSizeAlignmentSurvivesReusedCellAppearanceUpdates() throws {
        let directory = try temporaryDirectory()
        let sizes: [Int] = [55_000, 61_000, 83_000, 138_000]
        let entries = try sizes.enumerated().map { index, size in
            let url = directory.appendingPathComponent("size-\(index).bin")
            try Data(repeating: 0x61, count: size).write(to: url)
            return try FileEntry(url: url)
        }
        var selection = Set<String>()
        let coordinator = FileTableView.Coordinator(
            entries: entries,
            selection: [],
            selectionBinding: Binding(
                get: { selection },
                set: { selection = $0 }
            ),
            onActivate: {},
            onOpen: { _ in }
        )
        let sizeColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(FileTableView.Column.size.rawValue))
        let tableView = NSTableView()
        tableView.addTableColumn(sizeColumn)

        let cell = try XCTUnwrap(coordinator.tableView(tableView, viewFor: sizeColumn, row: 0) as? NSTableCellView)
        let field = try XCTUnwrap(cell.subviews.compactMap { $0 as? NSTextField }.first)
        for entry in entries + entries {
            field.stringValue = entry.displaySize
            coordinator.applyCellAppearance(
                cell,
                alignment: FileTableView.alignment(for: .size),
                selected: false,
                isActive: false
            )

            XCTAssertEqual(field.alignment, .right)
            let paragraphStyle = try XCTUnwrap(
                field.attributedStringValue.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle
            )
            XCTAssertEqual(paragraphStyle.alignment, .right)
        }
    }

    func testFileTableReusesCellAndRowViewsAndClearsFinderTagsAndAlignment() async throws {
        let directory = try temporaryDirectory()
        let taggedURL = directory.appendingPathComponent("tagged.txt")
        let plainURL = directory.appendingPathComponent("plain.txt")
        try Data("tagged".utf8).write(to: taggedURL)
        try Data("plain".utf8).write(to: plainURL)
        let taggedEntry = try FileEntry(url: taggedURL)
        let plainEntry = try FileEntry(url: plainURL)

        var selection = Set<String>()
        let coordinator = FileTableView.Coordinator(
            entries: [taggedEntry, plainEntry],
            selection: [],
            selectionBinding: Binding(get: { selection }, set: { selection = $0 }),
            isActive: false,
            exportCapability: .localFilesystem,
            colorScheme: .light,
            onActivate: {},
            onOpen: { _ in },
            showsParentRow: true
        )
        let tagsLoaded = expectation(description: "Finder tags loaded for tagged entry")
        coordinator.finderTagReader = { url, _ in
            if url.lastPathComponent == "tagged.txt" {
                tagsLoaded.fulfill()
                return [FinderTag(name: "Red", color: 6), FinderTag(name: "Blue", color: 4)]
            }
            return []
        }

        let table = ReusableSpyTableView()
        let nameColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(FileTableView.Column.name.rawValue))
        let kindColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(FileTableView.Column.kind.rawValue))
        let sizeColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(FileTableView.Column.size.rawValue))
        table.addTableColumn(nameColumn)
        table.addTableColumn(kindColumn)
        table.addTableColumn(sizeColumn)
        table.dataSource = coordinator
        table.delegate = coordinator
        coordinator.tableView = table

        // 1. Row view reuse updates active/selection/appearance state on the same instance.
        let initialRowView = try XCTUnwrap(coordinator.tableView(table, rowViewForRow: 0))
        XCTAssertEqual(initialRowView.identifier, FileTableView.Coordinator.rowViewIdentifier)
        table.enqueueForReuse(initialRowView)
        coordinator.isActive = true
        coordinator.colorScheme = .dark
        let reusedRowView = try XCTUnwrap(coordinator.tableView(table, rowViewForRow: 1))
        XCTAssertTrue(reusedRowView === initialRowView, "Expected tableView(_:rowViewForRow:) to reuse queued row views via makeView")

        // 2. Parent name cell uses dedicated parentNameCell identifier and reuses its view.
        let parentCell = try XCTUnwrap(coordinator.tableView(table, viewFor: nameColumn, row: 0) as? NSTableCellView)
        XCTAssertEqual(parentCell.identifier, FileTableView.Coordinator.parentNameCellIdentifier)
        XCTAssertEqual(parentCell.textField?.stringValue, "..")
        table.enqueueForReuse(parentCell)
        let reusedParentCell = try XCTUnwrap(coordinator.tableView(table, viewFor: nameColumn, row: 0) as? NSTableCellView)
        XCTAssertTrue(reusedParentCell === parentCell)

        // 3. Name cell reuses existing view and clears Finder tags & tooltips when reused for an untagged row.
        let initialTaggedCell = try XCTUnwrap(coordinator.tableView(table, viewFor: nameColumn, row: 1) as? NSTableCellView)
        XCTAssertEqual(initialTaggedCell.identifier, FileTableView.Coordinator.nameCellIdentifier)
        await fulfillment(of: [tagsLoaded], timeout: 3)
        try await waitUntil("tagged entry tooltip reflects Finder tags") {
            table.enqueueForReuse(initialTaggedCell)
            let updated = coordinator.tableView(table, viewFor: nameColumn, row: 1) as? NSTableCellView
            return updated === initialTaggedCell && updated?.toolTip == "tagged.txt — Red, Blue"
        }
        let taggedStack = try XCTUnwrap(initialTaggedCell.subviews.compactMap { $0 as? NSStackView }.first)
        XCTAssertEqual(taggedStack.arrangedSubviews.count, 3, "Expected name field plus two Finder tag dots")

        table.enqueueForReuse(initialTaggedCell)
        let reusedPlainCell = try XCTUnwrap(coordinator.tableView(table, viewFor: nameColumn, row: 2) as? NSTableCellView)
        XCTAssertTrue(reusedPlainCell === initialTaggedCell, "Expected nameCell to be reused via makeView")
        XCTAssertEqual(reusedPlainCell.textField?.stringValue, "plain.txt")
        XCTAssertEqual(reusedPlainCell.toolTip, "plain.txt", "Stale Finder tags must be cleared on cell reuse")
        let plainStack = try XCTUnwrap(reusedPlainCell.subviews.compactMap { $0 as? NSStackView }.first)
        XCTAssertTrue(plainStack === taggedStack, "Reused nameCell must keep its original stack subview")
        XCTAssertEqual(plainStack.arrangedSubviews.count, 1, "Old Finder tag dots must be removed when reused for an untagged entry")

        // 4. Text cell reuses the same instance across Size (.right) and Kind (.left) and updates alignment & paragraphStyle.
        let sizeCell = try XCTUnwrap(coordinator.tableView(table, viewFor: sizeColumn, row: 1) as? NSTableCellView)
        XCTAssertEqual(sizeCell.identifier, FileTableView.Coordinator.textCellIdentifier)
        let sizeField = try XCTUnwrap(sizeCell.textField)
        XCTAssertEqual(sizeField.alignment, .right)
        let sizeParagraph = try XCTUnwrap(sizeField.attributedStringValue.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(sizeParagraph.alignment, .right)

        table.enqueueForReuse(sizeCell)
        let reusedKindCell = try XCTUnwrap(coordinator.tableView(table, viewFor: kindColumn, row: 1) as? NSTableCellView)
        XCTAssertTrue(reusedKindCell === sizeCell, "Expected textCell to be reused via makeView")
        let kindField = try XCTUnwrap(reusedKindCell.textField)
        XCTAssertEqual(kindField.alignment, .left)
        let kindParagraph = try XCTUnwrap(kindField.attributedStringValue.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(kindParagraph.alignment, .left)

        table.enqueueForReuse(reusedKindCell)
        let reusedSizeCell = try XCTUnwrap(coordinator.tableView(table, viewFor: sizeColumn, row: 2) as? NSTableCellView)
        XCTAssertTrue(reusedSizeCell === sizeCell)
        let restoredSizeField = try XCTUnwrap(reusedSizeCell.textField)
        XCTAssertEqual(restoredSizeField.alignment, .right)
        let restoredSizeParagraph = try XCTUnwrap(restoredSizeField.attributedStringValue.attribute(.paragraphStyle, at: 0, effectiveRange: nil) as? NSParagraphStyle)
        XCTAssertEqual(restoredSizeParagraph.alignment, .right)
    }

    func testFileTableAsyncIconCacheDoesNotBlockAndPopulatesCache() async throws {
        let directory = try temporaryDirectory()
        let appURL = directory.appendingPathComponent("Sample.app", isDirectory: true)
        let slowAppURL = directory.appendingPathComponent("Slow.app", isDirectory: true)
        let plainURL = directory.appendingPathComponent("note.txt")
        try FileManager.default.createDirectory(at: appURL, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: slowAppURL, withIntermediateDirectories: true)
        try Data("note".utf8).write(to: plainURL)
        let appEntry = try FileEntry(url: appURL)
        let slowAppEntry = try FileEntry(url: slowAppURL)
        let plainEntry = try FileEntry(url: plainURL)

        let gate = DispatchSemaphore(value: 0)
        let slowGate = DispatchSemaphore(value: 0)
        defer { gate.signal(); slowGate.signal() }
        let loadCounter = LockedCounter()
        let appIcon = NSImage(size: NSSize(width: 24, height: 24))
        let slowIcon = NSImage(size: NSSize(width: 28, height: 28))
        let iconCache = FileIconCache(work: BoundedFileSystemWork(limit: 2)) { path in
            XCTAssertFalse(Thread.isMainThread, "File icon lookup must execute off the main thread")
            loadCounter.increment()
            if path == appURL.path {
                _ = gate.wait(timeout: .now() + 5)
                return appIcon
            }
            _ = slowGate.wait(timeout: .now() + 5)
            return slowIcon
        }

        let coordinator = FileTableView.Coordinator(
            entries: [appEntry, slowAppEntry, plainEntry],
            selection: [],
            selectionBinding: .constant([]),
            onActivate: {},
            onOpen: { _ in }
        )
        coordinator.iconCache = iconCache
        let table = ReusableSpyTableView()
        let nameColumn = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(FileTableView.Column.name.rawValue))
        table.addTableColumn(nameColumn)
        coordinator.tableView = table

        // Requesting an .app cell returns immediately with a placeholder while background loading is blocked.
        let started = Date()
        let appCell = try XCTUnwrap(coordinator.tableView(table, viewFor: nameColumn, row: 0) as? NSTableCellView)
        XCTAssertLessThan(Date().timeIntervalSince(started), 0.2)
        XCTAssertNotNil(appCell.imageView?.image)
        XCTAssertFalse(appCell.imageView?.image === appIcon)
        XCTAssertNil(iconCache.cachedFileIcon(forPath: appURL.path))

        // Unblock background load and verify both the cell image and cache update.
        gate.signal()
        try await waitUntil("async icon populates cell and cache") {
            appCell.imageView?.image === appIcon && iconCache.cachedFileIcon(forPath: appURL.path) === appIcon
        }
        XCTAssertEqual(loadCounter.value, 1)

        // Subsequent render hits the cache synchronously without invoking loader again.
        table.enqueueForReuse(appCell)
        let cachedCell = try XCTUnwrap(coordinator.tableView(table, viewFor: nameColumn, row: 0) as? NSTableCellView)
        XCTAssertTrue(cachedCell === appCell)
        XCTAssertTrue(cachedCell.imageView?.image === appIcon)
        XCTAssertEqual(loadCounter.value, 1)

        // If a cell is reused for another row before an async icon finishes, the late icon must not overwrite it.
        table.enqueueForReuse(cachedCell)
        let slowCell = try XCTUnwrap(coordinator.tableView(table, viewFor: nameColumn, row: 1) as? NSTableCellView)
        XCTAssertTrue(slowCell === cachedCell)
        table.enqueueForReuse(slowCell)
        let reusedForPlain = try XCTUnwrap(coordinator.tableView(table, viewFor: nameColumn, row: 2) as? NSTableCellView)
        XCTAssertTrue(reusedForPlain === slowCell)
        let plainImageBeforeSlowFinish = reusedForPlain.imageView?.image

        slowGate.signal()
        try await waitUntil("slow icon finishes caching without overwriting reused cell") {
            iconCache.cachedFileIcon(forPath: slowAppURL.path) === slowIcon
        }
        XCTAssertTrue(reusedForPlain.imageView?.image === plainImageBeforeSlowFinish)
        XCTAssertFalse(reusedForPlain.imageView?.image === slowIcon)
    }

    func testFileTableUpdateSkipsNoOpAndRefreshesRowAppearanceOnce() async throws {
        let directory = try temporaryDirectory()
        let fileURL = directory.appendingPathComponent("alpha.txt")
        try Data("alpha".utf8).write(to: fileURL)
        let entry = try FileEntry(url: fileURL)

        let makeView: (Set<String>, Bool, ColorScheme) -> FileTableView = { currentSelection, active, scheme in
            FileTableView(
                entries: [entry],
                panelID: .left,
                selection: .constant(currentSelection),
                showsParentRow: false,
                parentRowSelected: false,
                quickSearchPreviewID: nil,
                isActive: active,
                exportCapability: .localFilesystem,
                colorScheme: scheme,
                onActivate: {},
                onGoParent: {},
                onParentSelection: { _ in },
                onOpen: { _ in },
                sortOrder: .nameAscending,
                onSort: { _, _ in }
            )
        }

        let initialView = makeView([], false, .light)
        let coordinator = initialView.makeCoordinator()
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let table = FileTableView.ContextFileTableView(frame: scrollView.bounds)
        for key in FileSortKey.allCases {
            table.addTableColumn(NSTableColumn(identifier: .init(key.rawValue)))
        }
        table.dataSource = coordinator
        table.delegate = coordinator
        scrollView.documentView = table
        coordinator.tableView = table

        // Unchanged update triggers zero appearance refreshes.
        initialView.updateScrollView(scrollView, coordinator: coordinator)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(coordinator.rowAppearanceRefreshCount, 0)

        // Changing selection, active state, and color scheme together triggers exactly one synchronous refresh and no deferred duplicate.
        let updatedView = makeView([entry.id], true, .dark)
        updatedView.updateScrollView(scrollView, coordinator: coordinator)
        XCTAssertEqual(coordinator.rowAppearanceRefreshCount, 1)
        try await Task.sleep(for: .milliseconds(30))
        XCTAssertEqual(coordinator.rowAppearanceRefreshCount, 1, "No deferred duplicate refreshRowAppearance() should fire after updateNSView")

        // Repeating the same state performs zero additional refreshes.
        updatedView.updateScrollView(scrollView, coordinator: coordinator)
        XCTAssertEqual(coordinator.rowAppearanceRefreshCount, 1)
    }
}

private final class LockedCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    var value: Int {
        lock.lock()
        defer { lock.unlock() }
        return count
    }

    func increment() {
        lock.lock()
        count += 1
        lock.unlock()
    }
}

@MainActor
private final class ReusableSpyTableView: NSTableView {
    private var pool: [NSUserInterfaceItemIdentifier: [NSView]] = [:]

    func enqueueForReuse(_ view: NSView) {
        guard let identifier = view.identifier else { return }
        if let rowView = view as? NSTableRowView {
            rowView.prepareForReuse()
        } else if let cellView = view as? NSTableCellView {
            cellView.prepareForReuse()
        }
        pool[identifier, default: []].append(view)
    }

    override func makeView(withIdentifier identifier: NSUserInterfaceItemIdentifier, owner: Any?) -> NSView? {
        if var queued = pool[identifier], !queued.isEmpty {
            let view = queued.removeLast()
            pool[identifier] = queued
            return view
        }
        return super.makeView(withIdentifier: identifier, owner: owner)
    }
}
