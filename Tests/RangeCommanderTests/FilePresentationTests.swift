import Foundation
import Darwin
import AppKit
import SwiftUI
import XCTest
@testable import RangeCommander

final class FilePresentationTests: XCTestCase {
    func testExtendedMetadataIsOptInAndComesFromTheListedFile() throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("sample.txt")
        try Data("sample".utf8).write(to: file)
        try FileManager.default.setAttributes([.posixPermissions: 0o640], ofItemAtPath: file.path)
        let ordinary = try DirectoryReader().read(folder, showHidden: true)
        XCTAssertNil(try XCTUnwrap(ordinary.first).created)
        XCTAssertNil(ordinary.first?.permissions)
        let extended = try XCTUnwrap(DirectoryReader().read(folder, showHidden: true, includeExtendedMetadata: true).first)
        XCTAssertEqual(extended.permissions, 0o640)
        XCTAssertEqual(extended.displayPermissions, "0640")
        XCTAssertNotNil(extended.created)
        XCTAssertEqual(extended.displayExtension, "txt")
        XCTAssertEqual(extended.size, ordinary.first?.size)
        XCTAssertEqual(extended.displayKind, ordinary.first?.displayKind)
    }

    func testAbsentArchiveAndRemoteMetadataUsesDashWithoutReadingSyntheticPaths() {
        let remote = FileEntry(remoteURL: URL(string: "sftp://example.invalid/sample.txt")!, name: "sample.txt",
                               isDirectory: false, size: nil, modified: nil)
        let archive = ArchivePanelTableRow.archive(ArchiveItem(path: "sample.txt", name: "sample.txt", kind: .file, size: 3))
        for entry in [remote, archive.entry] {
            XCTAssertEqual(entry.displayCreated, "—")
            XCTAssertEqual(entry.displayPermissions, "—")
            XCTAssertEqual(entry.displayModified, "—")
            XCTAssertEqual(entry.displayExtension, "txt")
        }
        XCTAssertEqual(remote.displaySize, "—")
    }

    func testEveryColumnSortsBothWaysWithFoldersFirstAndNameTies() {
        func entry(_ name: String, folder: Bool = false, size: Int64, date: Double, permissions: UInt16) -> FileEntry {
            FileEntry(remoteURL: URL(fileURLWithPath: "/fixture/\(name)"), name: name, isDirectory: folder,
                      size: size, modified: Date(timeIntervalSince1970: date), displayKind: name.hasSuffix("a") ? "A" : "Z",
                      created: Date(timeIntervalSince1970: date), permissions: permissions)
        }
        let a = entry("aaa.a", size: 1, date: 1, permissions: 0o600)
        let b = entry("bbb.z", size: 2, date: 2, permissions: 0o644)
        let folder = entry("folder", folder: true, size: 0, date: 0, permissions: 0o755)
        for key in FileSortKey.allCases {
            XCTAssertEqual(FileEntrySorting.sorted([b, folder, a], by: FileSortOrder(key: key, ascending: true)).map(\.name),
                           [folder.name, a.name, b.name], "\(key)")
            XCTAssertEqual(FileEntrySorting.sorted([a, folder, b], by: FileSortOrder(key: key, ascending: false)).map(\.name),
                           [folder.name, b.name, a.name], "\(key)")
        }
        let missing = FileEntry(remoteURL: URL(fileURLWithPath: "/fixture/missing"), name: "missing", isDirectory: false, size: nil, modified: nil)
        for key in [FileSortKey.created, .permissions] {
            XCTAssertEqual(FileEntrySorting.sorted([b, missing, a], by: .init(key: key, ascending: true)).map(\.name),
                           [missing.name, a.name, b.name])
        }
    }

    @MainActor
    func testDefaultColumnWidthsAndSpareSpacePreservePreferences() throws {
        let kindWidth = FileColumnLayout.defaultWidth(.kind)
        let font = NSFont.systemFont(ofSize: 13)
        for label in ["Komprimovaný archiv", "Binární soubor", "Obrázek PNG", "Compressed archive", "Binary file", "PNG image"] {
            XCTAssertLessThan(ceil((label as NSString).size(withAttributes: [.font: font]).width) + 12, kindWidth, label)
        }
        let defaults = try isolatedTestDefaults().defaults
        let coordinator = FileTableView.Coordinator(entries: [], selection: [], selectionBinding: .constant([]),
                                                   onActivate: {}, onOpen: { _ in })
        coordinator.columnDefaults = defaults
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 650, height: 300))
        let table = NSTableView()
        table.columnAutoresizingStyle = .noColumnAutoresizing
        for key in FileSortKey.allCases { table.addTableColumn(NSTableColumn(identifier: .init(key.rawValue))) }
        scroll.documentView = table
        coordinator.tableView = table
        table.delegate = coordinator
        coordinator.applyColumnLayout(.standard)
        coordinator.fillAvailableColumnWidth()
        let name = try XCTUnwrap(table.tableColumns.first { $0.identifier.rawValue == "name" })
        let kind = try XCTUnwrap(table.tableColumns.first { $0.identifier.rawValue == "kind" })
        let visibleWidth = table.tableColumns.filter { !$0.isHidden }.reduce(0) { $0 + $1.width }
        // The columns fill the pane together with the padding the table's style adds (#238).
        XCTAssertEqual(visibleWidth + FileTableView.Coordinator.horizontalOverhead(of: table),
                       scroll.contentView.bounds.width, accuracy: 1)
        XCTAssertGreaterThan(name.width, FileColumnLayout.defaultWidth(.name))
        XCTAssertNil(defaults.data(forKey: FileColumnLayout.storageKey))
        kind.width = 160
        coordinator.tableViewColumnDidResize(Notification(name: NSTableView.columnDidResizeNotification, object: table, userInfo: ["NSTableColumn": kind]))
        let saved = FileColumnLayout.load(for: .left, defaults: defaults)
        XCTAssertEqual(saved.items.first { $0.column == .name }?.width, FileColumnLayout.defaultWidth(.name))
        XCTAssertEqual(saved.items.first { $0.column == .kind }?.width, 160)
        // A narrow pane takes width from Kind first and from Name only down to its minimum
        // (#238); the saved widths stay and come back when there is room again.
        scroll.setFrameSize(NSSize(width: 450, height: 300))
        coordinator.fillAvailableColumnWidth()
        XCTAssertEqual(kind.width, FileColumnLayout.minimumWidth(.kind), accuracy: 1)
        XCTAssertGreaterThanOrEqual(name.width, FileColumnLayout.minimumWidth(.name))
        XCTAssertEqual(FileColumnLayout.load(for: .left, defaults: defaults), saved)
        scroll.setFrameSize(NSSize(width: 800, height: 300))
        coordinator.fillAvailableColumnWidth()
        XCTAssertEqual(kind.width, 160, accuracy: 1)
        XCTAssertGreaterThan(name.width, FileColumnLayout.defaultWidth(.name))
        XCTAssertEqual(FileColumnLayout.load(for: .left, defaults: defaults), saved)
    }

    /// The table's own style adds padding around the columns, so filling the pane
    /// by the sum of column widths pushed the last column past the right edge (#238).
    @MainActor
    func testLastVisibleColumnEndsWithinThePaneAtTheDefaultWindowSize() throws {
        let defaults = try isolatedTestDefaults().defaults
        let coordinator = FileTableView.Coordinator(entries: [], selection: [], selectionBinding: .constant([]),
                                                   onActivate: {}, onOpen: { _ in })
        coordinator.columnDefaults = defaults
        // A pane of the default 1200 pt window: (1200 - 22 - 2 - 10) / 2 - 5.
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 578, height: 300))
        let table = NSTableView()
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.intercellSpacing = .zero
        for key in FileSortKey.allCases { table.addTableColumn(NSTableColumn(identifier: .init(key.rawValue))) }
        scroll.documentView = table
        coordinator.tableView = table
        table.delegate = coordinator
        coordinator.applyColumnLayout(.standard)
        coordinator.fillAvailableColumnWidth()
        let visible = table.tableColumns.indices.filter { !table.tableColumns[$0].isHidden }
        let last = try XCTUnwrap(visible.last)
        XCTAssertLessThanOrEqual(table.rect(ofColumn: last).maxX, scroll.contentView.bounds.width + 0.5,
                                 "The last column must end inside the pane")
        XCTAssertLessThanOrEqual(table.frame.width, scroll.contentView.bounds.width + 0.5,
                                 "The table must not need horizontal scrolling at the default size")
        XCTAssertNil(defaults.data(forKey: FileColumnLayout.storageKey))
    }

    /// A table set up like the app's, with its real columns and headers, in a pane `width` wide.
    @MainActor
    private func makeAppColumnTable(
        width: CGFloat, defaults: UserDefaults, entries: [FileEntry] = []
    ) -> (FileTableView.Coordinator, NSScrollView, NSTableView) {
        let coordinator = FileTableView.Coordinator(entries: entries, selection: [], selectionBinding: .constant([]),
                                                   onActivate: {}, onOpen: { _ in })
        coordinator.columnDefaults = defaults
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: width, height: 300))
        let table = NSTableView()
        table.columnAutoresizingStyle = .noColumnAutoresizing
        table.intercellSpacing = .zero
        for key in FileSortKey.allCases { table.addTableColumn(FileTableView.makeColumn(identifier: key)) }
        scroll.documentView = table
        coordinator.tableView = table
        table.delegate = coordinator
        table.dataSource = coordinator
        coordinator.applyColumnLayout(FileColumnLayout.load(for: .left, defaults: defaults))
        return (coordinator, scroll, table)
    }

    /// Pane widths of the default 1200 pt window and the minimum 980 pt one:
    /// (window - 22 - 2 - 10) / 2 - 5, and the figures the issue reports (600 and 465).
    @MainActor
    func testColumnFitShowsWholeDatesAtTheDefaultAndMinimumPaneWidths() throws {
        let defaults = try isolatedTestDefaults().defaults
        let (coordinator, scroll, table) = makeAppColumnTable(width: 578, defaults: defaults)
        defer { withExtendedLifetime((coordinator, scroll)) {} }
        let overhead = Double(FileTableView.Coordinator.horizontalOverhead(of: table))
        let header = Double(FileTableView.Coordinator.headerWidth(of: FileTableView.makeColumn(identifier: .modified)))
        let font = NSFont.systemFont(ofSize: 13)
        func neededWidth(_ text: String) -> Double {
            ceil((text as NSString).size(withAttributes: [.font: font]).width) + 12
        }
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = .autoupdatingCurrent
        let sample = try XCTUnwrap(calendar.date(from: DateComponents(year: 2026, month: 12, day: 28, hour: 22, minute: 58)))

        for identifier in ["cs_CZ", "en_US"] {
            let locale = Locale(identifier: identifier)
            let dates = FileTableView.Coordinator.dateTextWidths(locale: locale)
            let fullText = FileDateColumnStyle.full.text(for: sample, locale: locale)
            let dateText = FileDateColumnStyle.dateOnly.text(for: sample, locale: locale)
            XCTAssertGreaterThanOrEqual(dates.full, neededWidth(fullText), fullText)
            XCTAssertGreaterThanOrEqual(dates.dateOnly, neededWidth(dateText), dateText)
            let columns = FileColumnLayout.standard.items.filter { !$0.hidden }.map { item in
                item.column == .modified
                    ? FileColumnFit.Column(key: .modified, preferred: item.width, minimum: max(dates.dateOnly, header),
                                           fullDateWidth: max(dates.full, header))
                    : FileColumnFit.Column(key: item.column, preferred: item.width,
                                           minimum: FileColumnLayout.minimumWidth(item.column))
            }
            for pane in [578.0, 600.0] {
                let fit = FileColumnFit.resolve(columns: columns, available: pane - overhead, keepsNameWidth: false)
                let label = "\(identifier) at \(pane)"
                XCTAssertTrue(fit.dateOnlyColumns.isEmpty, label)
                XCTAssertGreaterThanOrEqual(try XCTUnwrap(fit.widths[.modified]), neededWidth(fullText), label)
                XCTAssertGreaterThanOrEqual(try XCTUnwrap(fit.widths[.name]), FileColumnLayout.defaultWidth(.name), label)
                XCTAssertEqual(fit.widths.values.reduce(0, +) + overhead, pane, accuracy: 0.5, label)
            }
            for pane in [466.0, 465.0] {
                let fit = FileColumnFit.resolve(columns: columns, available: pane - overhead, keepsNameWidth: false)
                let label = "\(identifier) at \(pane)"
                let kind = try XCTUnwrap(fit.widths[.kind])
                let name = try XCTUnwrap(fit.widths[.name])
                let modified = try XCTUnwrap(fit.widths[.modified])
                XCTAssertLessThan(kind, FileColumnLayout.defaultWidth(.kind), "Kind gives up width first: \(label)")
                if name < FileColumnLayout.defaultWidth(.name) - 0.5 {
                    XCTAssertEqual(kind, FileColumnLayout.minimumWidth(.kind), accuracy: 0.5, label)
                }
                XCTAssertGreaterThanOrEqual(name, FileColumnLayout.minimumWidth(.name), label)
                XCTAssertGreaterThanOrEqual(modified, header, "The header stays readable: \(label)")
                if fit.dateOnlyColumns.contains(.modified) {
                    XCTAssertGreaterThanOrEqual(modified, neededWidth(dateText), label)
                    XCTAssertLessThan(modified, neededWidth(fullText), label)
                } else {
                    XCTAssertGreaterThanOrEqual(modified, neededWidth(fullText), label)
                }
                XCTAssertLessThanOrEqual(fit.widths.values.reduce(0, +) + overhead, pane + 0.5, label)
            }
        }
    }

    @MainActor
    func testNarrowPaneShowsDatesAloneWithoutSavingAndRestoresSavedWidths() throws {
        let defaults = try isolatedTestDefaults().defaults
        var custom = FileColumnLayout.standard
        if let index = custom.items.firstIndex(where: { $0.column == .kind }) { custom.items[index].width = 150 }
        if let index = custom.items.firstIndex(where: { $0.column == .created }) { custom.items[index].hidden = false }
        custom.save(for: .left, defaults: defaults)
        let stored = defaults.data(forKey: FileColumnLayout.storageKey)
        let date = Date(timeIntervalSinceReferenceDate: 820_000_000)
        let entry = FileEntry(remoteURL: URL(fileURLWithPath: "/fixture/report.txt"), name: "report.txt",
                              isDirectory: false, size: 1, modified: date, created: date)
        let (coordinator, scroll, table) = makeAppColumnTable(width: 400, defaults: defaults, entries: [entry])
        defer { withExtendedLifetime((coordinator, scroll)) {} }
        let column = { (key: FileSortKey) in table.tableColumns.first { $0.identifier.rawValue == key.rawValue }! }
        let full = FileDateColumnStyle.full.text(for: date)
        let dateOnly = FileDateColumnStyle.dateOnly.text(for: date)

        XCTAssertEqual(coordinator.dateOnlyColumns, [.modified, .created])
        let narrowCell = try XCTUnwrap(coordinator.tableView(table, viewFor: column(.modified), row: 0) as? FileTextTableCellView)
        XCTAssertEqual(narrowCell.valueField.stringValue, dateOnly)
        XCTAssertEqual(narrowCell.toolTip, full, "The full date and time stay in the help tag")
        XCTAssertGreaterThanOrEqual(column(.modified).width, column(.modified).minWidth)
        XCTAssertEqual(column(.kind).width, FileColumnLayout.minimumWidth(.kind), accuracy: 0.5)
        XCTAssertEqual(defaults.data(forKey: FileColumnLayout.storageKey), stored, "Fitting the pane is not a user resize")

        // A drag of another column saves only that column; Kind keeps its saved width.
        let header = ColumnDragHeaderView()
        table.headerView = header
        header.simulatedResizedColumn = try XCTUnwrap(table.tableColumns.firstIndex(of: column(.size)))
        column(.size).width = 90
        header.simulatedResizedColumn = -1
        let afterDrag = FileColumnLayout.load(for: .left, defaults: defaults)
        XCTAssertEqual(afterDrag.items.first { $0.column == .size }?.width, 90)
        XCTAssertEqual(afterDrag.items.first { $0.column == .kind }?.width, 150)
        XCTAssertEqual(afterDrag.items.first { $0.column == .modified }?.width, FileColumnLayout.automaticDateWidth)

        scroll.setFrameSize(NSSize(width: 1000, height: 300))
        coordinator.fillAvailableColumnWidth()
        XCTAssertTrue(coordinator.dateOnlyColumns.isEmpty)
        XCTAssertEqual(column(.kind).width, 150, accuracy: 0.5)
        XCTAssertEqual(column(.size).width, 90, accuracy: 0.5)
        let wideCell = try XCTUnwrap(coordinator.tableView(table, viewFor: column(.modified), row: 0) as? FileTextTableCellView)
        XCTAssertEqual(wideCell.valueField.stringValue, full)
        XCTAssertNil(wideCell.toolTip)
        let last = try XCTUnwrap(table.tableColumns.indices.last { !table.tableColumns[$0].isHidden })
        XCTAssertEqual(table.rect(ofColumn: last).maxX + table.rect(ofColumn: 0).minX, scroll.contentView.bounds.width, accuracy: 1)
        XCTAssertEqual(FileColumnLayout.load(for: .left, defaults: defaults), afterDrag)
    }

    /// AppKit reports the dragged column here, and -1 when it resizes columns itself.
    private final class ColumnDragHeaderView: NSTableHeaderView {
        var simulatedResizedColumn = -1
        override var resizedColumn: Int { simulatedResizedColumn }
    }

    @MainActor
    private func makeColumnTable(
        defaults: UserDefaults,
        rightToLeft: Bool = false
    ) throws -> (FileTableView.Coordinator, NSScrollView, NSTableColumn, NSTableColumn) {
        let coordinator = FileTableView.Coordinator(entries: [], selection: [], selectionBinding: .constant([]),
                                                   onActivate: {}, onOpen: { _ in })
        coordinator.columnDefaults = defaults
        let scroll = NSScrollView(frame: NSRect(x: 0, y: 0, width: 650, height: 300))
        let table = NSTableView()
        // AppKit mirrors the column rectangles only when the direction is set before the columns.
        if rightToLeft { table.userInterfaceLayoutDirection = .rightToLeft }
        table.headerView = ColumnDragHeaderView()
        table.columnAutoresizingStyle = .noColumnAutoresizing
        for key in FileSortKey.allCases { table.addTableColumn(NSTableColumn(identifier: .init(key.rawValue))) }
        scroll.documentView = table
        coordinator.tableView = table
        table.delegate = coordinator
        coordinator.applyColumnLayout(FileColumnLayout.load(for: .left, defaults: defaults))
        return (coordinator, scroll,
                try XCTUnwrap(table.tableColumns.first { $0.identifier.rawValue == "name" }),
                try XCTUnwrap(table.tableColumns.first { $0.identifier.rawValue == "kind" }))
    }

    @MainActor
    func testColumnsFitThePaneInRightToLeftLayout() throws {
        let (leftToRight, _, _, _) = try makeColumnTable(defaults: try isolatedTestDefaults().defaults)
        leftToRight.fillAvailableColumnWidth()
        let overhead = FileTableView.Coordinator.horizontalOverhead(of: try XCTUnwrap(leftToRight.tableView))
        XCTAssertGreaterThan(overhead, 0)

        let (coordinator, scroll, _, _) = try makeColumnTable(defaults: try isolatedTestDefaults().defaults,
                                                              rightToLeft: true)
        let table = try XCTUnwrap(coordinator.tableView)
        coordinator.fillAvailableColumnWidth()
        let visible = table.tableColumns.indices.filter { !table.tableColumns[$0].isHidden }
        let first = try XCTUnwrap(visible.first), last = try XCTUnwrap(visible.last)
        XCTAssertGreaterThan(table.rect(ofColumn: first).minX, table.rect(ofColumn: last).minX,
                             "The first column must sit at the right edge for this test to mean anything")
        // Mirroring moves the columns, not the padding around them: measured from the left
        // column only, the padding came out as zero and the last column was cut off.
        XCTAssertEqual(FileTableView.Coordinator.horizontalOverhead(of: table), overhead, accuracy: 0.5)
        let widths = visible.reduce(0) { $0 + table.tableColumns[$1].width }
        XCTAssertEqual(widths + overhead, scroll.contentView.bounds.width, accuracy: 1)
    }

    @MainActor
    func testDateHeaderWidthIgnoresLayoutDirection() {
        let column = FileTableView.makeColumn(identifier: .modified)
        let leftToRight = FileTableView.Coordinator.headerWidth(of: column)
        column.headerCell.userInterfaceLayoutDirection = .rightToLeft
        let bounds = NSRect(x: 0, y: 0, width: 200, height: 24)
        XCTAssertLessThan(column.headerCell.sortIndicatorRect(forBounds: bounds).midX, bounds.midX,
                          "The sort indicator must sit at the left edge for this test to mean anything")
        // Measured from the right edge, a mirrored indicator made the header about 190 points
        // wider, and the date column could no longer shrink into a narrow pane.
        XCTAssertEqual(FileTableView.Coordinator.headerWidth(of: column), leftToRight, accuracy: 1)
    }

    /// Setting the width posts the same notification as a drag in the header.
    @MainActor
    private func dragColumn(_ column: NSTableColumn, to width: CGFloat) throws {
        let table = try XCTUnwrap(column.tableView)
        let header = try XCTUnwrap(table.headerView as? ColumnDragHeaderView)
        header.simulatedResizedColumn = try XCTUnwrap(table.tableColumns.firstIndex(of: column))
        column.width = width
        header.simulatedResizedColumn = -1
    }

    @MainActor
    func testColumnAdjustmentByAppKitIsNotSavedAsUserWidth() throws {
        let defaults = try isolatedTestDefaults().defaults
        // The table only references its delegate weakly.
        let (coordinator, scroll, name, _) = try makeColumnTable(defaults: defaults)
        defer { withExtendedLifetime((coordinator, scroll)) {} }
        let filled = name.width

        // AppKit does this when the table moves to a window.
        name.width = filled - 32
        XCTAssertEqual(name.width, filled, accuracy: 1)
        XCTAssertNil(defaults.data(forKey: FileColumnLayout.storageKey))

        try dragColumn(name, to: filled - 60)
        let saved = FileColumnLayout.load(for: .left, defaults: defaults)
        name.width = filled - 92
        XCTAssertEqual(name.width, filled - 60, accuracy: 1)
        XCTAssertEqual(FileColumnLayout.load(for: .left, defaults: defaults), saved)
    }

    @MainActor
    func testShrunkNameColumnKeepsItsWidthUntilItFillsThePaneAgain() throws {
        let defaults = try isolatedTestDefaults().defaults
        let (coordinator, scroll, name, kind) = try makeColumnTable(defaults: defaults)
        let filled = name.width

        try dragColumn(name, to: filled - 60)
        XCTAssertEqual(name.width, filled - 60, accuracy: 1, "A shrunk column must not snap back")

        try dragColumn(name, to: filled + 100)
        try dragColumn(name, to: filled - 60)
        XCTAssertEqual(name.width, filled - 60, accuracy: 1, "A widened column must not snap back partially")

        // Other columns and the pane width must not change the chosen width.
        try dragColumn(kind, to: 120)
        scroll.setFrameSize(NSSize(width: 800, height: 300))
        coordinator.fillAvailableColumnWidth()
        XCTAssertEqual(name.width, filled - 60, accuracy: 1)

        let (_, _, restoredName, _) = try makeColumnTable(defaults: defaults)
        XCTAssertEqual(restoredName.width, filled - 60, accuracy: 1, "The choice must survive a relaunch")

        // Dragging the column back to the edge makes it follow the pane again.
        scroll.setFrameSize(NSSize(width: 650, height: 300))
        try dragColumn(name, to: filled + 40)
        scroll.setFrameSize(NSSize(width: 900, height: 300))
        coordinator.fillAvailableColumnWidth()
        let table = try XCTUnwrap(coordinator.tableView)
        let visible = table.tableColumns.filter { !$0.isHidden }.reduce(0) { $0 + $1.width }
        XCTAssertEqual(visible + FileTableView.Coordinator.horizontalOverhead(of: table),
                       scroll.contentView.bounds.width, accuracy: 1)
    }

    @MainActor
    func testHeaderTogglesAndNativeMoveResizePersistIndependentlyPerSide() throws {
        let defaults = try isolatedTestDefaults().defaults
        let coordinator = FileTableView.Coordinator(entries: [], selection: [], selectionBinding: .constant([]),
                                                   onActivate: {}, onOpen: { _ in })
        coordinator.columnDefaults = defaults
        let table = NSTableView()
        table.columnAutoresizingStyle = .noColumnAutoresizing
        for key in FileSortKey.allCases {
            table.addTableColumn(NSTableColumn(identifier: .init(key.rawValue)))
        }
        table.delegate = coordinator
        coordinator.tableView = table
        coordinator.applyColumnLayout(.standard)
        let menu = coordinator.columnMenu()
        XCTAssertEqual(menu.items.count, 7)
        XCTAssertFalse(menu.items[0].isEnabled)
        coordinator.toggleColumn(menu.items[0])
        XCTAssertFalse(table.tableColumns[0].isHidden)
        let created = try XCTUnwrap(menu.items.first { $0.representedObject as? String == "created" })
        coordinator.toggleColumn(created)
        table.moveColumn(4, toColumn: 1)
        table.tableColumns[1].width = 173
        coordinator.saveColumnLayout()
        let restored = FileColumnLayout.load(for: .left, defaults: defaults)
        XCTAssertEqual(restored.items[1].column, .created)
        XCTAssertEqual(restored.items[1].width, 173)
        XCTAssertFalse(restored.items[1].hidden)
        XCTAssertTrue(restored.needsExtendedMetadata)
        XCTAssertEqual(FileColumnLayout.load(for: .right, defaults: defaults), .standard)
        FileColumnLayout.standard.save(for: .right, defaults: defaults)
        XCTAssertEqual(FileColumnLayout.load(for: .left, defaults: defaults), restored)

        let freshTable = NSTableView()
        for key in FileSortKey.allCases { freshTable.addTableColumn(NSTableColumn(identifier: .init(key.rawValue))) }
        coordinator.tableView = freshTable
        coordinator.applyColumnLayout(.standard)
        coordinator.applyColumnLayout(restored)
        XCTAssertEqual(freshTable.tableColumns[1].identifier.rawValue, "created")
        XCTAssertEqual(freshTable.tableColumns[1].width, 173)
        XCTAssertFalse(freshTable.tableColumns[1].isHidden)
    }

    @MainActor
    func testFileColumnLayoutCachesDecodedLayoutsAndReflectsSavesAndExternalChanges() throws {
        let defaults = try isolatedTestDefaults().defaults

        var leftCustom = FileColumnLayout.standard
        if let kindIndex = leftCustom.items.firstIndex(where: { $0.column == .kind }) {
            leftCustom.items[kindIndex].width = 222
        }
        if let createdIndex = leftCustom.items.firstIndex(where: { $0.column == .created }) {
            leftCustom.items[createdIndex].hidden = false
        }
        leftCustom.save(for: .left, defaults: defaults)

        let decodesAfterSave = FileColumnLayout.cacheDecodeCount
        for _ in 0..<5 {
            XCTAssertEqual(FileColumnLayout.load(for: .left, defaults: defaults), leftCustom.normalized())
        }
        XCTAssertEqual(FileColumnLayout.load(for: .right, defaults: defaults), .standard)
        XCTAssertEqual(FileColumnLayout.cacheDecodeCount, decodesAfterSave, "Repeated loads after save must hit the in-memory cache without re-decoding JSON")

        var externalRight = FileColumnLayout.standard
        if let sizeIndex = externalRight.items.firstIndex(where: { $0.column == .size }) {
            externalRight.items[sizeIndex].width = 144
        }
        let externalPayload = try JSONEncoder().encode([
            "left": leftCustom.normalized(),
            "right": externalRight.normalized()
        ])
        defaults.set(externalPayload, forKey: FileColumnLayout.storageKey)

        XCTAssertEqual(FileColumnLayout.load(for: .right, defaults: defaults), externalRight.normalized())
        let decodesAfterExternalWrite = FileColumnLayout.cacheDecodeCount
        XCTAssertEqual(decodesAfterExternalWrite, decodesAfterSave + 1, "External defaults change must invalidate the cache and decode once")
        for _ in 0..<5 {
            XCTAssertEqual(FileColumnLayout.load(for: .left, defaults: defaults), leftCustom.normalized())
            XCTAssertEqual(FileColumnLayout.load(for: .right, defaults: defaults), externalRight.normalized())
        }
        XCTAssertEqual(FileColumnLayout.cacheDecodeCount, decodesAfterExternalWrite, "Subsequent loads must reuse the freshly cached decode")

        defaults.removeObject(forKey: FileColumnLayout.storageKey)
        XCTAssertEqual(FileColumnLayout.load(for: .left, defaults: defaults), .standard)
    }

    func testEmptyFileAndSymbolicLinkPresentation() throws {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = folder.appendingPathComponent("empty.txt")
        try Data().write(to: file)
        let link = folder.appendingPathComponent("alias.txt")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        let entry = try FileEntry(url: file)
        let alias = try FileEntry(url: link)
        // #245: the row and the selection summary format 0 bytes through the same function.
        XCTAssertEqual(entry.displaySize, FileEntry.formattedSize(0))
        XCTAssertEqual(entry.selectionSize, .knownRegularFile(0))
        XCTAssertEqual(alias.displayKind, L10n.string("file.link"))
        XCTAssertEqual(alias.kind, entry.kind)
        XCTAssertEqual(alias.selectionSize, .unavailable)
    }

    /// #245: Czech byte counts use the 1 / 2–4 / 5+ plural forms, 0 is shown in bytes like the
    /// Size column, and English and values of 1000 bytes and more keep the system formatter's text.
    func testByteCountsUseLocalizedPluralsAndOneUnitPerValue() {
        let expected: [(Int64, String, String)] = [
            (0, "0 bajtů", "0 bytes"),
            (1, "1 bajt", "1 byte"),
            (2, "2 bajty", "2 bytes"),
            (4, "4 bajty", "4 bytes"),
            (5, "5 bajtů", "5 bytes"),
            (21, "21 bajtů", "21 bytes")
        ]
        for (bytes, czech, english) in expected {
            XCTAssertEqual(FileEntry.formattedSize(bytes, locale: Locale(identifier: "cs")), czech)
            XCTAssertEqual(FileEntry.formattedSize(bytes, locale: Locale(identifier: "en")), english)
        }
        for bytes: Int64 in [1_000, 1_536_000] {
            XCTAssertEqual(FileEntry.formattedSize(bytes), ByteCountFormatter.string(fromByteCount: bytes, countStyle: .file))
        }
        XCTAssertEqual(FileEntry(remoteURL: URL(fileURLWithPath: "/fixture/empty"), name: "empty", isDirectory: false, size: 0, modified: nil).displaySize,
                       FileEntry.formattedSize(0))
    }

    /// #245: libarchive's "no compression" words are translated; English text is unchanged.
    func testArchiveMetadataTranslatesUncompressedAndNoFilter() {
        let cs = Locale(identifier: "cs")
        let en = Locale(identifier: "en")
        XCTAssertEqual(FilePanelView.archiveMetadataText(format: "ZIP 1.0 (uncompressed)", filter: "none", locale: cs),
                       "Formát archivu: ZIP 1.0 (bez komprese); kompresní filtr: žádný.")
        XCTAssertEqual(FilePanelView.archiveMetadataText(format: "ZIP 1.0 (uncompressed)", filter: nil, locale: en),
                       "Archive format: ZIP 1.0 (uncompressed); compression filter: none.")
        XCTAssertEqual(FilePanelView.archiveMetadataText(format: "GNU tar format", filter: "gzip", locale: cs),
                       "Formát archivu: GNU tar format; kompresní filtr: gzip.")
        XCTAssertEqual(FilePanelView.archiveMetadataText(format: "ZIP 2.0 (deflation)", filter: "none", locale: en),
                       "Archive format: ZIP 2.0 (deflation); compression filter: none.")
    }
}

final class FinderTagTests: XCTestCase {
    private func fixture() throws -> URL {
        let folder = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("rc129-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        addTeardownBlock { try? FileManager.default.removeItem(at: folder) }
        return folder
    }

    func testAssignAndRemoveAllColorsPreserveCustomTagsAndContents() throws {
        let url = try fixture().appendingPathComponent("tagged.txt")
        let content = Data("owned metadata fixture".utf8)
        try content.write(to: url)
        let custom = try PropertyListSerialization.data(fromPropertyList: ["Client\n4", "Uncoloured\n0"], format: .binary, options: 0)
        XCTAssertEqual(custom.withUnsafeBytes { setxattr(url.path, FinderTagService.attribute, $0.baseAddress, $0.count, 0, 0) }, 0)
        let service = FinderTagService()
        for color in FinderTagColor.allCases {
            try service.update(at: url, color: color, name: color.name, adding: true)
            try service.update(at: url, color: color, name: color.name, adding: true)
        }
        let tags = try service.read(at: url)
        XCTAssertEqual(tags.count, 9)
        XCTAssertEqual(Set(tags.compactMap { FinderTagColor(rawValue: $0.color) }), Set(FinderTagColor.allCases))
        // Foundation independently recognises the persisted tags as Finder metadata.
        let fresh = URL(fileURLWithPath: url.path)
        let native = try fresh.resourceValues(forKeys: [.tagNamesKey]).tagNames ?? []
        XCTAssertTrue(native.contains("Red"))
        XCTAssertEqual(try ItemInformationReader().read(at: url).tags, tags)
        for color in FinderTagColor.allCases {
            try service.update(at: url, color: color, name: color.name, adding: false)
        }
        XCTAssertEqual(try service.read(at: url), [FinderTag(name: "Client", color: 4), FinderTag(name: "Uncoloured", color: 0)])
        XCTAssertEqual(try Data(contentsOf: url), content)
    }

    func testNativeFinderLabelIsReadAndRemovedWithoutChangingOtherFinderInfo() throws {
        var url = try fixture().appendingPathComponent("native-label.txt")
        let content = Data("native label fixture".utf8)
        try content.write(to: url)
        var values = URLResourceValues()
        values.labelNumber = 6
        try url.setResourceValues(values)
        var before = Data(count: 32)
        XCTAssertEqual(before.withUnsafeMutableBytes { getxattr(url.path, "com.apple.FinderInfo", $0.baseAddress, $0.count, 0, 0) }, 32)
        before[0] = 65 // An unrelated type-code byte must survive the metadata edit.
        XCTAssertEqual(before.withUnsafeBytes { setxattr(url.path, "com.apple.FinderInfo", $0.baseAddress, $0.count, 0, 0) }, 0)
        let service = FinderTagService()
        XCTAssertEqual(try service.read(at: url), [FinderTag(name: "Red", color: 6)])
        // Empty modern tags also fall back to FinderInfo in the native API.
        let empty = try PropertyListSerialization.data(fromPropertyList: [String](), format: .binary, options: 0)
        XCTAssertEqual(empty.withUnsafeBytes { setxattr(url.path, FinderTagService.attribute, $0.baseAddress, $0.count, 0, 0) }, 0)
        XCTAssertEqual(try service.read(at: url), [FinderTag(name: "Red", color: 6)])
        try service.update(at: url, color: .red, name: "Red", adding: false)
        let fresh = try URL(fileURLWithPath: url.path).resourceValues(forKeys: [.tagNamesKey, .labelNumberKey])
        XCTAssertEqual(fresh.labelNumber, 0)
        XCTAssertEqual(fresh.tagNames ?? [], [])
        var after = Data(count: 32)
        XCTAssertEqual(after.withUnsafeMutableBytes { getxattr(url.path, "com.apple.FinderInfo", $0.baseAddress, $0.count, 0, 0) }, 32)
        before[9] &= 0xf1
        XCTAssertEqual(after, before)
        XCTAssertEqual(try Data(contentsOf: url), content)
    }

    func testRejectsNetworkVirtualAndSymlinkPathsBeforeReadingTheirTargets() throws {
        let folder = try fixture()
        let file = folder.appendingPathComponent("target.txt")
        try Data("target".utf8).write(to: file)
        let service = FinderTagService()
        let link = folder.appendingPathComponent("link")
        try FileManager.default.createSymbolicLink(at: link, withDestinationURL: file)
        XCTAssertThrowsError(try service.read(at: link))
        XCTAssertThrowsError(try service.update(at: link, color: .red, name: "Red", adding: true))
        XCTAssertEqual(try service.read(at: file), [])
        let local = MountedVolume(url: URL(fileURLWithPath: "/"), source: "local", isLocal: true)
        let network = MountedVolume(url: folder, source: "//fixture/share", isLocal: false)
        let blocked = FinderTagService(mounts: { [local, network] })
        XCTAssertThrowsError(try blocked.read(at: file))
        XCTAssertThrowsError(try blocked.update(at: file, color: .red, name: "Red", adding: true))
        XCTAssertFalse(FinderTagService.supports(URL(string: "sftp://example.invalid/file")!, mounts: [local]))
        XCTAssertFalse(FinderTagService.supports(URL(fileURLWithPath: "/.__range_commander_archive_entries__/file"), mounts: [local]))
        XCTAssertEqual(try service.read(at: file), [])
    }

    @MainActor
    func testLargeTableReadsOnlyRequestedRowsOffMainAndCachesThem() async throws {
        let entries = (0..<20_000).map { index in
            FileEntry(remoteURL: URL(fileURLWithPath: "/fixture/file-\(index).txt"), name: "file-\(index).txt", isDirectory: false, size: 0, modified: nil)
        }
        let coordinator = FileTableView.Coordinator(entries: entries, selection: [], selectionBinding: .constant([]),
                                                   exportCapability: .localFilesystem, onActivate: {}, onOpen: { _ in })
        let read = expectation(description: "one lazy row read")
        read.assertForOverFulfill = true
        coordinator.finderTagReader = { url, _ in
            XCTAssertFalse(Thread.isMainThread)
            read.fulfill()
            return [FinderTag(name: "Red", color: 6)]
        }
        let table = TagReloadTableView()
        let cachedTags = expectation(description: "tag results applied to the table")
        cachedTags.assertForOverFulfill = true
        table.onReload = { cachedTags.fulfill() }
        let column = NSTableColumn(identifier: .init("name"))
        table.addTableColumn(column)
        coordinator.tableView = table
        // Building the model does no tag IO; only asking for a displayed cell does.
        let before = Date()
        _ = coordinator.tableView(table, viewFor: column, row: 1)
        XCTAssertLessThan(Date().timeIntervalSince(before), 0.2)
        await fulfillment(of: [read], timeout: 3)
        await fulfillment(of: [cachedTags], timeout: 3)
        let cached = coordinator.tableView(table, viewFor: column, row: 1)
        XCTAssertTrue(cached?.toolTip?.contains("Red") == true)
    }

    func testMutationWorkerKeepsAdmissionUntilWriteActuallyCompletes() async throws {
        let worker = BoundedFileSystemWork(limit: 1)
        let result = try await worker.run(timeout: 0.01, waitForCompletion: true) {
            Thread.sleep(forTimeInterval: 0.04)
            return 42
        }
        XCTAssertEqual(result, 42)
    }

    @MainActor
    func testExplicitMetadataCompletesWhileBothPanelsReadBlockedTags() async throws {
        let url = try fixture().appendingPathComponent("information.txt")
        try Data("existing owned file".utf8).write(to: url)
        let entries = (0..<20_000).map { index in
            FileEntry(remoteURL: url.deletingLastPathComponent().appendingPathComponent("file-\(index).txt"),
                      name: "file-\(index).txt", isDirectory: false, size: 0, modified: nil)
        }
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal(); gate.signal() }
        let started = expectation(description: "both panels entered a blocked tag read")
        started.expectedFulfillmentCount = 2
        let finished = expectation(description: "both blocked reads released")
        finished.expectedFulfillmentCount = 2
        let coordinators = (0..<2).map { _ in
            FileTableView.Coordinator(entries: entries, selection: [], selectionBinding: .constant([]),
                                      exportCapability: .localFilesystem, onActivate: {}, onOpen: { _ in })
        }
        let table = NSTableView()
        let column = NSTableColumn(identifier: .init("name"))
        table.addTableColumn(column)
        for coordinator in coordinators {
            coordinator.finderTagReader = { _, _ in
                started.fulfill()
                // Model a syscall that ignores task cancellation, as in the #137 sample.
                _ = gate.wait(timeout: .now() + 5)
                finished.fulfill()
                return []
            }
            _ = coordinator.tableView(table, viewFor: column, row: 0)
        }
        await fulfillment(of: [started], timeout: 2)
        let information = try? await BoundedFileSystemWork.localMetadata.run(timeout: 0.2) {
            try ItemInformationReader().read(at: url)
        }
        XCTAssertEqual(information?.name, "information.txt", "Passive tags must not consume explicit metadata admission")
        gate.signal(); gate.signal()
        await fulfillment(of: [finished], timeout: 2)
        withExtendedLifetime(coordinators) {}
    }

    @MainActor
    func testLeavingFolderCancelsRemainingTagReadsAndDiscardsOldResults() async throws {
        let folder = try fixture()
        let entries = (0..<64).map { index in
            FileEntry(remoteURL: folder.appendingPathComponent("file-\(index).txt"),
                      name: "file-\(index).txt", isDirectory: false, size: 0, modified: nil)
        }
        // Exercise directory changes before the next listing, switching tabs,
        // metadata invalidation, and removal of the representable itself.
        for change in 0..<4 {
            let coordinator = FileTableView.Coordinator(entries: entries, selection: [], selectionBinding: .constant([]),
                                                       exportCapability: .localFilesystem, onActivate: {}, onOpen: { _ in })
            let tab = UUID()
            coordinator.dropEndpoint = FileTableDropEndpoint(panelID: .left, tabID: tab, directory: folder, capability: .localFilesystem)
            let work = BoundedFileSystemWork(limit: 1)
            coordinator.finderTagWork = work
            let gate = DispatchSemaphore(value: 0)
            defer { gate.signal() }
            let started = expectation(description: "only the first tag read starts for change \(change)")
            started.assertForOverFulfill = true
            coordinator.finderTagReader = { _, _ in
                started.fulfill()
                _ = gate.wait(timeout: .now() + 5)
                return [FinderTag(name: "stale", color: 6)]
            }
            let table = NSTableView()
            let column = NSTableColumn(identifier: .init("name"))
            table.addTableColumn(column)
            for row in entries.indices { _ = coordinator.tableView(table, viewFor: column, row: row) }
            await fulfillment(of: [started], timeout: 2)
            switch change {
            case 0:
                coordinator.dropEndpoint = FileTableDropEndpoint(panelID: .left, tabID: tab,
                    directory: folder.appendingPathComponent("next"), capability: .localFilesystem)
            case 1:
                coordinator.dropEndpoint = FileTableDropEndpoint(panelID: .left, tabID: UUID(),
                    directory: folder, capability: .localFilesystem)
            case 2: coordinator.setFinderTagRevision(UUID())
            default: FileTableView.dismantleNSView(NSScrollView(), coordinator: coordinator)
            }
            gate.signal()
            // Admission on the single-slot lane proves the old synchronous batch
            // has actually stopped, rather than merely releasing its async caller.
            _ = try await work.run(timeout: 2) { true }
            let cell = coordinator.tableView(table, viewFor: column, row: 0)
            XCTAssertFalse(cell?.toolTip?.contains("stale") == true)
            coordinator.cancelFinderTagReads()
        }
    }
}

@MainActor
private final class TagReloadTableView: NSTableView {
    var onReload: (() -> Void)?

    override func reloadData(forRowIndexes rowIndexes: IndexSet, columnIndexes: IndexSet) {
        super.reloadData(forRowIndexes: rowIndexes, columnIndexes: columnIndexes)
        onReload?()
    }
}
