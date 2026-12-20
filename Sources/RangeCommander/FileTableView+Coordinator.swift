import AppKit
import SwiftUI

private final class FinderTagReadCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool { lock.withLock { cancelled } }
    func cancel() { lock.withLock { cancelled = true } }
}

extension FileTableView {
    @MainActor
    final class Coordinator: NSObject, NSTableViewDataSource, NSTableViewDelegate, NSGestureRecognizerDelegate {
        var entries: [FileEntry]
        var selection: Set<String>
        var selectionBinding: Binding<Set<String>>
        var showsParentRow: Bool
        var parentRowSelected: Bool
        var quickSearchPreviewID: String?
        var quickSearchQuery = ""
        private var focusedEntryID: String?
        private var lastFocusResetRequest: UUID?
        private var lastRevealSelectionRequest: UUID?
        var isActive: Bool
        var exportCapability: FileExportCapability
        var dropEndpoint: FileTableDropEndpoint? {
            didSet {
                if oldValue != dropEndpoint { cancelFinderTagReads() }
            }
        }
        var acceptsDrops: (PanelID) -> Bool
        var onInternalDrop: (InternalFileDropRequest) -> Bool
        var onExternalDrop: (ExternalFileDropRequest) -> Bool
        var onExternalDropRejected: (String) -> Void
        private var activeDragTokens: Set<UUID> = []
        /// Why the drag between panels that was planned last is refused, if that needs explaining.
        private var internalDropRefusal: String?
        /// The file-system checks of the drag over the last target, so that moving the pointer within one
        /// row does not repeat them. One entry for one drag session and target; a drop checks again.
        private var dropValidation: DropValidation?
        private struct DropValidation {
            struct Key: Equatable {
                enum Items: Equatable {
                    case internalFiles([InternalFileDropSource])
                    case externalFiles([URL])
                }
                let session: Int
                let endpoint: FileTableDropEndpoint
                let targetDirectory: URL
                let items: Items
            }
            enum Outcome {
                case internalFiles(Result<InternalFileDropValidation, FileTransferRefusal>)
                case externalFiles(ExternalFileDropRequest?)
            }
            let key: Key
            let result: Outcome
        }
        /// File-system checks of a drag. Tests replace them to count how often they run.
        var internalDropValidator: (
            [InternalFileDropSource], FileTableDropEndpoint, URL
        ) -> Result<InternalFileDropValidation, FileTransferRefusal> = { sources, target, directory in
            FileDropPlanner.validate(sources: sources, target: target, targetDirectory: directory)
        }
        var externalDropValidator: ([URL], FileTableDropEndpoint, URL) -> ExternalFileDropRequest? = {
            ExternalFileDropPlanner.makeRequest(urls: $0, target: $1, targetDirectory: $2)
        }
        /// The modifier keys held now. They can change during a drag without a new validation.
        var dropModifiers: () -> FileDropModifiers = {
            FileDropModifiers(command: NSEvent.modifierFlags.contains(.command),
                              option: NSEvent.modifierFlags.contains(.option))
        }
        var colorScheme: ColorScheme
        var onActivate: () -> Void
        var onGoParent: () -> Void
        var onParentSelection: (Bool) -> Void
        var onOpen: (FileEntry) -> Void
        var sortOrder: FileSortOrder
        var onSort: (FileSortKey, Bool) -> Void
        var onFocusChange: (String?) -> Void
        weak var tableView: NSTableView?
        var lastTableFocusRequest: TableFocusRequest?
        var folderSizes: [String: FolderSizeColumnValue]
        private(set) var rowReloadCount = 0
        private(set) var folderSizeReloads = 0
        private(set) var lastFolderSizeReloadRows = IndexSet()
        private var isApplyingSelection = false
        private var restoreAnchorAfterSpace = false
        private var isApplyingSort = false
        static let rowViewIdentifier = NSUserInterfaceItemIdentifier("rowView")
        static let nameCellIdentifier = NSUserInterfaceItemIdentifier("nameCell")
        static let parentNameCellIdentifier = NSUserInterfaceItemIdentifier("parentNameCell")
        static let textCellIdentifier = NSUserInterfaceItemIdentifier("textCell")

        var panelID: PanelID = .left
        var columnDefaults: UserDefaults = .standard
        var iconCache: FileIconCache = .shared
        private(set) var rowAppearanceRefreshCount = 0
        var onExtendedMetadataChange: (Bool) -> Void = { _ in }
        var finderTagReader: @Sendable (URL, [MountedVolume]) throws -> [FinderTag] = { url, mounts in
            try FinderTagService(mounts: { mounts }).read(at: url)
        }
        var finderTagWork = BoundedFileSystemWork.finderTags
        var onFinderTagsLoaded: (() -> Void)?
        private let finderTagWorkKey = UUID().uuidString
        private var finderTags: [String: [FinderTag]] = [:]
        private var pendingTagURLs: [String: URL] = [:]
        private var finderTagTask: Task<Void, Never>?
        private var finderTagRevision: UUID?
        private var finderTagGeneration = UUID()
        private var finderTagCancellation: FinderTagReadCancellation?

        deinit {
            finderTagCancellation?.cancel()
            finderTagTask?.cancel()
        }

        @discardableResult
        func setFinderTagRevision(_ revision: UUID?) -> Bool {
            guard finderTagRevision != revision else { return false }
            finderTagRevision = revision
            cancelFinderTagReads()
            reloadRows()
            return true
        }

        func cancelFinderTagReads() {
            finderTagGeneration = UUID()
            finderTagCancellation?.cancel()
            finderTagCancellation = nil
            finderTagTask?.cancel()
            finderTagTask = nil
            finderTags.removeAll()
            pendingTagURLs.removeAll()
        }

        func finderTags(for entry: FileEntry) -> [FinderTag] {
            requestFinderTags(for: entry)
            return finderTags[entry.id] ?? []
        }

        /// Cell creation is lazy. Never enqueue the whole directory or perform IO
        /// in a row renderer; at most one small batch per panel uses the passive lane.
        private func requestFinderTags(for entry: FileEntry) {
            guard exportCapability == .localFilesystem, finderTags[entry.id] == nil,
                  dropEndpoint.map({ $0.capability == .localFilesystem && $0.directory.standardizedFileURL == entry.url.deletingLastPathComponent().standardizedFileURL }) ?? true,
                  !MountedVolumeTable.isPossiblyNetwork(entry.url), pendingTagURLs.count < 128 else { return }
            pendingTagURLs[entry.id] = entry.url
            guard finderTagTask == nil else { return }
            let generation = finderTagGeneration
            finderTagTask = Task(priority: .background) { [weak self] in
                try? await Task.sleep(for: .milliseconds(20))
                while let self, !Task.isCancelled, self.finderTagGeneration == generation, !self.pendingTagURLs.isEmpty {
                    let batch = Array(self.pendingTagURLs.values.prefix(64))
                    for url in batch { self.pendingTagURLs.removeValue(forKey: url.path) }
                    let reader = self.finderTagReader
                    let work = self.finderTagWork
                    let key = self.finderTagWorkKey
                    let cancellation = FinderTagReadCancellation()
                    self.finderTagCancellation = cancellation
                    let result = try? await work.run(timeout: 2, key: key) {
                        let mounts = try MountedVolumeTable.read()
                        var tags: [String: [FinderTag]] = [:]
                        for url in batch {
                            guard !cancellation.isCancelled else { break }
                            tags[url.path] = (try? reader(url, mounts)) ?? []
                        }
                        return tags
                    }
                    // Timeout/cancellation cannot interrupt the current syscall,
                    // but it must prevent the rest of this batch from touching files.
                    cancellation.cancel()
                    guard !Task.isCancelled, self.finderTagGeneration == generation else { return }
                    // Cache unavailable values too; do not retry a denied read per frame.
                    for url in batch { self.finderTags[url.path] = [] }
                    for (path, tags) in result ?? [:] { self.finderTags[path] = tags }
                    if let table = self.tableView {
                        let visible = table.rows(in: table.visibleRect)
                        let rows = IndexSet(integersIn: visible.location..<(visible.location + visible.length))
                        if let column = table.tableColumns.firstIndex(where: { $0.identifier.rawValue == Column.name.rawValue }) {
                            table.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: column))
                        }
                    }
                    self.onFinderTagsLoaded?()
                }
                if let self, self.finderTagGeneration == generation { self.finderTagTask = nil }
            }
        }

        private var isApplyingColumnLayout = false
        private var appliedColumnLayout: FileColumnLayout?
        private var syncedColumnLayoutData: Data?
        private var syncedColumnLayoutPanelID: PanelID?

        func syncColumnLayout(rawData: Data) {
            if appliedColumnLayout != nil,
               syncedColumnLayoutData == rawData,
               syncedColumnLayoutPanelID == panelID {
                return
            }
            syncedColumnLayoutData = rawData
            syncedColumnLayoutPanelID = panelID
            applyColumnLayout(FileColumnLayout.load(for: panelID, defaults: columnDefaults))
        }

        func applyColumnLayout(_ layout: FileColumnLayout) {
            guard let tableView, appliedColumnLayout != layout else { return }
            isApplyingColumnLayout = true
            for (index, item) in layout.normalized().items.enumerated() {
                guard let column = tableView.tableColumns.first(where: { $0.identifier.rawValue == item.column.rawValue }),
                      let oldIndex = tableView.tableColumns.firstIndex(of: column) else { continue }
                if oldIndex != index { tableView.moveColumn(oldIndex, toColumn: index) }
                column.width = item.width
                column.isHidden = item.hidden
            }
            appliedColumnLayout = layout
            isApplyingColumnLayout = false
            fillAvailableColumnWidth()
            // NSViewRepresentable updates must not publish panel changes inline.
            DispatchQueue.main.async { [weak self] in
                self?.onExtendedMetadataChange(layout.needsExtendedMetadata)
            }
        }

        func columnMenu() -> NSMenu {
            let menu = NSMenu()
            menu.autoenablesItems = false
            for column in Column.allCases {
                let item = NSMenuItem(title: FileTableView.columnTitle(column), action: #selector(toggleColumn(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = column.rawValue
                item.state = tableView?.tableColumns.first(where: { $0.identifier.rawValue == column.rawValue })?.isHidden == false ? .on : .off
                item.isEnabled = column != .name
                menu.addItem(item)
            }
            return menu
        }

        @objc func toggleColumn(_ item: NSMenuItem) {
            guard let key = item.representedObject as? String, key != Column.name.rawValue,
                  let column = tableView?.tableColumns.first(where: { $0.identifier.rawValue == key }) else { return }
            onActivate()
            column.isHidden.toggle()
            saveColumnLayout()
        }

        /// Date columns that show the date alone because the full date and time do not fit (#238).
        private(set) var dateOnlyColumns: Set<Column> = []

        // The stored width is the user's preferred width. The widths shown are fitted to the
        // pane for display only (`FileColumnFit`) and are never persisted as a preference:
        // extra space goes to Name, and a narrow pane takes width from Kind first.
        // A Name column the user made narrower keeps its width.
        func fillAvailableColumnWidth() {
            guard !isApplyingColumnLayout, let tableView, let layout = appliedColumnLayout,
                  let available = availableColumnWidth() else { return }
            let visible = tableView.tableColumns.filter { !$0.isHidden }
            let columns = fitColumns(visible, layout: layout)
            let fit = FileColumnFit.resolve(columns: columns, available: available,
                                            keepsNameWidth: layout.keepsNameWidth == true,
                                            fixed: draggedColumn)
            isApplyingColumnLayout = true
            for column in visible {
                guard let fitted = columns.first(where: { $0.key.rawValue == column.identifier.rawValue }) else { continue }
                if fitted.fullDateWidth != nil, abs(column.minWidth - fitted.minimum) > 0.5 {
                    column.minWidth = fitted.minimum
                }
                if let width = fit.widths[fitted.key], abs(column.width - width) > 0.5 {
                    column.width = width
                }
            }
            isApplyingColumnLayout = false
            applyDateOnlyColumns(fit.dateOnlyColumns)
        }

        /// The pane's width for the columns themselves. The table's style adds padding around
        /// them (for the inset style, 10 pt on each side and 6 pt more in the first and last
        /// column); it is measured, not assumed.
        private func availableColumnWidth() -> CGFloat? {
            guard let tableView, let clipView = tableView.enclosingScrollView?.contentView else { return nil }
            return clipView.bounds.width - Self.horizontalOverhead(of: tableView)
        }

        static func horizontalOverhead(of tableView: NSTableView) -> CGFloat {
            let visible = tableView.tableColumns.indices.filter { !tableView.tableColumns[$0].isHidden }
            guard let first = visible.first, let last = visible.last else { return 0 }
            let widths = visible.reduce(0) { $0 + tableView.tableColumns[$1].width }
            let firstRect = tableView.rect(ofColumn: first), lastRect = tableView.rect(ofColumn: last)
            let span = max(firstRect.maxX, lastRect.maxX) - min(firstRect.minX, lastRect.minX)
            // The padding before the first column, which a right-to-left table puts at the right edge.
            let leading = tableView.userInterfaceLayoutDirection == .rightToLeft
                ? tableView.bounds.maxX - firstRect.maxX
                : firstRect.minX
            return max(0, span - widths + 2 * leading)
        }

        /// Only a drag in the header sets resizedColumn; that column keeps the dragged width.
        private var draggedColumn: Column? {
            guard let tableView, let index = tableView.headerView?.resizedColumn,
                  tableView.tableColumns.indices.contains(index) else { return nil }
            return Column(rawValue: tableView.tableColumns[index].identifier.rawValue)
        }

        private func fitColumns(_ columns: [NSTableColumn], layout: FileColumnLayout) -> [FileColumnFit.Column] {
            let isDate: (Column) -> Bool = { $0 == .modified || $0 == .created }
            let dateWidths = columns.contains { Column(rawValue: $0.identifier.rawValue).map(isDate) == true }
                ? Self.dateTextWidths() : nil
            return columns.compactMap { column in
                guard let key = Column(rawValue: column.identifier.rawValue) else { return nil }
                let preferred = layout.items.first { $0.column == key }?.width ?? column.width
                guard isDate(key), let dateWidths else {
                    return FileColumnFit.Column(key: key, preferred: preferred,
                                                minimum: FileColumnLayout.minimumWidth(key))
                }
                let header = Self.headerWidth(of: column)
                return FileColumnFit.Column(key: key, preferred: preferred,
                                            minimum: max(dateWidths.dateOnly, header),
                                            fullDateWidth: max(dateWidths.full, header))
            }
        }

        /// The width a header needs for its title, its leading inset and the sort indicator.
        static func headerWidth(of column: NSTableColumn) -> CGFloat {
            let cell = column.headerCell
            let bounds = NSRect(x: 0, y: 0, width: 200, height: 24)
            // The indicator sits at the trailing edge, which is the left one in a right-to-left header.
            let indicator = cell.sortIndicatorRect(forBounds: bounds)
            let sortIndicator = min(bounds.maxX - indicator.minX, indicator.maxX - bounds.minX)
            return ceil(FileTableView.dateHeaderLeadingInset + cell.cellSize.width + sortIndicator)
        }

        private static var dateTextWidthCache: [String: (full: Double, dateOnly: Double)] = [:]

        /// The widths of a date cell for the widest full and date-only text in `locale`, measured
        /// with the cell's own text field and insets. Cached per date format.
        static func dateTextWidths(locale: Locale = .autoupdatingCurrent) -> (full: Double, dateOnly: Double) {
            let reference = Date(timeIntervalSinceReferenceDate: 0)
            let key = [locale.identifier,
                       FileDateColumnStyle.full.text(for: reference, locale: locale),
                       FileDateColumnStyle.dateOnly.text(for: reference, locale: locale)].joined(separator: "|")
            if let cached = dateTextWidthCache[key] { return cached }
            let field = makeLabelField()
            let measure: (String) -> Double = { text in
                field.stringValue = text
                return field.intrinsicContentSize.width
            }
            let insets = Double(2 * FileTextTableCellView.horizontalInset)
            let widths = (
                full: ceil(FileDateColumnStyle.full.widestTextWidth(locale: locale, measure: measure)) + insets,
                dateOnly: ceil(FileDateColumnStyle.dateOnly.widestTextWidth(locale: locale, measure: measure)) + insets
            )
            dateTextWidthCache[key] = widths
            return widths
        }

        private func applyDateOnlyColumns(_ columns: Set<Column>) {
            let changed = columns.symmetricDifference(dateOnlyColumns)
            dateOnlyColumns = columns
            guard !changed.isEmpty, let tableView, tableView.numberOfRows > 0 else { return }
            let indexes = IndexSet(tableView.tableColumns.indices.filter { index in
                Column(rawValue: tableView.tableColumns[index].identifier.rawValue).map(changed.contains) == true
            })
            guard !indexes.isEmpty else { return }
            tableView.reloadData(forRowIndexes: IndexSet(integersIn: 0..<tableView.numberOfRows), columnIndexes: indexes)
        }

        /// Name's width when it takes the rest of the pane beside the other visible columns at
        /// their preferred widths.
        private func availableWidth(for name: NSTableColumn, layout: FileColumnLayout) -> CGFloat? {
            guard let tableView, let available = availableColumnWidth() else { return nil }
            let others = fitColumns(tableView.tableColumns.filter { !$0.isHidden && $0 !== name }, layout: layout)
            return available - others.reduce(0) { $0 + FileColumnFit.desiredWidth(of: $1) }
        }

        func tableViewColumnDidMove(_ notification: Notification) {
            saveColumnLayout()
        }
        func tableViewColumnDidResize(_ notification: Notification) {
            let column = notification.userInfo?["NSTableColumn"] as? NSTableColumn
            // AppKit also resizes Name itself, for example when the table moves to a
            // window. Only a drag in the header sets resizedColumn.
            if column?.identifier.rawValue == Column.name.rawValue, tableView?.headerView?.resizedColumn == -1 {
                fillAvailableColumnWidth()
                return
            }
            saveColumnLayout(resizedColumn: column)
        }

        func saveColumnLayout(resizedColumn: NSTableColumn? = nil) {
            guard !isApplyingColumnLayout, let tableView, let previous = appliedColumnLayout else { return }
            var keepsNameWidth = previous.keepsNameWidth
            if let resizedColumn, resizedColumn.identifier.rawValue == Column.name.rawValue,
               let available = availableWidth(for: resizedColumn, layout: previous) {
                keepsNameWidth = resizedColumn.width < available - 0.5
            }
            // Only the resized column takes its shown width; the others may be fitted to the pane.
            let layout = FileColumnLayout(items: tableView.tableColumns.compactMap { column in
                guard let key = Column(rawValue: column.identifier.rawValue) else { return nil }
                let width = resizedColumn === column
                    ? column.width
                    : (previous.items.first { $0.column == key }?.width ?? column.width)
                return FileColumnLayout.Item(column: key, width: width, hidden: column.isHidden)
            }, keepsNameWidth: keepsNameWidth)
            appliedColumnLayout = layout
            layout.save(for: panelID, defaults: columnDefaults)
            syncedColumnLayoutData = columnDefaults.data(forKey: FileColumnLayout.storageKey) ?? Data()
            syncedColumnLayoutPanelID = panelID
            fillAvailableColumnWidth()
            onExtendedMetadataChange(layout.needsExtendedMetadata)
        }

        init(
            entries: [FileEntry],
            selection: Set<String>,
            selectionBinding: Binding<Set<String>>,
            parentRowSelected: Bool = false,
            quickSearchPreviewID: String? = nil,
            isActive: Bool = false,
            exportCapability: FileExportCapability = .unavailable,
            dropEndpoint: FileTableDropEndpoint? = nil,
            acceptsDrops: @escaping (PanelID) -> Bool = { _ in true },
            onInternalDrop: @escaping (InternalFileDropRequest) -> Bool = { _ in false },
            onExternalDrop: @escaping (ExternalFileDropRequest) -> Bool = { _ in false },
            onExternalDropRejected: @escaping (String) -> Void = { _ in },
            colorScheme: ColorScheme = .light,
            onActivate: @escaping () -> Void,
            onGoParent: @escaping () -> Void = {},
            onParentSelection: @escaping (Bool) -> Void = { _ in },
            onOpen: @escaping (FileEntry) -> Void,
            showsParentRow: Bool = false,
            sortOrder: FileSortOrder = .nameAscending,
            onSort: @escaping (FileSortKey, Bool) -> Void = { _, _ in },
            onFocusChange: @escaping (String?) -> Void = { _ in },
            folderSizes: [String: FolderSizeColumnValue] = [:]
        ) {
            self.entries = entries
            self.selection = selection
            self.selectionBinding = selectionBinding
            self.showsParentRow = showsParentRow
            self.parentRowSelected = parentRowSelected
            self.quickSearchPreviewID = quickSearchPreviewID
            self.folderSizes = folderSizes
            self.isActive = isActive
            self.exportCapability = exportCapability
            self.dropEndpoint = dropEndpoint
            self.acceptsDrops = acceptsDrops
            self.onInternalDrop = onInternalDrop
            self.onExternalDrop = onExternalDrop
            self.onExternalDropRejected = onExternalDropRejected
            self.colorScheme = colorScheme
            self.onActivate = onActivate
            self.onGoParent = onGoParent
            self.onParentSelection = onParentSelection
            self.onOpen = onOpen
            self.sortOrder = sortOrder
            self.onSort = onSort
            self.onFocusChange = onFocusChange
        }

        func numberOfRows(in tableView: NSTableView) -> Int {
            entries.count + (showsParentRow ? 1 : 0)
        }

        func configureBlankAreaDropTarget(_ clipView: BlankAreaClipView?) {
            guard let clipView else { return }
            guard let dropEndpoint else {
                clipView.unregisterDraggedTypes()
                clipView.onValidateDrop = nil
                clipView.onAcceptDrop = nil
                clipView.onDragExit = nil
                return
            }
            clipView.registerForDraggedTypes(
                [InternalFileDragRegistry.pasteboardType, .fileURL]
                    + NSFilePromiseReceiver.readableDraggedTypes.map { NSPasteboard.PasteboardType(rawValue: $0) }
            )
            clipView.onValidateDrop = { [weak self] info in
                self?.validateBlankAreaDrop(info, endpoint: dropEndpoint) ?? []
            }
            clipView.onAcceptDrop = { [weak self] info in
                self?.acceptBlankAreaDrop(info, endpoint: dropEndpoint) ?? false
            }
            clipView.onDragExit = { [weak self] in self?.dragExited() }
        }

        func validateBlankAreaDrop(_ info: any NSDraggingInfo, endpoint: FileTableDropEndpoint) -> NSDragOperation {
            guard let request = makeDropRequest(info: info, targetDirectory: endpoint.directory, reusesValidation: true),
                  request.targetPanelID == endpoint.panelID,
                  request.targetTabID == endpoint.tabID else { return rejectedExternalOperation(info) }
            return request.dragOperation
        }

        func acceptBlankAreaDrop(_ info: any NSDraggingInfo, endpoint: FileTableDropEndpoint) -> Bool {
            guard let request = makeDropRequest(info: info, targetDirectory: endpoint.directory, reusesValidation: false),
                  request.targetPanelID == endpoint.panelID,
                  request.targetTabID == endpoint.tabID else { return rejectExternalDrop(info) }
            return submit(request)
        }

        /// While the drag moves, checks of the same session and target are reused; a drop checks everything again.
        func tableDropRequest(info: any NSDraggingInfo, row: Int, reusesValidation: Bool) -> FilePanelDropRequest? {
            internalDropRefusal = nil
            guard let dropEndpoint,
                  let targetDirectory = FileDropPlanner.targetDirectory(
                      proposedRow: row,
                      entries: entries,
                      showsParentRow: showsParentRow,
                      currentDirectory: dropEndpoint.directory
                  ) else { return nil }
            return makeDropRequest(info: info, targetDirectory: targetDirectory, reusesValidation: reusesValidation)
        }

        func tableView(_ tableView: NSTableView, pasteboardWriterForRow row: Int) -> (any NSPasteboardWriting)? {
            pasteboardWriter(forRow: row)
        }

        func pasteboardWriter(forRow row: Int) -> (any NSPasteboardWriting)? {
            guard let entry = entry(forTableRow: row),
                  let url = exportCapability.fileURL(for: entry) else { return nil }
            onActivate()
            let item = NSPasteboardItem()
            item.setString(url.absoluteString, forType: .fileURL)
            if let dropEndpoint, dropEndpoint.capability == exportCapability,
               let identity = try? FileObjectIdentity.capture(at: url) {
                let source = InternalFileDropSource(
                    panelID: dropEndpoint.panelID,
                    tabID: dropEndpoint.tabID,
                    directory: dropEndpoint.directory,
                    capability: dropEndpoint.capability,
                    url: url.standardizedFileURL,
                    identity: identity
                )
                let token = InternalFileDragRegistry.register(source)
                activeDragTokens.insert(token)
                item.setString(token.uuidString, forType: InternalFileDragRegistry.pasteboardType)
            }
            return item
        }

        func tableView(_ tableView: NSTableView, draggingSession: NSDraggingSession,
                       endedAt screenPoint: NSPoint, operation: NSDragOperation) {
            endDragging()
        }

        func endDragging() {
            InternalFileDragRegistry.remove(activeDragTokens)
            activeDragTokens.removeAll()
            dropValidation = nil
        }

        /// The drag left this view or ended, so its checks are not kept.
        func dragExited() {
            dropValidation = nil
        }

        func validateDrop(_ info: any NSDraggingInfo, row: Int) -> NSDragOperation {
            tableDropRequest(info: info, row: row, reusesValidation: true)?.dragOperation ?? rejectedExternalOperation(info)
        }

        func acceptDrop(_ info: any NSDraggingInfo, row: Int) -> Bool {
            guard let request = tableDropRequest(info: info, row: row, reusesValidation: false) else { return rejectExternalDrop(info) }
            return submit(request)
        }

        func tableView(_ tableView: NSTableView, validateDrop info: any NSDraggingInfo,
                       proposedRow row: Int, proposedDropOperation dropOperation: NSTableView.DropOperation) -> NSDragOperation {
            guard let request = tableDropRequest(info: info, row: row, reusesValidation: true),
                  let dropEndpoint,
                  request.targetPanelID == dropEndpoint.panelID,
                  request.targetTabID == dropEndpoint.tabID else { return rejectedExternalOperation(info) }
            let feedbackRow = (0..<tableView.numberOfRows).contains(row) ? row : -1
            tableView.setDropRow(feedbackRow, dropOperation: .on)
            return request.dragOperation
        }

        func tableView(_ tableView: NSTableView, acceptDrop info: any NSDraggingInfo,
                       row: Int, dropOperation: NSTableView.DropOperation) -> Bool {
            guard let request = tableDropRequest(info: info, row: row, reusesValidation: false) else { return rejectExternalDrop(info) }
            return submit(request)
        }

        /// A refused drag between panels is let through, so that dropping it explains the refusal.
        private func rejectedExternalOperation(_ info: any NSDraggingInfo) -> NSDragOperation {
            guard let dropEndpoint, acceptsDrops(dropEndpoint.panelID) else { return [] }
            if internalDropRefusal != nil {
                let mask = info.draggingSourceOperationMask
                return mask.contains(.move) ? .move : mask.intersection(.copy)
            }
            let items = info.draggingPasteboard.pasteboardItems ?? []
            guard !items.isEmpty, info.draggingSourceOperationMask.contains(.copy),
                  !items.contains(where: { $0.types.contains(InternalFileDragRegistry.pasteboardType) }) else { return [] }
            return .copy
        }

        private func rejectExternalDrop(_ info: any NSDraggingInfo) -> Bool {
            guard let dropEndpoint, acceptsDrops(dropEndpoint.panelID) else { return false }
            if let message = internalDropRefusal {
                DispatchQueue.main.async { self.onExternalDropRejected(message) }
                return false
            }
            guard !rejectedExternalOperation(info).isEmpty else { return false }
            let key = ExternalFileDropPlanner.sourceURLs(from: info.draggingPasteboard) == nil
                ? "drop.unsupportedSource" : "drop.invalidDestination"
            DispatchQueue.main.async { self.onExternalDropRejected(L10n.string(key)) }
            return true
        }

        private func makeDropRequest(info: any NSDraggingInfo, targetDirectory: URL,
                                     reusesValidation: Bool) -> FilePanelDropRequest? {
            internalDropRefusal = nil
            if !reusesValidation { dropValidation = nil }
            guard let dropEndpoint, acceptsDrops(dropEndpoint.panelID) else { return nil }
            let pasteboard = info.draggingPasteboard
            let items = pasteboard.pasteboardItems ?? []
            let hasInternalTokens = items.contains { $0.types.contains(InternalFileDragRegistry.pasteboardType) }
            let modifiers = dropModifiers()
            let mask = info.draggingSourceOperationMask
            if hasInternalTokens {
                guard !items.isEmpty,
                      items.allSatisfy({ $0.types.contains(InternalFileDragRegistry.pasteboardType) }),
                      !modifiers.command || !modifiers.option else { return nil }
                let tokenStrings = items.compactMap { $0.string(forType: InternalFileDragRegistry.pasteboardType) }
                guard tokenStrings.count == items.count else { return nil }
                let tokens = tokenStrings.compactMap(UUID.init(uuidString:))
                guard tokens.count == tokenStrings.count else { return nil }
                let sources = tokens.compactMap(InternalFileDragRegistry.source(for:))
                guard sources.count == tokens.count else { return nil }
                let key = DropValidation.Key(session: info.draggingSequenceNumber, endpoint: dropEndpoint,
                                             targetDirectory: targetDirectory, items: .internalFiles(sources))
                let validation: Result<InternalFileDropValidation, FileTransferRefusal>
                if reusesValidation, let cached = dropValidation, cached.key == key,
                   case .internalFiles(let result) = cached.result {
                    validation = result
                } else {
                    validation = internalDropValidator(sources, dropEndpoint, targetDirectory)
                    if reusesValidation { dropValidation = DropValidation(key: key, result: .internalFiles(validation)) }
                }
                switch validation.flatMap({
                    FileDropPlanner.request(from: $0, modifiers: modifiers, sourceOperationMask: mask)
                }) {
                case .success(let request): return .internalFiles(request)
                case .failure(let refusal):
                    internalDropRefusal = refusal.message
                    return nil
                }
            }
            // The same order of checks as `ExternalFileDropPlanner.makeRequest(from:...)`.
            guard !modifiers.command,
                  dropEndpoint.capability == .localFilesystem,
                  mask.contains(.copy),
                  let urls = ExternalFileDropPlanner.sourceURLs(from: pasteboard) else { return nil }
            let key = DropValidation.Key(session: info.draggingSequenceNumber, endpoint: dropEndpoint,
                                         targetDirectory: targetDirectory, items: .externalFiles(urls))
            let request: ExternalFileDropRequest?
            if reusesValidation, let cached = dropValidation, cached.key == key,
               case .externalFiles(let result) = cached.result {
                request = result
            } else {
                request = externalDropValidator(urls, dropEndpoint, targetDirectory)
                if reusesValidation { dropValidation = DropValidation(key: key, result: .externalFiles(request)) }
            }
            return request.map { .externalFiles($0) }
        }

        func makeExternalDropRequest(info: any NSDraggingInfo, endpoint: FileTableDropEndpoint) -> ExternalFileDropRequest? {
            ExternalFileDropPlanner.makeRequest(
                from: info.draggingPasteboard,
                target: endpoint,
                targetDirectory: endpoint.directory,
                modifiers: FileDropModifiers(
                    command: NSEvent.modifierFlags.contains(.command),
                    option: NSEvent.modifierFlags.contains(.option)
                ),
                sourceOperationMask: info.draggingSourceOperationMask
            )
        }

        func submit(_ request: FilePanelDropRequest) -> Bool {
            switch request {
            case .internalFiles(let internalRequest): return onInternalDrop(internalRequest)
            case .externalFiles(let externalRequest):
                if onExternalDrop(externalRequest) { return true }
                DispatchQueue.main.async { self.onExternalDropRejected(L10n.string("drop.unavailable")) }
                return false
            }
        }

        func tableView(_ tableView: NSTableView, rowViewForRow row: Int) -> NSTableRowView? {
            let rowView = (tableView.makeView(withIdentifier: Self.rowViewIdentifier, owner: self) as? FlatTableRowView)
                ?? FlatTableRowView(identifier: Self.rowViewIdentifier, isActive: isActive, colorScheme: colorScheme)
            rowView.isActive = isActive
            rowView.colorScheme = colorScheme
            rowView.hasFileSelection = isVisiblySelected(row, in: tableView)
            rowView.isQuickSearchPreview = isQuickSearchPreview(row)
            rowView.needsDisplay = true
            return rowView
        }

        func tableView(_ tableView: NSTableView, viewFor tableColumn: NSTableColumn?, row: Int) -> NSView? {
            guard let identifier = tableColumn?.identifier.rawValue else { return nil }

            if showsParentRow && row == 0 {
                switch identifier {
                case Column.name.rawValue:
                    return parentNameCell(in: tableView, row: row)
                case Column.kind.rawValue:
                    return metadataCell(in: tableView, row: row, text: L10n.string("file.directory"))
                case Column.size.rawValue:
                    return metadataCell(in: tableView, row: row, text: "—", alignment: FileTableView.alignment(for: .size))
                case Column.modified.rawValue, Column.created.rawValue, Column.permissions.rawValue, Column.fileExtension.rawValue:
                    return metadataCell(in: tableView, row: row, text: "—")
                default:
                    return nil
                }
            }

            guard let entry = entry(forTableRow: row) else { return nil }

            switch identifier {
            case Column.name.rawValue:
                return nameCell(in: tableView, row: row, for: entry)
            case Column.kind.rawValue:
                return metadataCell(in: tableView, row: row, text: entry.displayKind)
            case Column.size.rawValue:
                if entry.isDirectory, let size = folderSizes[entry.id] {
                    return metadataCell(in: tableView, row: row, text: size.displayText, alignment: FileTableView.alignment(for: .size),
                                        annotation: size.annotation)
                }
                return metadataCell(in: tableView, row: row, text: entry.displaySize, alignment: FileTableView.alignment(for: .size))
            case Column.modified.rawValue:
                return dateCell(in: tableView, row: row, date: entry.modified, column: .modified)
            case Column.created.rawValue:
                return dateCell(in: tableView, row: row, date: entry.created, column: .created)
            case Column.permissions.rawValue:
                return metadataCell(in: tableView, row: row, text: entry.displayPermissions)
            case Column.fileExtension.rawValue:
                return metadataCell(in: tableView, row: row, text: entry.displayExtension)
            default:
                return nil
            }
        }

        func tableViewSelectionDidChange(_ notification: Notification) {
            guard !isApplyingSelection, let tableView else { return }
            tableView.window?.makeFirstResponder(tableView)
            let updatedSelection = FileTableSelection.entryIDs(
                for: tableView.selectedRowIndexes,
                entries: entries,
                showsParentRow: showsParentRow
            )
            let parentSelected = showsParentRow && tableView.selectedRowIndexes.contains(0)
            let focusRow = NSApp.currentEvent?.type == .leftMouseDown ? tableView.clickedRow : tableView.selectedRow
            focusedEntryID = entry(forTableRow: focusRow)?.id
            onFocusChange(focusedEntryID)
            writeSelection(updatedSelection)
            parentRowSelected = parentSelected
            onParentSelection(parentSelected)
            refreshRowAppearance()
            onActivate()
        }

        func installClickObserver(on table: NSTableView) {
            let observer = NSClickGestureRecognizer(target: self, action: #selector(tableClicked(_:)))
            observer.delegate = self
            observer.delaysPrimaryMouseButtonEvents = false
            table.addGestureRecognizer(observer)
        }

        func gestureRecognizer(_ gestureRecognizer: NSGestureRecognizer,
                               shouldRecognizeSimultaneouslyWith otherGestureRecognizer: NSGestureRecognizer) -> Bool {
            // Observe the completed click without cancelling NSTableView's own
            // selection and double-click recognizers.
            true
        }

        @objc private func tableClicked(_ recognizer: NSClickGestureRecognizer) {
            guard recognizer.state == .ended, let tableView else { return }
            if tableView.row(at: recognizer.location(in: tableView)) < 0 {
                clearSelectionOnBlankArea()
            } else {
                // Selection changes already activate through the table delegate;
                // this also covers clicking an already-selected inactive row.
                onActivate()
            }
        }

        func clearSelectionOnBlankArea() {
            guard let tableView else { return }
            // The parent row is represented separately from `selection`, so
            // clearing AppKit's native selection alone leaves its custom row
            // highlight behind. Clear both sources of selection state.
            isApplyingSelection = true
            tableView.deselectAll(nil)
            tableView.selectRowIndexes([], byExtendingSelection: false)
            isApplyingSelection = false
            tableView.window?.makeFirstResponder(tableView)
            focusedEntryID = nil
            onFocusChange(nil)
            writeSelection([])
            parentRowSelected = false
            onParentSelection(false)
            onActivate()
            DispatchQueue.main.async { [weak self] in
                self?.refreshRowAppearance()
            }
        }

        func tableView(_ tableView: NSTableView, sortDescriptorsDidChange oldDescriptors: [NSSortDescriptor]) {
            guard !isApplyingSort,
                  let descriptor = tableView.sortDescriptors.first,
                  let key = FileSortKey(rawValue: descriptor.key ?? "") else { return }
            onSort(key, descriptor.ascending)
        }

        func applySortDescriptor() {
            guard let tableView else { return }
            let current = tableView.sortDescriptors.first
            guard current?.key != sortOrder.key.rawValue || current?.ascending != sortOrder.ascending else {
                return
            }

            isApplyingSort = true
            tableView.sortDescriptors = [
                NSSortDescriptor(key: sortOrder.key.rawValue, ascending: sortOrder.ascending)
            ]
            isApplyingSort = false
        }

        @objc func openSelected(_ sender: Any?) {
            guard let tableView,
                  tableView.clickedRow >= 0 else { return }

            if showsParentRow && tableView.clickedRow == 0 {
                writeSelection([])
                isApplyingSelection = true
                tableView.selectRowIndexes([], byExtendingSelection: false)
                isApplyingSelection = false
                onActivate()
                onGoParent()
                return
            }

            guard let entry = entry(forTableRow: tableView.clickedRow) else { return }
            writeSelection([entry.id])
            isApplyingSelection = true
            tableView.selectRowIndexes(IndexSet(integer: tableView.clickedRow), byExtendingSelection: false)
            isApplyingSelection = false
            onActivate()
            onOpen(entry)
        }

        func writeSelection(_ updatedSelection: Set<String>) {
            selection = updatedSelection
            selectionBinding.wrappedValue = updatedSelection
        }

        func reloadRows() {
            rowReloadCount += 1
            isApplyingSelection = true
            tableView?.reloadData()
            isApplyingSelection = false
        }

        /// A batch of calculated folder sizes (#206) reloads only the Size cells whose value changed.
        func applyFolderSizes(_ updated: [String: FolderSizeColumnValue]) {
            guard updated != folderSizes else { return }
            let previous = folderSizes
            folderSizes = updated
            guard let tableView,
                  let column = tableView.tableColumns.firstIndex(where: { $0.identifier.rawValue == Column.size.rawValue }) else { return }
            let offset = showsParentRow ? 1 : 0
            var rows = IndexSet()
            for (index, entry) in entries.enumerated() where entry.isDirectory && previous[entry.id] != updated[entry.id] {
                rows.insert(index + offset)
            }
            guard !rows.isEmpty else { return }
            folderSizeReloads += 1
            lastFolderSizeReloadRows = rows
            tableView.reloadData(forRowIndexes: rows, columnIndexes: IndexSet(integer: column))
        }

        /// Scrolls to the first selected row and makes it the keyboard focus.
        func revealSelection(ifRequested request: UUID?) {
            guard let request, request != lastRevealSelectionRequest else { return }
            let isFirstUpdate = lastRevealSelectionRequest == nil
            lastRevealSelectionRequest = request
            guard !isFirstUpdate, let tableView, let row = tableView.selectedRowIndexes.first else { return }
            focusedEntryID = entry(forTableRow: row)?.id
            tableView.scrollRowToVisible(row)
        }

        func resetFocus(ifRequested request: UUID?) {
            guard let request, request != lastFocusResetRequest else { return }
            lastFocusResetRequest = request
            focusedEntryID = nil
        }

        /// Space commits a toggle; preview arrows and filtering never do.
        func toggleFocusedSelection() {
            guard let tableView else { return }
            let target = quickSearchPreviewID
                ?? focusedEntryID
                ?? entry(forTableRow: tableView.selectedRow)?.id
            guard let target, entries.contains(where: { $0.id == target }) else { return }
            focusedEntryID = target
            restoreAnchorAfterSpace = true
            var updated = selection
            if !updated.insert(target).inserted { updated.remove(target) }
            parentRowSelected = false
            onParentSelection(false)
            writeSelection(updated)
            applySelection()
            onActivate()
        }

        func restoreKeyboardAnchor() {
            guard restoreAnchorAfterSpace else { return }
            restoreAnchorAfterSpace = false
            guard let tableView, let focusedEntryID,
                  let index = entries.firstIndex(where: { $0.id == focusedEntryID }) else { return }
            let row = index + (showsParentRow ? 1 : 0)
            guard !tableView.selectedRowIndexes.contains(row) else { return }
            isApplyingSelection = true
            tableView.selectRowIndexes(IndexSet(integer: row), byExtendingSelection: true)
            isApplyingSelection = false
        }

        func selectAllEntries() {
            guard let tableView else { return }
            let rows = FileTableSelection.rowsForSelectingAllEntries(
                entryCount: entries.count,
                showsParentRow: showsParentRow
            )
            isApplyingSelection = true
            tableView.selectRowIndexes(rows, byExtendingSelection: false)
            isApplyingSelection = false
            writeSelection(Set(entries.map(\.id)))
            parentRowSelected = false
            onParentSelection(false)
            refreshRowAppearance()
            onActivate()
        }

        func applySelection(refreshAppearance: Bool = true) {
            guard let tableView else { return }
            let rows = IndexSet(entries.enumerated().compactMap { index, entry in
                selection.contains(entry.id) ? index + (showsParentRow ? 1 : 0) : nil
            })
            var rowsToSelect = rows
            if showsParentRow && parentRowSelected {
                rowsToSelect.insert(0)
            }
            if tableView.selectedRowIndexes != rowsToSelect {
                isApplyingSelection = true
                tableView.selectRowIndexes(rowsToSelect, byExtendingSelection: false)
                isApplyingSelection = false
            }
            if refreshAppearance {
                refreshRowAppearance()
            }
        }

        func refreshRowAppearance() {
            guard let tableView else { return }
            rowAppearanceRefreshCount += 1
            let columnAlignments = tableView.tableColumns.map {
                FileTableView.alignment(for: Column(rawValue: $0.identifier.rawValue) ?? .name)
            }
            tableView.enumerateAvailableRowViews { rowView, row in
                guard let rowView = rowView as? FlatTableRowView else { return }
                rowView.isActive = isActive
                rowView.colorScheme = colorScheme
                let selected = isVisiblySelected(row, in: tableView)
                rowView.hasFileSelection = selected
                rowView.isQuickSearchPreview = isQuickSearchPreview(row)
                rowView.needsDisplay = true

                for column in 0..<columnAlignments.count {
                    guard let cell = tableView.view(atColumn: column, row: row, makeIfNecessary: false) else {
                        continue
                    }
                    applyCellAppearance(
                        cell,
                        alignment: columnAlignments[column],
                        selected: selected,
                        isActive: isActive
                    )
                }
            }
        }

        func applyQuickSearchPreview(refreshAppearance: Bool = true) {
            guard let tableView, let quickSearchPreviewID,
                  let entryIndex = entries.firstIndex(where: { $0.id == quickSearchPreviewID }) else {
                if refreshAppearance { refreshRowAppearance() }
                return
            }
            let row = entryIndex + (showsParentRow ? 1 : 0)
            tableView.scrollRowToVisible(row)
            if refreshAppearance { refreshRowAppearance() }
        }

        func applyCellAppearance(
            _ view: NSView,
            alignment: NSTextAlignment,
            selected: Bool,
            isActive: Bool
        ) {
            if let textField = view as? NSTextField {
                let color: NSColor = selected && isActive ? .white : .labelColor
                textField.alignment = alignment
                textField.textColor = color
                let paragraphStyle = NSMutableParagraphStyle()
                paragraphStyle.alignment = alignment
                paragraphStyle.lineBreakMode = textField.lineBreakMode
                textField.attributedStringValue = NSAttributedString(
                    string: textField.stringValue,
                    attributes: [
                        .foregroundColor: color,
                        .paragraphStyle: paragraphStyle
                    ]
                )
                textField.needsDisplay = true
            }
            if let imageView = view as? SelectionAwareImageView {
                imageView.contentTintColor = selected && isActive
                    ? .white
                    : imageView.normalTint
            }
            for subview in view.subviews {
                applyCellAppearance(
                    subview,
                    alignment: alignment,
                    selected: selected,
                    isActive: isActive
                )
            }
        }

        static func makeLabelField() -> SelectionAwareTextField {
            let field = SelectionAwareTextField(frame: .zero)
            field.isBezeled = false
            field.isBordered = false
            field.drawsBackground = false
            field.isEditable = false
            field.isSelectable = false
            field.focusRingType = .none
            field.lineBreakMode = .byTruncatingTail
            field.maximumNumberOfLines = 1
            field.usesSingleLineMode = true
            field.textColor = .labelColor
            field.font = .systemFont(ofSize: 13)
            return field
        }

        private func metadataCell(
            in tableView: NSTableView,
            row: Int,
            text: String,
            alignment: NSTextAlignment = FileTableView.alignment(for: .kind),
            annotation: String? = nil
        ) -> NSTableCellView {
            let cell = (tableView.makeView(withIdentifier: Self.textCellIdentifier, owner: self) as? FileTextTableCellView)
                ?? FileTextTableCellView(identifier: Self.textCellIdentifier)
            cell.configure(text: text, alignment: alignment, annotation: annotation)
            applyCellAppearance(
                cell,
                alignment: alignment,
                selected: isVisiblySelected(row, in: tableView),
                isActive: isActive
            )
            return cell
        }

        /// A date column too narrow for the time shows the date alone, with the full date and
        /// time in its help tag and for VoiceOver (#238).
        private func dateCell(in tableView: NSTableView, row: Int, date: Date?, column: Column) -> NSTableCellView {
            let full = FileDateColumnStyle.full.text(for: date)
            guard dateOnlyColumns.contains(column), date != nil else {
                return metadataCell(in: tableView, row: row, text: full)
            }
            return metadataCell(in: tableView, row: row, text: FileDateColumnStyle.dateOnly.text(for: date),
                                annotation: full)
        }

        private static func needsFileIcon(for entry: FileEntry) -> Bool {
            entry.url.isFileURL
                && !entry.url.path.hasPrefix("/.__range_commander_archive_entries__/")
                && (entry.selectionSize == .unavailable || entry.url.pathExtension.lowercased() == "app")
        }

        private func parentNameCell(in tableView: NSTableView, row: Int) -> NSTableCellView {
            let cell = (tableView.makeView(withIdentifier: Self.parentNameCellIdentifier, owner: self) as? FileNameTableCellView)
                ?? FileNameTableCellView(identifier: Self.parentNameCellIdentifier)
            let image = iconCache.typeIcon(isDirectory: true, pathExtension: "")
            cell.configure(name: "..", image: image, tags: [], iconPath: nil)
            applyCellAppearance(
                cell,
                alignment: FileTableView.alignment(for: .name),
                selected: isVisiblySelected(row, in: tableView),
                isActive: isActive
            )
            return cell
        }

        private func nameCell(in tableView: NSTableView, row: Int, for entry: FileEntry) -> NSTableCellView {
            let cell = (tableView.makeView(withIdentifier: Self.nameCellIdentifier, owner: self) as? FileNameTableCellView)
                ?? FileNameTableCellView(identifier: Self.nameCellIdentifier)
            requestFinderTags(for: entry)
            let tags = finderTags[entry.id] ?? []
            let usesFileIcon = Self.needsFileIcon(for: entry)
            let targetPath = usesFileIcon ? entry.url.path : nil
            let cachedIcon = targetPath.flatMap { iconCache.cachedFileIcon(forPath: $0) }
            let image = cachedIcon ?? iconCache.typeIcon(isDirectory: entry.isDirectory, pathExtension: entry.url.pathExtension)
            cell.configure(name: entry.name, image: image, tags: tags, iconPath: targetPath)
            applyCellAppearance(
                cell,
                alignment: FileTableView.alignment(for: .name),
                selected: isVisiblySelected(row, in: tableView),
                isActive: isActive
            )
            if let targetPath, cachedIcon == nil {
                iconCache.loadFileIcon(forPath: targetPath) { [weak self, weak cell] loadedImage in
                    if let cell, cell.representedIconPath == targetPath {
                        cell.iconView.image = loadedImage
                        return
                    }
                    self?.updateVisibleCellIcon(forPath: targetPath, image: loadedImage)
                }
            }
            return cell
        }

        private func updateVisibleCellIcon(forPath path: String, image: NSImage) {
            guard let tableView,
                  let nameColumnIndex = tableView.tableColumns.firstIndex(where: { $0.identifier.rawValue == Column.name.rawValue }) else {
                return
            }
            tableView.enumerateAvailableRowViews { _, row in
                guard let cell = tableView.view(atColumn: nameColumnIndex, row: row, makeIfNecessary: false) as? FileNameTableCellView,
                      cell.representedIconPath == path else { return }
                cell.iconView.image = image
            }
        }

        private func entry(forTableRow row: Int) -> FileEntry? {
            let entryIndex = row - (showsParentRow ? 1 : 0)
            guard entries.indices.contains(entryIndex) else { return nil }
            return entries[entryIndex]
        }

        private func isRowSelected(_ row: Int) -> Bool {
            if showsParentRow && row == 0 { return parentRowSelected }
            guard let entry = entry(forTableRow: row) else { return false }
            return selection.contains(entry.id)
        }

        private func isVisiblySelected(_ row: Int, in tableView: NSTableView) -> Bool {
            tableView.selectedRowIndexes.contains(row) && isRowSelected(row)
        }

        private func isQuickSearchPreview(_ row: Int) -> Bool {
            guard let quickSearchPreviewID else { return false }
            return entry(forTableRow: row)?.id == quickSearchPreviewID
        }
    }
}
