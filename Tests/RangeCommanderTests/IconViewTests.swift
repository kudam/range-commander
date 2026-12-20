import AppKit
import SwiftUI
import XCTest
@testable import RangeCommander

final class IconViewTests: XCTestCase {
    @MainActor
    func testModesBelongToTabsAndSurviveSessionRestoration() throws {
        let defaults = try isolatedTestDefaults().defaults
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let layout: [String: Any] = ["left": [savedTab(root)], "right": [savedTab(root)],
                                  "leftActiveIndex": 0, "rightActiveIndex": 0, "activePanel": "left"]
        defaults.set(try JSONSerialization.data(withJSONObject: layout), forKey: "RangeCommander.tabs.v1")
        let model = AppModel(userDefaults: defaults)
        let first = model.leftPanel
        XCTAssertEqual(first.viewMode, .list, "Old sessions without a presentation mode stay compatible")
        first.setViewMode(.icons)
        let selected = Set([root.appendingPathComponent("a.txt").path])
        first.selection = selected
        first.setViewMode(.list)
        XCTAssertEqual(first.selection, selected)
        first.setViewMode(.icons)
        model.createTab(in: .left)
        XCTAssertEqual(model.leftPanel.viewMode, .list)
        model.activateTab(first, in: .left)
        XCTAssertEqual(model.leftPanel.viewMode, .icons)
        XCTAssertEqual(model.rightPanel.viewMode, .list)
        let restored = AppModel.restoredTabs(defaults: defaults, home: root, showHiddenLocalFiles: false)
        XCTAssertEqual(restored.left.map(\.viewMode), [.icons, .list])
        XCTAssertEqual(restored.right.map(\.viewMode), [.list])
    }

    func testThumbnailPolicyUsesLongestKernelMountAndFailsClosedWithoutLocalEvidence() {
        let local = MountedVolume(url: URL(fileURLWithPath: "/", isDirectory: true), source: "disk", isLocal: true)
        let network = MountedVolume(url: URL(fileURLWithPath: "/test-network", isDirectory: true), source: "//test/share", isLocal: false)
        XCTAssertFalse(FileThumbnailCache.permitsThumbnail(at: URL(fileURLWithPath: "/test-network/photo.png"), mounts: [local, network]))
        XCTAssertTrue(FileThumbnailCache.permitsThumbnail(at: URL(fileURLWithPath: "/test-network-copy/photo.png"), mounts: [local, network]))
        XCTAssertFalse(FileThumbnailCache.permitsThumbnail(at: URL(fileURLWithPath: "/Volumes/unopened/photo.png"), mounts: [local]))
        XCTAssertFalse(FileThumbnailCache.permitsThumbnail(at: URL(fileURLWithPath: "/tmp/photo.png"), mounts: []))
        XCTAssertFalse(FileThumbnailCache.permitsThumbnail(at: URL(string: "sftp://example.invalid/photo.png")!, mounts: [local]))
    }

    @MainActor
    func testGridSelectionKeyboardSpaceParentAndFilteringUsePanelIDs() throws {
        _ = NSApplication.shared
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let entries = try DirectoryReader().read(root, showHidden: false)
        var selected = Set<String>()
        var parentSelected = false
        var opened: String?
        var configuration = makeConfiguration(entries, selection: Binding(get: { selected }, set: { selected = $0 }))
        configuration = makeConfiguration(entries, selection: configuration.$selection,
                                          onParent: { parentSelected = $0 }, onOpen: { opened = $0.id })
        let coordinator = FileIconGridView.Coordinator(configuration)
        let collection = FileIconGridView.CollectionView(frame: NSRect(x: 0, y: 0, width: 380, height: 400))
        coordinator.collection = collection
        collection.owner = coordinator
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 112, height: 126)
        collection.collectionViewLayout = layout
        collection.register(FileIconGridView.IconItem.self, forItemWithIdentifier: FileIconGridView.IconItem.identifier)
        collection.dataSource = coordinator
        coordinator.update(configuration)
        coordinator.navigate(keyCode: 124, extending: false)
        XCTAssertTrue(parentSelected)
        XCTAssertTrue(selected.isEmpty)
        coordinator.navigate(keyCode: 124, extending: false)
        XCTAssertEqual(selected, [entries[0].id])
        coordinator.toggleFocusedSelection()
        XCTAssertTrue(selected.isEmpty)
        coordinator.navigate(keyCode: 124, extending: false)
        XCTAssertEqual(selected, [entries[1].id], "Space keeps the keyboard anchor")
        coordinator.open(2)
        XCTAssertEqual(opened, entries[1].id)
        coordinator.navigate(keyCode: 123, extending: true)
        XCTAssertEqual(selected, Set(entries.map(\.id)))
        coordinator.navigate(keyCode: 124, extending: true)
        XCTAssertEqual(selected, [entries[1].id], "Reversing Shift+arrow contracts the range")
        coordinator.focus(1)
        coordinator.navigate(keyCode: 124, extending: true)
        XCTAssertEqual(selected, Set(entries.map(\.id)), "A mouse focus starts a fresh keyboard range")
        coordinator.selectAllEntries()
        XCTAssertEqual(selected, Set(entries.map(\.id)))
        XCTAssertFalse(parentSelected)
        XCTAssertTrue(LiveFilterKeyRouting.listHasFocus(firstResponder: collection))
        coordinator.clearSelection()
        XCTAssertTrue(selected.isEmpty)
        XCTAssertFalse(parentSelected)
    }

    @MainActor
    func testRecycledThumbnailCannotRemainOnParentTile() {
        _ = NSApplication.shared
        let item = FileIconGridView.IconItem()
        item.loadViewIfNeeded()
        let previousThumbnail = NSImage(size: NSSize(width: 30, height: 20))
        item.imageView?.image = previousThumbnail
        item.prepareForReuse()
        item.configure(entry: nil, active: true, preview: false, scale: 2)
        XCTAssertEqual(item.textField?.stringValue, "..")
        XCTAssertNotNil(item.imageView?.image)
        XCTAssertFalse(item.imageView?.image === previousThumbnail,
                       "Filtering and cell reuse must replace the previous thumbnail with the parent folder icon")
    }

    @MainActor
    func testGridDragExportsThroughExistingPlannerAndExcludesParent() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let entries = try DirectoryReader().read(root, showHidden: false)
        var configuration = makeConfiguration(entries, selection: .constant([]))
        configuration.dropEndpoint = FileTableDropEndpoint(panelID: .left, tabID: UUID(), directory: root, capability: .localFilesystem)
        let grid = FileIconGridView.Coordinator(configuration)
        XCTAssertNil(grid.bridge.pasteboardWriter(forRow: 0))
        let item = try XCTUnwrap(grid.bridge.pasteboardWriter(forRow: 1) as? NSPasteboardItem)
        XCTAssertEqual(item.string(forType: .fileURL), entries[0].url.absoluteString)
        let token = try XCTUnwrap(item.string(forType: InternalFileDragRegistry.pasteboardType).flatMap(UUID.init(uuidString:)))
        let source = try XCTUnwrap(InternalFileDragRegistry.source(for: token))
        XCTAssertEqual(source.tabID, configuration.dropEndpoint?.tabID)
        XCTAssertEqual(source.identity, try FileObjectIdentity.capture(at: entries[0].url))
        grid.bridge.endDragging()
        XCTAssertNil(InternalFileDragRegistry.source(for: token))
    }

    @MainActor
    func testRemoteModeKeepsRequestedPreferenceButUsesList() throws {
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let panel = PanelModel(directory: root, viewMode: .icons)
        let location = try RemoteLocation(scheme: .ftp, host: "thumbnail.example.invalid")
        panel.attachFTPReadOnly(service: FTPConnectionService(backend: UnavailableFTPTransportBackend()), location: location,
                                session: RemoteSession(location: location), initialEntries: [])
        XCTAssertEqual(panel.viewMode, .icons)
        XCTAssertFalse(panel.usesIconGrid)
    }

    @MainActor
    func testIconItemRendersFinderTagsAndClearsThemOnReuseForParent() throws {
        _ = NSApplication.shared
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let entry = try FileEntry(url: root.appendingPathComponent("a.txt"))
        let item = FileIconGridView.IconItem()
        item.loadViewIfNeeded()
        let tags = [
            FinderTag(name: "Red", color: FinderTagColor.red.rawValue),
            FinderTag(name: "Blue", color: FinderTagColor.blue.rawValue),
            FinderTag(name: "Uncoloured", color: 0)
        ]
        item.configure(entry: entry, active: true, preview: false, scale: 2, tags: tags)
        XCTAssertEqual(item.displayedTagDots.count, 2)
        XCTAssertEqual(item.displayedTagDots.map(\.toolTip), ["Red", "Blue"])
        XCTAssertEqual(item.view.toolTip, "a.txt — Red, Blue, Uncoloured")
        XCTAssertEqual(item.view.accessibilityLabel(), "a.txt — Red, Blue, Uncoloured")

        // Updating tags for the same entry (async tag load) must not be blocked by thumbnail key reuse.
        item.configure(entry: entry, active: true, preview: false, scale: 2, tags: [FinderTag(name: "Green", color: FinderTagColor.green.rawValue)])
        XCTAssertEqual(item.displayedTagDots.count, 1)
        XCTAssertEqual(item.displayedTagDots.first?.toolTip, "Green")
        XCTAssertEqual(item.view.toolTip, "a.txt — Green")

        item.prepareForReuse()
        item.configure(entry: nil, active: true, preview: false, scale: 2, tags: [])
        XCTAssertTrue(item.displayedTagDots.isEmpty)
        XCTAssertEqual(item.view.toolTip, "..")
        XCTAssertEqual(item.view.accessibilityLabel(), "..")
    }

    @MainActor
    func testIconGridLoadsFinderTagsOffMainAndRefreshesOnRevisionChange() async throws {
        _ = NSApplication.shared
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let entries = try DirectoryReader().read(root, showHidden: false)
        var configuration = makeConfiguration(entries, selection: .constant([]))
        configuration.finderTagRevision = UUID()
        let coordinator = FileIconGridView.Coordinator(configuration)
        let collection = FileIconGridView.CollectionView(frame: NSRect(x: 0, y: 0, width: 380, height: 400))
        coordinator.collection = collection
        collection.owner = coordinator
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 112, height: 126)
        collection.collectionViewLayout = layout
        collection.register(FileIconGridView.IconItem.self, forItemWithIdentifier: FileIconGridView.IconItem.identifier)
        collection.dataSource = coordinator

        let firstLoad = expectation(description: "finder tags loaded off main")
        let targetID = entries[0].id
        coordinator.bridge.finderTagReader = { url, _ in
            XCTAssertFalse(Thread.isMainThread)
            if url.path == targetID {
                return [FinderTag(name: "Red", color: FinderTagColor.red.rawValue)]
            }
            return []
        }
        var fulfilled = false
        coordinator.bridge.onFinderTagsLoaded = { [weak coordinator] in
            guard let coordinator else { return }
            if !fulfilled && !coordinator.bridge.finderTags(for: entries[0]).isEmpty {
                fulfilled = true
                firstLoad.fulfill()
            }
        }
        coordinator.update(configuration)
        _ = coordinator.collectionView(collection, itemForRepresentedObjectAt: IndexPath(item: 1, section: 0))
        await fulfillment(of: [firstLoad], timeout: 3)
        XCTAssertEqual(coordinator.bridge.finderTags(for: entries[0]), [FinderTag(name: "Red", color: FinderTagColor.red.rawValue)])

        let secondLoad = expectation(description: "finder tags reloaded on revision change")
        coordinator.bridge.finderTagReader = { url, _ in
            XCTAssertFalse(Thread.isMainThread)
            if url.path == targetID {
                return [FinderTag(name: "Purple", color: FinderTagColor.purple.rawValue)]
            }
            return []
        }
        var secondFulfilled = false
        coordinator.bridge.onFinderTagsLoaded = { [weak coordinator] in
            guard let coordinator else { return }
            if !secondFulfilled && coordinator.bridge.finderTags(for: entries[0]).first?.color == FinderTagColor.purple.rawValue {
                secondFulfilled = true
                secondLoad.fulfill()
            }
        }
        configuration.finderTagRevision = UUID()
        coordinator.update(configuration)
        _ = coordinator.collectionView(collection, itemForRepresentedObjectAt: IndexPath(item: 1, section: 0))
        await fulfillment(of: [secondLoad], timeout: 3)
        XCTAssertEqual(coordinator.bridge.finderTags(for: entries[0]), [FinderTag(name: "Purple", color: FinderTagColor.purple.rawValue)])
    }

    @MainActor
    func testIconGridSpaceAnchorAndEnterOnParent() throws {
        _ = NSApplication.shared
        let root = try fixture()
        defer { try? FileManager.default.removeItem(at: root) }
        let entries = try DirectoryReader().read(root, showHidden: false)
        var selected = Set<String>()
        var parentSelected = false
        var goParentCount = 0
        var opened: [String] = []
        let configuration = makeConfiguration(
            entries,
            selection: Binding(get: { selected }, set: { selected = $0 }),
            onParent: { parentSelected = $0 },
            onOpen: { opened.append($0.id) },
            onGoParent: { goParentCount += 1 }
        )
        let coordinator = FileIconGridView.Coordinator(configuration)
        let collection = FileIconGridView.CollectionView(frame: NSRect(x: 0, y: 0, width: 380, height: 400))
        coordinator.collection = collection
        collection.owner = coordinator
        let layout = NSCollectionViewFlowLayout()
        layout.itemSize = NSSize(width: 112, height: 126)
        collection.collectionViewLayout = layout
        collection.register(FileIconGridView.IconItem.self, forItemWithIdentifier: FileIconGridView.IconItem.identifier)
        collection.dataSource = coordinator
        coordinator.update(configuration)

        // Move to `..`, verify Space does not select it and Enter triggers onGoParent.
        coordinator.navigate(keyCode: 124, extending: false)
        XCTAssertEqual(coordinator.focusedIndex, 0)
        XCTAssertTrue(parentSelected)
        coordinator.toggleFocusedSelection()
        XCTAssertEqual(coordinator.focusedIndex, 0)
        XCTAssertTrue(selected.isEmpty)
        coordinator.openFocusedOrSelected()
        XCTAssertEqual(goParentCount, 1)
        XCTAssertFalse(parentSelected)
        XCTAssertTrue(opened.isEmpty)

        // Also support Enter when parentRowSelected is true even if focusedIndex is nil.
        coordinator.focusedIndex = nil
        coordinator.configuration = makeConfiguration(
            entries,
            selection: Binding(get: { selected }, set: { selected = $0 }),
            parentRowSelected: true,
            onParent: { parentSelected = $0 },
            onOpen: { opened.append($0.id) },
            onGoParent: { goParentCount += 1 }
        )
        coordinator.openFocusedOrSelected()
        XCTAssertEqual(goParentCount, 2)

        // Space toggles selection, syncs collection selection immediately, and resets Shift+Arrow range anchor.
        coordinator.update(configuration)
        coordinator.navigate(keyCode: 124, extending: false) // index 0 (..)
        coordinator.navigate(keyCode: 124, extending: false) // index 1 (a.txt)
        coordinator.navigate(keyCode: 124, extending: true)  // range 1...2 (a.txt, b.txt)
        XCTAssertEqual(selected, Set(entries.map(\.id)))
        coordinator.toggleFocusedSelection() // Space on index 2 (b.txt) -> deselects b.txt, keeps focus at 2
        XCTAssertEqual(coordinator.focusedIndex, 2)
        XCTAssertEqual(selected, [entries[0].id])
        XCTAssertEqual(collection.selectionIndexPaths, [IndexPath(item: 1, section: 0)])
        coordinator.navigate(keyCode: 123, extending: true) // Shift+Left anchors from 2 -> selects 1...2
        XCTAssertEqual(selected, Set(entries.map(\.id)))
        XCTAssertEqual(coordinator.focusedIndex, 1)
    }

    private func fixture() throws -> URL {
        let root = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent("RC-IconTests-\(UUID())", isDirectory: true)
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try Data("first".utf8).write(to: root.appendingPathComponent("a.txt"))
        try Data("second".utf8).write(to: root.appendingPathComponent("b.txt"))
        return root
    }

    private func savedTab(_ root: URL) -> [String: Any] {
        ["path": root.path, "sortKey": "name", "sortAscending": true, "backHistory": [], "forwardHistory": []]
    }

    @MainActor
    private func makeConfiguration(_ entries: [FileEntry], selection: Binding<Set<String>>,
                                   parentRowSelected: Bool = false,
                                   onParent: @escaping (Bool) -> Void = { _ in },
                                   onOpen: @escaping (FileEntry) -> Void = { _ in },
                                   onGoParent: @escaping () -> Void = {}) -> FileTableView {
        FileTableView(entries: entries, panelID: .left, selection: selection,
                      showsParentRow: true, parentRowSelected: parentRowSelected, quickSearchPreviewID: nil,
                      isActive: true, exportCapability: .localFilesystem, colorScheme: .light,
                      onActivate: {}, onGoParent: onGoParent, onParentSelection: onParent, onOpen: onOpen,
                      sortOrder: .nameAscending, onSort: { _, _ in })
    }
}
