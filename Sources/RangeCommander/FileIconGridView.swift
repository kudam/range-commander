import AppKit
import SwiftUI
import UniformTypeIdentifiers

/// A second presentation of the same panel configuration, selection and commands.
/// The table coordinator remains the single drag/drop planner and submit bridge.
struct FileIconGridView: NSViewRepresentable {
    let configuration: FileTableView

    func makeCoordinator() -> Coordinator { Coordinator(configuration) }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.autohidesScrollers = true
        let collection = CollectionView()
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 112, height: 126)
        layout.minimumInteritemSpacing = 8
        layout.minimumLineSpacing = 8
        layout.sectionInset = NSEdgeInsets(top: 8, left: 8, bottom: 8, right: 8)
        collection.collectionViewLayout = layout
        collection.isSelectable = true
        collection.allowsMultipleSelection = true
        collection.register(IconItem.self, forItemWithIdentifier: IconItem.identifier)
        collection.dataSource = context.coordinator
        collection.delegate = context.coordinator
        collection.registerForDraggedTypes([InternalFileDragRegistry.pasteboardType, .fileURL]
            + NSFilePromiseReceiver.readableDraggedTypes.map(NSPasteboard.PasteboardType.init(rawValue:)))
        collection.setDraggingSourceOperationMask([.copy, .move], forLocal: true)
        collection.setDraggingSourceOperationMask(.copy, forLocal: false)
        collection.owner = context.coordinator
        scroll.documentView = collection
        context.coordinator.collection = collection
        context.coordinator.update(configuration)
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        context.coordinator.update(configuration)
    }

    static func dismantleNSView(_ scroll: NSScrollView, coordinator: Coordinator) {
        coordinator.bridge.endDragging()
        coordinator.bridge.cancelFinderTagReads()
        coordinator.collection?.visibleItems().forEach { ($0 as? IconItem)?.cancelThumbnail() }
    }

    final class CollectionView: NSCollectionView, WindowAwaitingList {
        weak var owner: Coordinator?
        var onNextWindow: (() -> Void)?
        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            runOnNextWindow()
        }
        override var acceptsFirstResponder: Bool { true }
        @objc func copy(_ sender: Any?) { owner?.configuration.onCopy?() }
        @objc func paste(_ sender: Any?) { owner?.configuration.onPaste?() }
        override func selectAll(_ sender: Any?) { owner?.selectAllEntries() }
        override func draggingExited(_ sender: (any NSDraggingInfo)?) {
            super.draggingExited(sender)
            owner?.bridge.dragExited()
        }

        override func mouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            owner?.configuration.onActivate()
            let hit = indexPathForItem(at: convert(event.locationInWindow, from: nil))
            if hit == nil { owner?.clearSelection() }
            super.mouseDown(with: event)
            if event.clickCount == 2, let hit { owner?.open(hit.item) }
            if let hit { owner?.focus(hit.item) }
        }

        override func rightMouseDown(with event: NSEvent) {
            window?.makeFirstResponder(self)
            if let hit = indexPathForItem(at: convert(event.locationInWindow, from: nil)) {
                if !selectionIndexPaths.contains(hit) {
                    selectionIndexPaths = [hit]
                    owner?.publishSelection()
                }
                owner?.focus(hit.item)
            } else { owner?.clearSelection() }
            owner?.configuration.onActivate()
            super.rightMouseDown(with: event)
        }

        override func keyDown(with event: NSEvent) {
            let modifiers = event.modifierFlags.intersection([.command, .control, .option, .shift])
            if event.keyCode == 49, modifiers.intersection([.command, .control, .option]).isEmpty {
                owner?.toggleFocusedSelection()
                return
            }
            if [123, 124, 125, 126, 115, 119, 116, 121].contains(event.keyCode),
               modifiers.intersection([.command, .control, .option]).isEmpty {
                owner?.navigate(keyCode: event.keyCode, extending: modifiers.contains(.shift))
                return
            }
            if (event.keyCode == 36 || event.keyCode == 76),
               modifiers.intersection([.command, .control, .option, .shift]).isEmpty {
                owner?.openFocusedOrSelected()
                return
            }
            super.keyDown(with: event)
        }
    }

    @MainActor
    final class Coordinator: NSObject, NSCollectionViewDataSource, NSCollectionViewDelegate {
        var configuration: FileTableView
        let bridge: FileTableView.Coordinator
        weak var collection: CollectionView?
        var focusedIndex: Int? {
            didSet {
                guard oldValue != focusedIndex else { return }
                refreshVisibleItems()
            }
        }
        private var rangeAnchor: Int?
        private var applyingSelection = false
        private var lastFocusRequest: TableFocusRequest?
        private var lastResetRequest: UUID?
        private var lastPreview: String?
        private var lastReveal: UUID?

        init(_ configuration: FileTableView) {
            self.configuration = configuration
            bridge = configuration.makeCoordinator()
            super.init()
            bridge.onFinderTagsLoaded = { [weak self] in self?.refreshVisibleItems() }
        }

        private var count: Int { configuration.entries.count + offset }
        private var offset: Int { configuration.showsParentRow ? 1 : 0 }
        func entry(at index: Int) -> FileEntry? {
            let position = index - offset
            return configuration.entries.indices.contains(position) ? configuration.entries[position] : nil
        }

        private func refreshVisibleItems() {
            guard let collection else { return }
            for item in collection.visibleItems() {
                guard let item = item as? IconItem, let path = collection.indexPath(for: item) else { continue }
                configure(item, at: path.item)
            }
        }

        func update(_ value: FileTableView) {
            guard let collection else { return }
            let previousWasParent = offset == 1 && focusedIndex == 0
            let previousFocus = focusedIndex.flatMap { entry(at: $0)?.id }
            let reload = configuration.entries != value.entries || configuration.showsParentRow != value.showsParentRow
                || configuration.dropEndpoint?.tabID != value.dropEndpoint?.tabID
            let focusChanged = lastFocusRequest != value.tableFocusRequest
            let firstUpdate = lastFocusRequest == nil
            if lastResetRequest != value.focusResetRequest {
                focusedIndex = nil
                rangeAnchor = nil
                lastResetRequest = value.focusResetRequest
            }
            if reload, focusedIndex != nil {
                if previousWasParent {
                    focusedIndex = value.showsParentRow ? 0 : nil
                } else if let previousFocus {
                    focusedIndex = value.entries.firstIndex(where: { $0.id == previousFocus })
                        .map { $0 + (value.showsParentRow ? 1 : 0) }
                } else {
                    focusedIndex = nil
                }
                rangeAnchor = nil
            }
            configuration = value
            bridge.entries = value.entries
            bridge.showsParentRow = value.showsParentRow
            bridge.exportCapability = value.exportCapability
            bridge.dropEndpoint = value.dropEndpoint
            bridge.acceptsDrops = value.acceptsDrops
            bridge.onActivate = value.onActivate
            bridge.onInternalDrop = value.onInternalDrop
            bridge.onExternalDrop = value.onExternalDrop
            bridge.onExternalDropRejected = value.onExternalDropRejected
            _ = bridge.setFinderTagRevision(value.finderTagRevision)
            applyingSelection = true
            if reload || firstUpdate { collection.reloadData() }
            collection.selectionIndexPaths = Set((0..<count).filter {
                if let entry = entry(at: $0) { return value.selection.contains(entry.id) }
                return value.parentRowSelected
            }.map { IndexPath(item: $0, section: 0) })
            applyingSelection = false
            if focusedIndex == nil { focusedIndex = collection.selectionIndexPaths.map(\.item).min() }
            if lastPreview != value.quickSearchPreviewID {
                lastPreview = value.quickSearchPreviewID
                if let preview = value.quickSearchPreviewID,
                   let index = value.entries.firstIndex(where: { $0.id == preview }) {
                    focusedIndex = index + offset
                    collection.scrollToItems(at: [IndexPath(item: index + offset, section: 0)], scrollPosition: .nearestVerticalEdge)
                }
            }
            if lastReveal != value.revealSelectionRequest {
                // The first update only records the request; a new grid starts at the top.
                if lastReveal != nil, let first = collection.selectionIndexPaths.min() {
                    focusedIndex = first.item
                    collection.scrollToItems(at: [first], scrollPosition: .nearestVerticalEdge)
                }
                lastReveal = value.revealSelectionRequest
            }
            if let label = value.panelAccessibilityLabel, collection.accessibilityLabel() != label {
                collection.setAccessibilityLabel(label)
            }
            collection.backgroundColors = [value.colorScheme == .dark
                ? NSColor(srgbRed: 0.11, green: 0.12, blue: 0.13, alpha: 1) : .textBackgroundColor]
            refreshVisibleItems()
            lastFocusRequest = value.tableFocusRequest
            if value.isActive && (focusChanged || firstUpdate) {
                value.tableFocusRequest?.scheduleFocus(on: collection)
            }
        }

        func collectionView(_ collectionView: NSCollectionView, numberOfItemsInSection section: Int) -> Int { count }
        func collectionView(_ collectionView: NSCollectionView, itemForRepresentedObjectAt indexPath: IndexPath) -> NSCollectionViewItem {
            let item = collectionView.makeItem(withIdentifier: IconItem.identifier, for: indexPath) as! IconItem
            configure(item, at: indexPath.item)
            return item
        }
        private func configure(_ item: IconItem, at index: Int) {
            let entry = entry(at: index)
            let tags = entry.map { bridge.finderTags(for: $0) } ?? []
            item.configure(entry: entry, active: configuration.isActive,
                           preview: index == focusedIndex,
                           scale: collection?.window?.backingScaleFactor ?? 2,
                           tags: tags)
        }
        func collectionView(_ collectionView: NSCollectionView, willDisplay item: NSCollectionViewItem,
                            forRepresentedObjectAt indexPath: IndexPath) {
            if let item = item as? IconItem { configure(item, at: indexPath.item) }
        }
        func collectionView(_ collectionView: NSCollectionView, didEndDisplaying item: NSCollectionViewItem,
                            forRepresentedObjectAt indexPath: IndexPath) {
            (item as? IconItem)?.cancelThumbnail()
        }
        func collectionView(_ collectionView: NSCollectionView, didSelectItemsAt indexPaths: Set<IndexPath>) { publishSelection() }
        func collectionView(_ collectionView: NSCollectionView, didDeselectItemsAt indexPaths: Set<IndexPath>) { publishSelection() }

        func publishSelection() {
            guard !applyingSelection, let collection else { return }
            configuration.selection = Set(collection.selectionIndexPaths.compactMap { entry(at: $0.item)?.id })
            configuration.onParentSelection(offset == 1 && collection.selectionIndexPaths.contains(IndexPath(item: 0, section: 0)))
            focusedIndex = collection.selectionIndexPaths.map(\.item).min()
            configuration.onFocusChange(focusedIndex.flatMap { entry(at: $0)?.id })
            configuration.onActivate()
        }
        func focus(_ index: Int) {
            focusedIndex = index
            rangeAnchor = nil
            configuration.onFocusChange(entry(at: index)?.id)
        }
        func clearSelection() {
            collection?.selectionIndexPaths = []
            focusedIndex = nil
            rangeAnchor = nil
            publishSelection()
        }
        func selectAllEntries() {
            collection?.selectionIndexPaths = Set((offset..<count).map { IndexPath(item: $0, section: 0) })
            publishSelection()
        }
        func open(_ index: Int) {
            if let entry = entry(at: index) {
                configuration.onActivate()
                configuration.onOpen(entry)
            } else if offset == 1 && index == 0 {
                configuration.selection = []
                configuration.onParentSelection(false)
                applyingSelection = true
                collection?.selectionIndexPaths = []
                applyingSelection = false
                configuration.onActivate()
                configuration.onGoParent()
            }
        }
        func openFocusedOrSelected() {
            let candidate: Int?
            if let focusedIndex, (0..<count).contains(focusedIndex) {
                candidate = focusedIndex
            } else if let selectedIndex = collection?.selectionIndexPaths.map(\.item).min(),
                      (0..<count).contains(selectedIndex) {
                candidate = selectedIndex
            } else if offset == 1 && configuration.parentRowSelected {
                candidate = 0
            } else {
                candidate = nil
            }
            if let candidate { open(candidate) }
        }
        func toggleFocusedSelection() {
            let previewIndex = configuration.quickSearchPreviewID.flatMap { previewID in
                configuration.entries.firstIndex(where: { $0.id == previewID }).map { $0 + offset }
            }
            let targetIndex = previewIndex ?? focusedIndex ?? collection?.selectionIndexPaths.map(\.item).min()
            guard let index = targetIndex, let entry = entry(at: index) else { return }
            focusedIndex = index
            rangeAnchor = nil
            var selection = configuration.selection
            if !selection.insert(entry.id).inserted { selection.remove(entry.id) }
            configuration.selection = selection
            configuration.onParentSelection(false)
            applyingSelection = true
            collection?.selectionIndexPaths = Set((0..<count).compactMap { itemIndex in
                guard let itemEntry = self.entry(at: itemIndex), selection.contains(itemEntry.id) else { return nil }
                return IndexPath(item: itemIndex, section: 0)
            })
            applyingSelection = false
            configuration.onFocusChange(entry.id)
            configuration.onActivate()
        }
        func navigate(keyCode: UInt16, extending: Bool) {
            guard count > 0, let collection else { return }
            let columns = max(1, Int(min(CGFloat(count), max(1, (collection.bounds.width - 8) / 120))))
            let viewportHeight = collection.enclosingScrollView?.contentSize.height ?? collection.bounds.height
            let page = max(columns, Int(min(CGFloat(count), max(0, viewportHeight / 134))) * columns)
            let current = focusedIndex ?? (keyCode == 123 || keyCode == 126 ? count : -1)
            let next: Int
            switch keyCode {
            case 123: next = current - 1
            case 124: next = current + 1
            case 125: next = current < 0 ? 0 : current + columns
            case 126: next = current - columns
            case 115: next = 0
            case 119: next = count - 1
            case 116: next = current - page
            default: next = current + page
            }
            let index = min(max(next, 0), count - 1)
            let paths: Set<IndexPath>
            if extending {
                let anchor = rangeAnchor ?? min(max(current, 0), count - 1)
                rangeAnchor = anchor
                paths = Set((min(anchor, index)...max(anchor, index)).map { IndexPath(item: $0, section: 0) })
            } else {
                rangeAnchor = nil
                paths = [IndexPath(item: index, section: 0)]
            }
            collection.selectionIndexPaths = paths
            publishSelection()
            focusedIndex = index
            configuration.onFocusChange(entry(at: index)?.id)
            collection.scrollToItems(at: [IndexPath(item: index, section: 0)], scrollPosition: .nearestVerticalEdge)
        }

        func collectionView(_ collectionView: NSCollectionView, pasteboardWriterForItemAt indexPath: IndexPath) -> NSPasteboardWriting? {
            bridge.pasteboardWriter(forRow: indexPath.item)
        }
        func collectionView(_ collectionView: NSCollectionView, draggingSession session: NSDraggingSession,
                            endedAt screenPoint: NSPoint, dragOperation operation: NSDragOperation) { bridge.endDragging() }
        func collectionView(_ collectionView: NSCollectionView, validateDrop draggingInfo: NSDraggingInfo,
                            proposedIndexPath: AutoreleasingUnsafeMutablePointer<NSIndexPath>,
                            dropOperation: UnsafeMutablePointer<NSCollectionView.DropOperation>) -> NSDragOperation {
            let hit = collectionView.indexPathForItem(at: collectionView.convert(draggingInfo.draggingLocation, from: nil))
            if let hit {
                proposedIndexPath.pointee = hit as NSIndexPath
                dropOperation.pointee = .on
            } else {
                proposedIndexPath.pointee = IndexPath(item: count, section: 0) as NSIndexPath
                dropOperation.pointee = .before
            }
            return bridge.validateDrop(draggingInfo, row: hit?.item ?? -1)
        }
        func collectionView(_ collectionView: NSCollectionView, acceptDrop draggingInfo: NSDraggingInfo,
                            indexPath: IndexPath, dropOperation: NSCollectionView.DropOperation) -> Bool {
            bridge.acceptDrop(draggingInfo, row: dropOperation == .on ? indexPath.item : -1)
        }
    }

    final class IconItem: NSCollectionViewItem {
        static let identifier = NSUserInterfaceItemIdentifier("FileIcon")
        private var thumbnailRequest: UUID?
        private var representedKey: FileThumbnailCache.Key?
        private var active = false
        private var preview = false
        private var tagStack: NSStackView?
        private var activeTagDots: [FinderTagDotView] = []
        private var pooledTagDots: [FinderTagDotView] = []
        private var appliedTags: [FinderTag] = []

        var displayedTagDots: [FinderTagDotView] { activeTagDots }

        override func loadView() {
            view = NSView(frame: NSRect(x: 0, y: 0, width: 112, height: 126))
            view.wantsLayer = true
            view.layer?.cornerRadius = 8
            let image = NSImageView()
            image.imageScaling = .scaleProportionallyUpOrDown
            image.translatesAutoresizingMaskIntoConstraints = false
            let tags = NSStackView()
            tags.orientation = .horizontal
            tags.alignment = .centerY
            tags.spacing = 3
            tags.translatesAutoresizingMaskIntoConstraints = false
            tags.isHidden = true
            let label = NSTextField(wrappingLabelWithString: "")
            label.alignment = .center
            label.font = .systemFont(ofSize: 12)
            label.maximumNumberOfLines = 2
            label.lineBreakMode = .byTruncatingMiddle
            label.translatesAutoresizingMaskIntoConstraints = false
            view.addSubview(image)
            view.addSubview(tags)
            view.addSubview(label)
            imageView = image
            tagStack = tags
            textField = label
            NSLayoutConstraint.activate([
                image.topAnchor.constraint(equalTo: view.topAnchor, constant: 5),
                image.centerXAnchor.constraint(equalTo: view.centerXAnchor),
                image.widthAnchor.constraint(equalToConstant: 80), image.heightAnchor.constraint(equalToConstant: 80),
                tags.trailingAnchor.constraint(equalTo: image.trailingAnchor, constant: -2),
                tags.bottomAnchor.constraint(equalTo: image.bottomAnchor, constant: -2),
                tags.leadingAnchor.constraint(greaterThanOrEqualTo: image.leadingAnchor, constant: 2),
                label.topAnchor.constraint(equalTo: image.bottomAnchor, constant: 4),
                label.leadingAnchor.constraint(equalTo: view.leadingAnchor, constant: 4),
                label.trailingAnchor.constraint(equalTo: view.trailingAnchor, constant: -4),
                label.bottomAnchor.constraint(lessThanOrEqualTo: view.bottomAnchor, constant: -3)
            ])
        }
        override var isSelected: Bool { didSet { updateAppearance() } }
        override func prepareForReuse() {
            cancelThumbnail()
            representedKey = nil
            applyTags([])
            super.prepareForReuse()
        }

        func configure(entry: FileEntry?, active: Bool, preview: Bool, scale: CGFloat, tags: [FinderTag] = []) {
            self.active = active
            self.preview = preview
            let title = entry?.name ?? ".."
            textField?.stringValue = title
            applyTags(tags)
            let description = tags.isEmpty ? title : title + " — " + tags.map(\.name).joined(separator: ", ")
            view.toolTip = description
            view.setAccessibilityLabel(description)
            updateAppearance()
            let key = entry.map { FileThumbnailCache.Key(entry: $0, scale: scale) }
            if let key, key == representedKey { return }
            // A reused parent tile has no key, but can still hold the previous
            // file's image. Always restore its generic folder icon.

            cancelThumbnail()
            representedKey = key
            let type = entry?.isDirectory != false ? UTType.folder : (UTType(filenameExtension: entry?.url.pathExtension ?? "") ?? .data)
            imageView?.image = NSWorkspace.shared.icon(for: type)
            guard let entry, !entry.isDirectory, !type.conforms(to: .text),
                  !type.conforms(to: .json), case .knownRegularFile = entry.selectionSize else { return }
            thumbnailRequest = FileThumbnailCache.shared.request(entry: entry, scale: scale) { [weak self] image in
                guard let self, self.representedKey == key else { return }
                if let image { self.imageView?.image = NSImage(cgImage: image, size: .zero) }
            }
        }
        private func applyTags(_ tags: [FinderTag]) {
            guard appliedTags != tags else { return }
            appliedTags = tags
            guard let tagStack else { return }
            let coloredTags = tags.compactMap { tag -> (FinderTag, FinderTagColor)? in
                guard let color = FinderTagColor(rawValue: tag.color) else { return nil }
                return (tag, color)
            }
            while activeTagDots.count > coloredTags.count {
                let dot = activeTagDots.removeLast()
                dot.clear()
                tagStack.removeArrangedSubview(dot)
                dot.removeFromSuperview()
                pooledTagDots.append(dot)
            }
            while activeTagDots.count < coloredTags.count {
                let dot = pooledTagDots.popLast() ?? FinderTagDotView()
                activeTagDots.append(dot)
                tagStack.addArrangedSubview(dot)
            }
            for (dot, (tag, color)) in zip(activeTagDots, coloredTags) {
                dot.configure(tag: tag, color: color)
            }
            tagStack.isHidden = coloredTags.isEmpty
        }
        func cancelThumbnail() {
            if let thumbnailRequest { FileThumbnailCache.shared.cancel(thumbnailRequest) }
            thumbnailRequest = nil
            representedKey = nil
        }
        private func updateAppearance() {
            view.layer?.backgroundColor = (isSelected
                ? (active ? NSColor.selectedContentBackgroundColor : NSColor.unemphasizedSelectedContentBackgroundColor)
                : NSColor.clear).cgColor
            textField?.textColor = isSelected && active ? .alternateSelectedControlTextColor : .labelColor
            view.layer?.borderWidth = preview ? 2 : 0
            view.layer?.borderColor = NSColor.keyboardFocusIndicatorColor.cgColor
        }
    }
}
