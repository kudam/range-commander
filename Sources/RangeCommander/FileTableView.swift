import AppKit
import SwiftUI

/// An AppKit-backed file table. NSTableView owns the double-click action,
/// which is considerably more reliable than gestures attached to SwiftUI Table rows.
struct FileTableView: NSViewRepresentable {
    private static let rowHeight: CGFloat = 28
    @AppStorage("compactFileRows") private var compactFileRows = false
    @AppStorage(FileColumnLayout.storageKey) private var savedColumnLayouts = Data()
    static let nameColumnIconLeadingInset: CGFloat = 6
    static let nameColumnIconWidth: CGFloat = 16
    static let nameColumnIconTextSpacing: CGFloat = 6
    static let nameColumnTextInset: CGFloat =
        nameColumnIconLeadingInset + nameColumnIconWidth + nameColumnIconTextSpacing

    @discardableResult
    static func configureExternalDragSource(on tableView: NSTableView) -> NSDragOperation {
        tableView.setDraggingSourceOperationMask(sourceOperationMask(forLocal: false), forLocal: false)
        tableView.setDraggingSourceOperationMask(sourceOperationMask(forLocal: true), forLocal: true)
        return sourceOperationMask(forLocal: false)
    }

    static func sourceOperationMask(forLocal isLocal: Bool) -> NSDragOperation {
        isLocal ? [.copy, .move] : .copy
    }

    static func configureInternalDropTarget(on tableView: NSTableView) {
        tableView.registerForDraggedTypes(
            [InternalFileDragRegistry.pasteboardType, .fileURL]
                + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType(rawValue: $0) }
        )
        tableView.draggingDestinationFeedbackStyle = .regular
    }

    static func rowsRequireReload(
        previousEntries: [FileEntry],
        entries: [FileEntry],
        previousShowsParentRow: Bool,
        showsParentRow: Bool,
        previousSortOrder: FileSortOrder,
        sortOrder: FileSortOrder
    ) -> Bool {
        previousEntries != entries
            || previousShowsParentRow != showsParentRow
            || previousSortOrder != sortOrder
    }

    /// Sizes end at the trailing edge and every other column starts at the leading one.
    static func alignment(
        for column: Column,
        rightToLeft: Bool = NSApplication.shared.userInterfaceLayoutDirection == .rightToLeft
    ) -> NSTextAlignment {
        (column == .size) != rightToLeft ? .right : .left
    }

    let entries: [FileEntry]
    let panelID: PanelID
    @Binding var selection: Set<String>
    let showsParentRow: Bool
    let parentRowSelected: Bool
    let quickSearchPreviewID: String?
    var quickSearchQuery: String = ""
    let isActive: Bool
    let exportCapability: FileExportCapability
    var dropEndpoint: FileTableDropEndpoint? = nil
    var acceptsDrops: (PanelID) -> Bool = { _ in true }
    var onInternalDrop: (InternalFileDropRequest) -> Bool = { _ in false }
    var onExternalDrop: (ExternalFileDropRequest) -> Bool = { _ in false }
    var onExternalDropRejected: (String) -> Void = { _ in }
    let colorScheme: ColorScheme
    let onActivate: () -> Void
    let onGoParent: () -> Void
    let onParentSelection: (Bool) -> Void
    let onOpen: (FileEntry) -> Void
    let sortOrder: FileSortOrder
    let onSort: (FileSortKey, Bool) -> Void
    var onFocusChange: (String?) -> Void = { _ in }
    var focusResetRequest: UUID? = nil
    var tableFocusRequest: TableFocusRequest? = nil
    /// Changes when the list should scroll to its selection, e.g. the folder just left (#202).
    var revealSelectionRequest: UUID? = nil
    var onCopy: (() -> Void)? = nil
    var onPaste: (() -> Void)? = nil
    var finderTagRevision: UUID? = nil
    var onExtendedMetadataChange: (Bool) -> Void = { _ in }
    /// VoiceOver's name for the list, e.g. "Left panel, Documents, active".
    var panelAccessibilityLabel: String? = nil
    /// Calculated folder sizes by entry ID (#206).
    var folderSizes: [String: FolderSizeColumnValue] = [:]

    func makeCoordinator() -> Coordinator {
        Coordinator(
            entries: entries,
            selection: selection,
            selectionBinding: $selection,
            parentRowSelected: parentRowSelected,
            quickSearchPreviewID: quickSearchPreviewID,
            isActive: isActive,
            exportCapability: exportCapability,
            dropEndpoint: dropEndpoint,
            acceptsDrops: acceptsDrops,
            onInternalDrop: onInternalDrop,
            onExternalDrop: onExternalDrop,
            onExternalDropRejected: onExternalDropRejected,
            colorScheme: colorScheme,
            onActivate: onActivate,
            onGoParent: onGoParent,
            onParentSelection: onParentSelection,
            onOpen: onOpen,
            showsParentRow: showsParentRow,
            sortOrder: sortOrder,
            onSort: onSort,
            onFocusChange: onFocusChange,
            folderSizes: folderSizes
        )
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scrollView = NSScrollView()
        _ = savedColumnLayouts
        context.coordinator.setFinderTagRevision(finderTagRevision)
        context.coordinator.panelID = panelID
        context.coordinator.onExtendedMetadataChange = onExtendedMetadataChange
        let clipView = BlankAreaClipView()
        clipView.onBlankMouseDown = { [weak coordinator = context.coordinator] in
            coordinator?.clearSelectionOnBlankArea()
        }
        context.coordinator.configureBlankAreaDropTarget(clipView)
        clipView.onWidthChange = { [weak coordinator = context.coordinator] in
            coordinator?.fillAvailableColumnWidth()
        }
        scrollView.contentView = clipView
        scrollView.hasVerticalScroller = true
        scrollView.hasHorizontalScroller = true
        scrollView.autohidesScrollers = true
        scrollView.drawsBackground = true
        scrollView.backgroundColor = Self.tableBackground(for: colorScheme)

        let tableView = ContextFileTableView()
        Self.configureExternalDragSource(on: tableView)
        tableView.onContextActivate = onActivate
        tableView.onDragExit = { [weak coordinator = context.coordinator] in coordinator?.dragExited() }
        tableView.onCopy = onCopy
        tableView.onPaste = onPaste
        let headerView = ColumnHeaderView()
        headerView.columnMenu = { [weak coordinator = context.coordinator] in coordinator?.columnMenu() }
        tableView.headerView = headerView
        tableView.headerView?.frame.size.height = 24
        tableView.backgroundColor = Self.tableBackground(for: colorScheme)
        tableView.usesAlternatingRowBackgroundColors = false
        tableView.gridStyleMask = []
        tableView.rowSizeStyle = .custom
        tableView.rowHeight = compactFileRows ? 20 : Self.rowHeight
        tableView.intercellSpacing = .zero
        // The default NSTableView overlay is rounded on current macOS themes.
        // Selection is drawn by FlatTableRowView so the active/inactive panel
        // distinction remains explicit and flat.
        tableView.selectionHighlightStyle = .none
        tableView.allowsMultipleSelection = true
        tableView.allowsEmptySelection = true
        // Keep user widths even when columns are reordered or the panel narrows.
        tableView.columnAutoresizingStyle = .noColumnAutoresizing
        tableView.allowsColumnReordering = true
        tableView.allowsColumnResizing = true
        tableView.delegate = context.coordinator
        tableView.dataSource = context.coordinator
        if dropEndpoint != nil { Self.configureInternalDropTarget(on: tableView) }
        tableView.usesAutomaticRowHeights = false
        tableView.target = context.coordinator
        tableView.doubleAction = #selector(Coordinator.openSelected(_:))
        tableView.onSelectAll = { [weak coordinator = context.coordinator] in
            coordinator?.selectAllEntries()
        }
        tableView.onSpace = { [weak coordinator = context.coordinator] in
            coordinator?.toggleFocusedSelection()
        }
        tableView.onArrow = { [weak coordinator = context.coordinator] in
            coordinator?.restoreKeyboardAnchor()
        }

        for column in Column.allCases {
            tableView.addTableColumn(Self.makeColumn(identifier: column))
        }

        scrollView.documentView = tableView
        context.coordinator.tableView = tableView
        context.coordinator.syncColumnLayout(rawData: savedColumnLayouts)
        context.coordinator.configureBlankAreaDropTarget(scrollView.contentView as? BlankAreaClipView)
        clipView.onBlankRightMouseDown = { [weak coordinator = context.coordinator, weak tableView] event in
            guard let tableView else { return }
            let pointInTable = tableView.convert(event.locationInWindow, from: nil)
            let hitRow = tableView.row(at: pointInTable)
            if FileContextMenuEventRouting.clearsSelectionOnRightClick(tableRow: hitRow) {
                coordinator?.clearSelectionOnBlankArea()
            }
        }
        context.coordinator.installClickObserver(on: tableView)
        context.coordinator.applySortDescriptor()
        context.coordinator.applySelection()
        return scrollView
    }

    static func dismantleNSView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        coordinator.cancelFinderTagReads()
    }

    func updateNSView(_ scrollView: NSScrollView, context: Context) {
        updateScrollView(scrollView, coordinator: context.coordinator)
    }

    func updateScrollView(_ scrollView: NSScrollView, coordinator: Coordinator) {
        let finderTagRevisionChanged = coordinator.setFinderTagRevision(finderTagRevision)
        coordinator.panelID = panelID
        coordinator.onExtendedMetadataChange = onExtendedMetadataChange
        coordinator.syncColumnLayout(rawData: savedColumnLayouts)
        guard let tableView = scrollView.documentView as? NSTableView else { return }
        if let panelAccessibilityLabel, tableView.accessibilityLabel() != panelAccessibilityLabel {
            tableView.setAccessibilityLabel(panelAccessibilityLabel)
        }
        let desiredHeight: CGFloat = compactFileRows ? 20 : Self.rowHeight
        if tableView.rowHeight != desiredHeight { tableView.rowHeight = desiredHeight; tableView.noteHeightOfRows(withIndexesChanged: IndexSet(integersIn: 0..<tableView.numberOfRows)) }
        let rowsChanged = Self.rowsRequireReload(
            previousEntries: coordinator.entries,
            entries: entries,
            previousShowsParentRow: coordinator.showsParentRow,
            showsParentRow: showsParentRow,
            previousSortOrder: coordinator.sortOrder,
            sortOrder: sortOrder
        )
        let selectionChanged = coordinator.selection != selection
            || coordinator.parentRowSelected != parentRowSelected
        let previewChanged = coordinator.quickSearchPreviewID != quickSearchPreviewID
        let queryChanged = coordinator.quickSearchQuery != quickSearchQuery
        coordinator.quickSearchQuery = quickSearchQuery
        let previousScrollOrigin = scrollView.contentView.bounds.origin
        coordinator.resetFocus(ifRequested: focusResetRequest)
        if coordinator.lastTableFocusRequest != tableFocusRequest {
            let previous = coordinator.lastTableFocusRequest
            coordinator.lastTableFocusRequest = tableFocusRequest
            if isActive, let tableFocusRequest, !tableFocusRequest.isInitial {
                // A newly mounted list may receive an old request after another input took focus.
                tableFocusRequest.scheduleFocus(on: tableView, firstListUpdate: previous == nil)
            }
        }
        coordinator.entries = entries
        coordinator.selection = selection
        coordinator.selectionBinding = $selection
        coordinator.showsParentRow = showsParentRow
        coordinator.parentRowSelected = parentRowSelected
        coordinator.quickSearchPreviewID = quickSearchPreviewID
        let activeStateChanged = coordinator.isActive != isActive
        let colorSchemeChanged = coordinator.colorScheme != colorScheme
        coordinator.isActive = isActive
        coordinator.exportCapability = exportCapability
        coordinator.dropEndpoint = dropEndpoint
        coordinator.acceptsDrops = acceptsDrops
        coordinator.onInternalDrop = onInternalDrop
        coordinator.onExternalDrop = onExternalDrop
        coordinator.onExternalDropRejected = onExternalDropRejected
        if dropEndpoint != nil { Self.configureInternalDropTarget(on: tableView) }
        coordinator.colorScheme = colorScheme
        coordinator.onActivate = onActivate
        coordinator.onGoParent = onGoParent
        coordinator.onParentSelection = onParentSelection
        let contextTable = tableView as? ContextFileTableView
        contextTable?.onContextActivate = onActivate
        contextTable?.onCopy = onCopy
        contextTable?.onPaste = onPaste
        contextTable?.onSelectAll = { [weak coordinator] in
            coordinator?.selectAllEntries()
        }
        contextTable?.onContextBlank = { [weak coordinator] in
            coordinator?.clearSelectionOnBlankArea()
        }
        coordinator.onOpen = onOpen
        coordinator.sortOrder = sortOrder
        coordinator.onSort = onSort
        coordinator.onFocusChange = onFocusChange
        coordinator.tableView = tableView
        coordinator.configureBlankAreaDropTarget(scrollView.contentView as? BlankAreaClipView)
        if colorSchemeChanged {
            let background = Self.tableBackground(for: colorScheme)
            scrollView.backgroundColor = background
            tableView.backgroundColor = background
        }
        if rowsChanged {
            coordinator.folderSizes = folderSizes
            coordinator.reloadRows()
        } else {
            coordinator.applyFolderSizes(folderSizes)
        }
        coordinator.applySortDescriptor()
        if rowsChanged || finderTagRevisionChanged || selectionChanged {
            coordinator.applySelection(refreshAppearance: false)
        }
        if previewChanged && (!rowsChanged || queryChanged) {
            coordinator.applyQuickSearchPreview(refreshAppearance: false)
        } else if rowsChanged {
            scrollView.contentView.scroll(to: previousScrollOrigin)
            scrollView.reflectScrolledClipView(scrollView.contentView)
        }
        coordinator.revealSelection(ifRequested: revealSelectionRequest)
        if rowsChanged || finderTagRevisionChanged || selectionChanged || previewChanged || activeStateChanged || colorSchemeChanged {
            coordinator.refreshRowAppearance()
        }
    }

    private static func tableBackground(for colorScheme: ColorScheme) -> NSColor {
        if colorScheme == .dark {
            NSColor(srgbRed: CGFloat(0x1C) / 255, green: CGFloat(0x1E) / 255, blue: CGFloat(0x21) / 255, alpha: 1)
        } else {
            NSColor(srgbRed: CGFloat(0xFC) / 255, green: CGFloat(0xFC) / 255, blue: CGFloat(0xFD) / 255, alpha: 1)
        }
    }

    /// Receives clicks below the document table directly, without competing with
    /// SwiftUI's surrounding panel gesture or waiting for selection to change.
    final class BlankAreaClipView: NSClipView {
        var onWidthChange: (() -> Void)?
        override func setFrameSize(_ newSize: NSSize) {
            let widthChanged = frame.size.width != newSize.width
            super.setFrameSize(newSize)
            if widthChanged { onWidthChange?() }
        }

        var onBlankMouseDown: (() -> Void)?
        var onBlankRightMouseDown: ((NSEvent) -> Void)?
        var onValidateDrop: ((any NSDraggingInfo) -> NSDragOperation)?
        var onAcceptDrop: ((any NSDraggingInfo) -> Bool)?
        var onDragExit: (() -> Void)?

        override func mouseDown(with event: NSEvent) {
            onBlankMouseDown?()
        }

        override func rightMouseDown(with event: NSEvent) {
            onBlankRightMouseDown?(event)
            super.rightMouseDown(with: event)
        }

        override func draggingEntered(_ sender: any NSDraggingInfo) -> NSDragOperation {
            onValidateDrop?(sender) ?? []
        }

        override func draggingUpdated(_ sender: any NSDraggingInfo) -> NSDragOperation {
            onValidateDrop?(sender) ?? []
        }

        override func draggingExited(_ sender: (any NSDraggingInfo)?) {
            onDragExit?()
        }

        override func prepareForDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            guard let operation = onValidateDrop?(sender) else { return false }
            return !operation.isEmpty
        }

        override func performDragOperation(_ sender: any NSDraggingInfo) -> Bool {
            onAcceptDrop?(sender) ?? false
        }
    }

    final class ContextFileTableView: NSTableView, WindowAwaitingList {
        var onNextWindow: (() -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            runOnNextWindow()
        }
        var onContextActivate: (() -> Void)?
        var onContextBlank: (() -> Void)?
        var onSelectAll: (() -> Void)?
        var onSpace: (() -> Void)?
        var onArrow: (() -> Void)?
        var onCopy: (() -> Void)?
        var onPaste: (() -> Void)?
        var onDragExit: (() -> Void)?

        override func draggingExited(_ sender: (any NSDraggingInfo)?) {
            super.draggingExited(sender)
            onDragExit?()
        }

        // Native Edit menu items resolve to the table only while it owns focus.
        @objc func copy(_ sender: Any?) { onCopy?() }
        @objc func paste(_ sender: Any?) { onPaste?() }

        func toggleFocusedSelection() { onSpace?() }

        override func selectAll(_ sender: Any?) {
            onSelectAll?()
        }

        override func keyDown(with event: NSEvent) {
            let modifiers = event.modifierFlags.intersection(.deviceIndependentFlagsMask)
            let hasOnlyCommand = modifiers.contains(.command)
                && !modifiers.contains(.control)
                && !modifiers.contains(.option)
                && !modifiers.contains(.shift)
            if LiveFilterKeyRouting.defersSpaceToResponder(keyCode: event.keyCode, characters: event.characters),
               modifiers.intersection([.command, .control, .option]).isEmpty {
                toggleFocusedSelection()
                return
            }
            if hasOnlyCommand, event.charactersIgnoringModifiers?.lowercased() == "a" {
                selectAll(self)
                return
            }
            if (event.keyCode == 125 || event.keyCode == 126),
               modifiers.intersection([.command, .control, .option]).isEmpty {
                onArrow?()
            }
            super.keyDown(with: event)
        }

        override func rightMouseDown(with event: NSEvent) {
            let row = row(at: convert(event.locationInWindow, from: nil))
            if FileContextMenuEventRouting.clearsSelectionOnRightClick(tableRow: row) {
                onContextBlank?()
            } else if let rowsToSelect = FileContextMenuEventRouting.rowsToSelect(
                onRightClick: row,
                selectedRows: selectedRowIndexes
            ) {
                selectRowIndexes(rowsToSelect, byExtendingSelection: false)
            }
            onContextActivate?()
            super.rightMouseDown(with: event)
        }
    }

    static let dateHeaderLeadingInset: CGFloat = 6

    static func makeColumn(identifier: Column) -> NSTableColumn {
        let column = NSTableColumn(identifier: NSUserInterfaceItemIdentifier(identifier.rawValue))
        let alignment = Self.alignment(for: identifier)
        let leadingInset: CGFloat = identifier == .name ? Self.nameColumnTextInset : (identifier == .modified || identifier == .created ? Self.dateHeaderLeadingInset : 0)
        let headerCell = AlignedHeaderCell(
            text: Self.columnTitle(identifier),
            alignment: alignment,
            leadingInset: leadingInset
        )
        column.headerCell = headerCell
        column.width = FileColumnLayout.defaultWidth(identifier)
        // The coordinator replaces a date column's minimum with its measured date-only width.
        column.minWidth = FileColumnLayout.minimumWidth(identifier)
        column.maxWidth = switch identifier {
        case .name: CGFloat.greatestFiniteMagnitude
        case .kind, .size, .modified, .created, .permissions, .fileExtension: 600
        }
        column.headerCell.alignment = alignment
        (column.dataCell as? NSCell)?.alignment = alignment
        column.sortDescriptorPrototype = NSSortDescriptor(key: identifier.rawValue, ascending: true)
        return column
    }

    private final class AlignedHeaderCell: NSTableHeaderCell {
        private let leadingInset: CGFloat

        init(text: String, alignment: NSTextAlignment, leadingInset: CGFloat) {
            self.leadingInset = leadingInset
            super.init(textCell: text)
            self.alignment = alignment
            lineBreakMode = .byTruncatingTail
            font = .systemFont(ofSize: 12.5, weight: .medium)
        }

        required init(coder: NSCoder) {
            leadingInset = 0
            super.init(coder: coder)
        }

        override func draw(withFrame cellFrame: NSRect, in controlView: NSView) {
            var textFrame = cellFrame
            // The inset belongs to the leading edge, which is the right one when mirrored.
            if controlView.userInterfaceLayoutDirection != .rightToLeft { textFrame.origin.x += leadingInset }
            textFrame.size.width = max(0, textFrame.size.width - leadingInset)
            super.draw(withFrame: textFrame, in: controlView)
        }
    }

    typealias Column = FileSortKey

    static func columnTitle(_ column: Column) -> String {
        L10n.string("table.\(column.rawValue)")
    }

    final class ColumnHeaderView: NSTableHeaderView {
        var columnMenu: (() -> NSMenu?)?
        override func menu(for event: NSEvent) -> NSMenu? { columnMenu?() }
    }

}
