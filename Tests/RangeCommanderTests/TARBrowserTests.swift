import Foundation
import Darwin
import LibArchiveBridge
import XCTest
import ZIPFoundation
@testable import RangeCommander

final class TARBrowserTests: XCTestCase {
    private var ownedFixtureDirectories: [URL] = []

    @MainActor
    func testNestedArchiveViewerPathsMatchSelectedMembers() async throws {
        let root = temporaryURL("viewer-path")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let tar = root.appendingPathComponent("sample.tar")
        try TarFixture.make([.file("first/inside.txt", data: Data("first".utf8)), .file("second/inside.txt", data: Data("second".utf8))]).write(to: tar)
        let zip = root.appendingPathComponent("sample.zip")
        let writer = try Archive(url: zip, accessMode: .create)
        for folder in ["first", "second"] {
            let bytes = Data(folder.utf8)
            try writer.addEntry(with: "\(folder)/inside.txt", type: .file, uncompressedSize: Int64(bytes.count)) { offset, count in
                bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + count))
            }
        }
        for archive in [zip, tar] {
            let defaults = try isolatedTestDefaults().defaults
            let model = AppModel(userDefaults: defaults)
            model.leftPanel.navigate(to: root)
            for _ in 0..<300 where model.leftPanel.isLoading { try await Task.sleep(for: .milliseconds(10)) }
            model.open(try FileEntry(url: archive))
            let browser = try XCTUnwrap(model.active.archiveBrowser)
            for _ in 0..<300 where browser.isLoading { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNil(browser.errorMessage)
            for folder in ["first", "second"] {
                browser.goToBreadcrumb([])
                browser.open(try XCTUnwrap(browser.items.first { $0.name == folder }))
                let item = try XCTUnwrap(browser.items.first { $0.name == "inside.txt" })
                model.active.archiveSelection = [item.path]
                model.previewSelection()
                XCTAssertEqual(model.viewers.last?.entry.url.path, archive.path + "/\(folder)/inside.txt")
                XCTAssertEqual(browser.viewerLoader(for: item)?.memberPath, "\(folder)/inside.txt")
            }
            model.active.leaveArchive()
        }
    }
    override func tearDown() {
        for directory in ownedFixtureDirectories { try? FileManager.default.removeItem(at: directory) }
        ownedFixtureDirectories.removeAll()
        super.tearDown()
    }

    @MainActor
    func testBreadcrumbEditorBindingRetainsDraftThroughNavigationAndShowsCommittedArchiveAddress() async throws {
        let archive = try write(entries: [.file("deep/readme.txt", data: Data())], name: "path-binding.tar")
        let parent = archive.deletingLastPathComponent().standardizedFileURL
        let destination = parent.appendingPathComponent("destination", isDirectory: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        let panel = PanelModel(directory: parent)
        try await waitForPanelArchiveNavigation(panel)
        let binding = FilePanelView.pathEditorBinding(for: panel)
        binding.wrappedValue = destination.path
        XCTAssertEqual(binding.wrappedValue, destination.path, "TextField must read back the edited value before Return")
        XCTAssertEqual(panel.currentNavigationAddress, .directory(parent), "Editing must not navigate before submit")
        panel.navigateFromPath() // The breadcrumb TextField's Return callback.
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.currentNavigationAddress, .directory(destination))
        XCTAssertEqual(binding.wrappedValue, destination.path)

        panel.enterArchive(at: archive)
        try await waitForPanelArchiveNavigation(panel)
        panel.navigateArchiveBreadcrumb(to: ["deep"])
        XCTAssertEqual(binding.wrappedValue, archive.path + "/deep")
        XCTAssertTrue(panel.archiveBreadcrumbs.contains { $0.address == .directory(parent) })
        panel.leaveArchive()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(binding.wrappedValue, parent.path)
        binding.wrappedValue = destination.path
        XCTAssertEqual(binding.wrappedValue, destination.path, "Leaving an archive must restore an editable local draft")
        panel.navigateFromPath()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.currentNavigationAddress, .directory(destination))
    }

    @MainActor
    func testApplicationArchiveOpenAndReturnParentUseUnifiedPanelNavigation() async throws {
        let archive = try write(entries: [.file("deep/readme.txt", data: Data("fixture".utf8))], name: "application-route.tar")
        let parent = archive.deletingLastPathComponent().standardizedFileURL
        let defaults = try isolatedTestDefaults().defaults
        let model = AppModel(userDefaults: defaults)
        let panel = model.active
        panel.navigate(to: parent)
        try await waitForPanelArchiveNavigation(panel)
        let entry = try XCTUnwrap(panel.entries.first { $0.url.path == archive.path })
        model.open(entry) // The same callback used by a local table double-click.
        try await waitForPanelArchiveNavigation(panel)
        let browser = try XCTUnwrap(panel.archiveBrowser)
        let folder = try XCTUnwrap(browser.items.first { $0.name == "deep" })
        panel.archiveSelection = [folder.path]
        model.openSelection() // Shared Return/Enter activation.
        XCTAssertEqual(panel.currentNavigationAddress, .archive(archive.standardizedFileURL, ["deep"]))
        XCTAssertTrue(panel.archiveBreadcrumbs.contains { $0.address == .directory(parent) })
        XCTAssertEqual(panel.archiveBreadcrumbs.suffix(2).map(\.title), [archive.lastPathComponent, "deep"])

        panel.goBack() // Toolbar callback.
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertTrue(panel.canGoBack, "Archive root must retain the containing-folder Back destination")
        panel.goBack()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.currentNavigationAddress, .directory(parent))
        panel.goForward()
        try await waitForPanelArchiveNavigation(panel)
        panel.goForward()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.currentNavigationAddress, .archive(archive.standardizedFileURL, ["deep"]))

        panel.setParentRowSelected(true)
        model.openSelection()
        XCTAssertEqual(panel.currentNavigationAddress, .archive(archive.standardizedFileURL, []))
        panel.setParentRowSelected(true)
        model.openSelection()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.currentNavigationAddress, .directory(parent))
        XCTAssertFalse(panel.isBrowsingArchive)

        let broken = parent.appendingPathComponent("broken.zip")
        try Data("not an archive".utf8).write(to: broken)
        panel.load()
        try await waitForPanelArchiveNavigation(panel)
        let brokenEntry = try XCTUnwrap(panel.entries.first { $0.url.path == broken.path })
        let before = panel.currentNavigationAddress
        let beforeBreadcrumbs = panel.archiveBreadcrumbs.map(\.address)
        let beforeDirections = [panel.canGoBack, panel.canGoForward]
        model.open(brokenEntry)
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.currentNavigationAddress, before)
        XCTAssertEqual(panel.pathText, before.path)
        XCTAssertEqual(panel.archiveBreadcrumbs.map(\.address), beforeBreadcrumbs)
        XCTAssertEqual([panel.canGoBack, panel.canGoForward], beforeDirections)
        XCTAssertFalse(panel.isBrowsingArchive)
        XCTAssertNotNil(panel.loadError)
    }

    @MainActor
    func testPanelArchiveHistoryCrossesLocalRootAndNestedAddressesInBothDirections() async throws {
        let archive = try write(entries: [.file("deep/inner/readme.txt", data: Data("fixture".utf8))], name: "history.tar")
        let parent = archive.deletingLastPathComponent().standardizedFileURL
        let originalBytes = try Data(contentsOf: archive)
        let panel = PanelModel(directory: parent)
        try await waitForPanelArchiveNavigation(panel)
        panel.enterArchive(at: archive)
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.currentNavigationAddress, .archive(archive.standardizedFileURL, []))
        XCTAssertTrue(panel.canGoBack)
        panel.navigateArchiveBreadcrumb(to: ["deep"])
        XCTAssertEqual(panel.currentNavigationAddress, .archive(archive.standardizedFileURL, ["deep"]))
        XCTAssertEqual(panel.archiveBreadcrumbs.suffix(2).map(\.title), ["history.tar", "deep"])
        XCTAssertTrue(panel.archiveBreadcrumbs.contains { $0.address == .directory(parent) })
        XCTAssertEqual(panel.archiveBreadcrumbs.last?.address.path, archive.path + "/deep")
        panel.goBack()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.currentNavigationAddress, .archive(archive.standardizedFileURL, []))
        panel.goBack()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.currentNavigationAddress, .directory(parent))
        XCTAssertFalse(panel.isBrowsingArchive)
        XCTAssertTrue(panel.canGoForward)
        panel.goForward()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.currentNavigationAddress, .archive(archive.standardizedFileURL, []))
        panel.goForward()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.currentNavigationAddress, .archive(archive.standardizedFileURL, ["deep"]))
        XCTAssertEqual(panel.pathText, archive.path + "/deep")
        XCTAssertEqual(try Data(contentsOf: archive), originalBytes)
        panel.leaveArchive()
        try await waitForPanelArchiveNavigation(panel)
    }

    @MainActor
    func testArchiveBreadcrumbBranchesAndParentNavigationUseRealAddressesWithoutDuplicates() async throws {
        let archive = try write(entries: [.file("deep/inner/readme.txt", data: Data())], name: "branches.tar")
        let parent = archive.deletingLastPathComponent().standardizedFileURL
        let panel = PanelModel(directory: parent)
        try await waitForPanelArchiveNavigation(panel)
        panel.enterArchive(at: archive)
        try await waitForPanelArchiveNavigation(panel)
        panel.navigateArchiveBreadcrumb(to: ["deep"])
        panel.navigateArchiveBreadcrumb(to: ["deep", "inner"])
        panel.goBack()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertTrue(panel.canGoForward)
        panel.navigateArchiveBreadcrumb(to: ["deep"])
        XCTAssertTrue(panel.canGoForward, "Clicking the current address must not fork history")
        panel.navigateArchiveBreadcrumb(to: [])
        XCTAssertFalse(panel.canGoForward)
        panel.goBack()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.currentNavigationAddress, .archive(archive.standardizedFileURL, ["deep"]))
        let retainedAddress = panel.currentNavigationAddress
        let retainedBreadcrumbs = panel.archiveBreadcrumbs.map(\.address)
        let retainedHistory = [panel.canGoBack, panel.canGoForward]
        panel.navigate(to: archive) // A local breadcrumb destination must be a folder.
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.currentNavigationAddress, retainedAddress)
        XCTAssertEqual(panel.archiveBreadcrumbs.map(\.address), retainedBreadcrumbs)
        XCTAssertEqual([panel.canGoBack, panel.canGoForward], retainedHistory)
        panel.goParent()
        XCTAssertEqual(panel.currentNavigationAddress, .archive(archive.standardizedFileURL, []))
        // #202: going up selects the folder just left, and leaving selects the archive.
        XCTAssertEqual(panel.archiveBrowser?.items.filter { panel.archiveSelection.contains($0.path) }.map(\.name), ["deep"])
        panel.goParent()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.currentNavigationAddress, .directory(parent))
        XCTAssertEqual(panel.selectedEntries.map(\.name), ["branches.tar"])
        panel.goBack()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.currentNavigationAddress, .archive(archive.standardizedFileURL, []))
        // A local ancestor breadcrumb is ordinary local navigation, not an
        // internal archive key and not a synthetic path under archive.tar.
        panel.navigate(to: parent.deletingLastPathComponent())
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.currentNavigationAddress, .directory(parent.deletingLastPathComponent()))
        XCTAssertFalse(panel.canGoForward)
        panel.goBack()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.currentNavigationAddress, .archive(archive.standardizedFileURL, []))
        panel.leaveArchive()
        try await waitForPanelArchiveNavigation(panel)
    }

    @MainActor
    func testOpeningNestedArchiveEntersInnerArchiveAndRespectsDepthLimit() async throws {
        let inner = try write(entries: [.file("inside.txt", data: Data("nested".utf8))], name: "inner.tar")
        let innerBytes = try Data(contentsOf: inner)
        let outer = try write(entries: [.file("inner.tar", data: innerBytes)], name: "outer.tar")
        let tempRoot = outer.deletingLastPathComponent().appendingPathComponent("nested-tar-temp", isDirectory: true)
        let panel = PanelModel(directory: outer.deletingLastPathComponent())
        panel.nestedArchiveDirectory = tempRoot
        panel.maxArchiveDepth = 2
        try await waitForPanelArchiveNavigation(panel)
        panel.enterArchive(at: outer)
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertTrue(panel.isBrowsingArchive)

        let item = try XCTUnwrap(panel.archiveBrowser?.items.first { $0.name == "inner.tar" })
        panel.enterNestedArchive(item: item, temporaryRoot: tempRoot)
        for _ in 0..<300 {
            if !panel.isLoading && !panel.isExtractingNestedArchive && panel.archiveBrowser?.isLoading != true { break }
            try await Task.sleep(for: .milliseconds(10))
        }
        XCTAssertNil(panel.loadError)
        XCTAssertEqual(panel.pathText, outer.path + "/inner.tar")
        XCTAssertEqual(panel.archiveBrowser?.items.map(\.name), ["inside.txt"])

        // Leaving returns to outer.tar; enforcing a depth limit rejects opening inner.tar with the localized message.
        panel.goParent()
        XCTAssertEqual(panel.pathText, outer.path)
        panel.maxArchiveDepth = 1
        panel.enterNestedArchive(item: item, temporaryRoot: tempRoot)
        XCTAssertEqual(panel.loadError, L10n.string("archive.nested.depthLimit", Int64(1)))

        panel.leaveArchive()
        try await waitForPanelArchiveNavigation(panel)
    }

    @MainActor
    func testFailedArchiveEntryAndForwardRestoreAddressBreadcrumbsAndHistory() async throws {
        let archive = try write(entries: [.file("deep/readme.txt", data: Data())], name: "failure-history.tar")
        let original = try Data(contentsOf: archive)
        let parent = archive.deletingLastPathComponent().standardizedFileURL
        let panel = PanelModel(directory: parent)
        try await waitForPanelArchiveNavigation(panel)
        let selectedID = try XCTUnwrap(panel.entries.first { $0.url == archive.standardizedFileURL }?.id)
        panel.selection = [selectedID]
        panel.quickSearchQuery = "failure"
        let before = panel.currentNavigationAddress
        let beforeHistory = [panel.canGoBack, panel.canGoForward]
        let invalid = parent.appendingPathComponent("broken.zip")
        try Data("not an archive".utf8).write(to: invalid)
        panel.enterArchive(at: invalid)
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.currentNavigationAddress, before)
        XCTAssertEqual(panel.pathText, before.path)
        XCTAssertEqual([panel.canGoBack, panel.canGoForward], beforeHistory)
        XCTAssertEqual(panel.selection, [selectedID])
        XCTAssertEqual(panel.quickSearchQuery, "failure")
        XCTAssertTrue(panel.archiveBreadcrumbs.isEmpty)
        XCTAssertNotNil(panel.loadError)
        panel.enterArchive(at: archive)
        try await waitForPanelArchiveNavigation(panel)
        panel.goBack()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.currentNavigationAddress, .directory(parent))
        XCTAssertTrue(panel.canGoForward)
        try Data("corrupted after leaving".utf8).write(to: archive)
        panel.goForward()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.currentNavigationAddress, .directory(parent))
        XCTAssertTrue(panel.canGoForward, "A failed Forward must retain the same archive destination")
        XCTAssertNotNil(panel.loadError)
        try original.write(to: archive)
        panel.goForward()
        try await waitForPanelArchiveNavigation(panel)
        XCTAssertEqual(panel.currentNavigationAddress, .archive(archive.standardizedFileURL, []))
        panel.leaveArchive()
        try await waitForPanelArchiveNavigation(panel)
    }

    @MainActor
    func testArchiveAddressHistoryIsIndependentBetweenTabsAndFailedInternalNavigationKeepsBreadcrumbs() async throws {
        let archive = try write(entries: [.file("deep/inner/readme.txt", data: Data("fixture".utf8))], name: "per-tab.tar")
        let parent = archive.deletingLastPathComponent()
        let first = PanelModel(directory: parent)
        let second = PanelModel(directory: parent)
        try await waitForPanelArchiveNavigation(first)
        try await waitForPanelArchiveNavigation(second)
        first.enterArchive(at: archive)
        second.enterArchive(at: archive)
        try await waitForPanelArchiveNavigation(first)
        try await waitForPanelArchiveNavigation(second)
        first.navigateArchiveBreadcrumb(to: ["deep"])
        XCTAssertEqual(second.currentNavigationAddress, .archive(archive.standardizedFileURL, []))
        XCTAssertFalse(second.canGoForward)
        let before = first.currentNavigationAddress
        let crumbs = first.archiveBreadcrumbs.map(\.address)
        let flags = [first.canGoBack, first.canGoForward]
        try Data("changed source".utf8).write(to: archive)
        first.navigateArchiveBreadcrumb(to: ["deep", "inner"])
        XCTAssertEqual(first.currentNavigationAddress, before)
        XCTAssertEqual(first.pathText, before.path)
        XCTAssertEqual(first.archiveBreadcrumbs.map(\.address), crumbs)
        XCTAssertEqual([first.canGoBack, first.canGoForward], flags)
        XCTAssertNotNil(first.archiveBrowser?.errorMessage)
        XCTAssertEqual(second.currentNavigationAddress, .archive(archive.standardizedFileURL, []))
        first.leaveArchive()
        second.leaveArchive()
        try await waitForPanelArchiveNavigation(first)
        try await waitForPanelArchiveNavigation(second)
    }

    @MainActor
    private func waitForPanelArchiveNavigation(_ panel: PanelModel) async throws {
        for _ in 0..<300 {
            if !panel.isLoading && panel.archiveBrowser?.isLoading != true { return }
            try await Task.sleep(for: .milliseconds(10))
        }
        throw NSError(domain: "RangeCommanderArchiveNavigationTests", code: 1,
                      userInfo: [NSLocalizedDescriptionKey: "Panel archive navigation did not finish"])
    }

    func testArchivePanelRowsKeepStableSelectionAndShowMemberMetadata() {
        let zipFolder = ArchivePanelTableRow.archive(ArchiveItem(
            path: key("nested"), name: "nested", kind: .directory, size: 0
        ))
        let zipFile = ArchivePanelTableRow.archive(ArchiveItem(
            path: key("nested/readme.txt"), name: "readme.txt", kind: .file, size: 42
        ))
        XCTAssertEqual(zipFolder.entry.kind, L10n.string("file.directory"))
        XCTAssertEqual(zipFolder.entry.displaySize, "—")
        XCTAssertEqual(zipFile.entry.kind, L10n.string("file.plainText"))
        XCTAssertEqual(zipFile.entry.displaySize, ByteCountFormatter.string(fromByteCount: 42, countStyle: .file))
        XCTAssertEqual(zipFile.entry.displayModified, "—")
        XCTAssertTrue(zipFile.canPreview)

        let link = ArchivePanelTableRow.archive(ArchiveItem(path: "0a", name: "shortcut", kind: .link, size: 64), parentComponents: ["nested"])
        let special = ArchivePanelTableRow.archive(ArchiveItem(path: "0b", name: "pipe", kind: .special, size: 0))
        XCTAssertEqual(link.displayPath, "nested/shortcut")
        XCTAssertEqual(link.entry.kind, L10n.string("archive.entry.link"))
        XCTAssertEqual(link.entry.displaySize, "—")
        XCTAssertFalse(link.canPreview)
        XCTAssertEqual(special.entry.kind, L10n.string("archive.entry.special"))
        XCTAssertFalse(special.canPreview)

        let rows = [zipFolder, zipFile]
        let rowIDs = ArchivePanelTableRow.selectedRowIDs(paths: [zipFile.archivePath], rows: rows)
        XCTAssertEqual(rowIDs, [zipFile.id])
        XCTAssertEqual(ArchivePanelTableRow.selectedPaths(rowIDs: rowIDs, rows: rows), [zipFile.archivePath])
        XCTAssertNotEqual(zipFile.id, zipFile.archivePath)
    }

    /// #196: stored times of files and explicit folders, none for a folder that only paths imply.
    func testArchiveRowsCarryStoredTimesOfFilesAndExplicitFoldersOnly() throws {
        let tar = try write(entries: [
            .directory("explicit/", mtime: 1_500_000_000),
            .file("explicit/inner.txt", data: Data("i".utf8), mtime: 1_600_000_000),
            .file("implicit/inner.txt", data: Data("j".utf8), mtime: 1_650_000_000),
            .file("top.txt", data: Data("t".utf8), mtime: 1_700_000_000)
        ], name: "dated.tar")
        let index = try ArchiveIndex.open(tar)
        let rows = try index.items(in: "").map { ArchivePanelTableRow.archive($0) }
        let dates = Dictionary(uniqueKeysWithValues: rows.map { ($0.entry.name, $0.entry.modified) })
        XCTAssertEqual(dates["explicit"] ?? nil, Date(timeIntervalSince1970: 1_500_000_000))
        XCTAssertEqual(dates["top.txt"] ?? nil, Date(timeIntervalSince1970: 1_700_000_000))
        XCTAssertNotNil(dates["implicit"] as Date??)
        XCTAssertNil(dates["implicit"] ?? nil)
        let inner = try index.items(in: index.navigationKey(forArchivePath: "explicit"))
        XCTAssertEqual(inner.map(\.modified), [Date(timeIntervalSince1970: 1_600_000_000)])
    }

    func testArchivePanelRowsUseLocalSortOrdering() {
        let folder = ArchivePanelTableRow.archive(ArchiveItem(path: "01", name: "folder", kind: .directory, size: 0))
        let small = ArchivePanelTableRow.archive(ArchiveItem(path: "02", name: "small.bin", kind: .file, size: 2))
        let large = ArchivePanelTableRow.archive(ArchiveItem(path: "03", name: "large.bin", kind: .file, size: 10))
        let rows = [small, large, folder]
        let byID = Dictionary(uniqueKeysWithValues: rows.map { ($0.id, $0.displayPath) })
        let descending = FileEntrySorting.sorted(rows.map(\.entry), by: FileSortOrder(key: .size, ascending: false))
        XCTAssertEqual(descending.compactMap { byID[$0.id] }, ["folder", "large.bin", "small.bin"])
        let ascending = FileEntrySorting.sorted(rows.map(\.entry), by: FileSortOrder(key: .size, ascending: true))
        XCTAssertEqual(ascending.compactMap { byID[$0.id] }, ["folder", "small.bin", "large.bin"])
    }

    @MainActor
    func testArchivePanelOpensSelectionInNativeViewerAndKeepsFoldersForNavigation() async throws {
        let archive = try write(entries: [.file("folder/readme.txt", data: Data("panel viewer".utf8))], name: "panel-viewer.tar")
        let defaults = try isolatedTestDefaults().defaults
        let model = AppModel(userDefaults: defaults)
        let panel = model.active
        panel.cancelLoading()
        panel.enterArchive(at: archive)
        let browser = try XCTUnwrap(panel.archiveBrowser)
        for _ in 0..<200 where browser.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        let folder = try XCTUnwrap(browser.items.first)
        panel.archiveSelection = [folder.path]
        model.openSelection()
        XCTAssertNil(model.viewers.last)
        XCTAssertEqual(browser.currentPathComponents, ["folder"])
        let item = try XCTUnwrap(browser.items.first)
        panel.archiveSelection = [item.path]
        model.openSelection()
        let viewer = try XCTUnwrap(model.viewers.last)
        for _ in 0..<200 {
            if case .loading = viewer.state { try await Task.sleep(for: .milliseconds(10)) } else { break }
        }
        guard case .text(let text) = viewer.state else { return XCTFail("Expected native panel viewer") }
        XCTAssertEqual(text.value, "panel viewer")
        XCTAssertEqual(viewer.entry.name, "readme.txt")
        panel.leaveArchive()
        guard case .failed(let message) = viewer.state else { return XCTFail("Closing the source archive must invalidate its viewer") }
        XCTAssertEqual(message, L10n.string("viewer.error.archiveClosed"))
        model.closeViewer(id: viewer.id)
    }

    @MainActor
    func testParentNavigationLeavesArchiveAtItsRoot() async throws {
        let archive = try write(entries: [.file("first.txt", data: Data("first".utf8))], name: "parent-navigation.tar")
        let defaults = try isolatedTestDefaults().defaults
        let model = AppModel(userDefaults: defaults)
        let panel = model.active
        panel.cancelLoading()
        panel.enterArchive(at: archive)
        let browser = try XCTUnwrap(panel.archiveBrowser)
        for _ in 0..<200 where browser.isLoading { try await Task.sleep(for: .milliseconds(10)) }

        XCTAssertFalse(browser.canGoParent)
        panel.goParent()

        XCTAssertFalse(panel.isBrowsingArchive)
        panel.cancelLoading()
    }

    func testArchiveViewerStagesNestedRegularFileAndRejectsUnsafeEntries() async throws {
        let archive = try write(entries: [.file("deep/readme.txt", data: Data("viewer needle".utf8)),
            .link("link.txt", type: 50, target: "deep/readme.txt"), .special("pipe", type: 54)], name: "viewer.tar")
        let entry = try FileEntry(url: archive)
        let loader = ArchiveContentViewerLoader(archiveURL: archive, memberPath: "deep/readme.txt")
        let result = try await loader.load(entry)
        guard case .text(let text) = result else { return XCTFail("Expected native text viewer") }
        XCTAssertEqual(text.value, "viewer needle")
        for path in ["link.txt", "pipe"] {
            let state = try await ArchiveContentViewerLoader(archiveURL: archive, memberPath: path).load(entry)
            guard case .unsupported(let reason) = state else { return XCTFail("Expected unsupported entry") }
            XCTAssertFalse(reason.isEmpty)
        }
        for path in ["../escape.txt", "/absolute.txt"] {
            do {
                _ = try await ArchiveContentViewerLoader(archiveURL: archive, memberPath: path).load(entry)
                XCTFail("Unsafe member must fail")
            } catch { }
        }
        let unsafe = try write(entries: [.file("../escape.txt", data: Data("bad".utf8))], name: "unsafe-viewer.tar")
        do {
            _ = try await ArchiveContentViewerLoader(archiveURL: unsafe, memberPath: "escape.txt").load(FileEntry(url: unsafe))
            XCTFail("Unsafe archive must fail before staging")
        } catch { }
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.deletingLastPathComponent().appendingPathComponent("deep").path))
    }

    func testArchiveViewerZIPAndUnsupportedFormatAndChangedSource() async throws {
        let root = temporaryURL("viewer-zip")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let url = root.appendingPathComponent("sample.zip")
        let zip = try Archive(url: url, accessMode: .create)
        let bytes = Data("zip viewer".utf8)
        try zip.addEntry(with: "nested/sample.txt", type: .file, uncompressedSize: Int64(bytes.count)) { position, count in
            let start = Int(position)
            return bytes.subdata(in: start..<min(start + count, bytes.count))
        }
        let entry = try FileEntry(url: url)
        guard case .text(let text) = try await ArchiveContentViewerLoader(archiveURL: url, memberPath: "nested/sample.txt").load(entry) else {
            return XCTFail("Expected ZIP text viewer")
        }
        XCTAssertEqual(text.value, "zip viewer")
        guard case .unsupported(let reason) = try await ArchiveContentViewerLoader(archiveURL: root.appendingPathComponent("sample.unknown"), memberPath: "sample.txt").load(entry) else {
            return XCTFail("Expected format restriction")
        }
        XCTAssertFalse(reason.isEmpty)
        let identity = try ArchiveIndex.open(url).sourceIdentity
        try Data("replacement".utf8).write(to: url)
        do {
            _ = try await ArchiveContentViewerLoader(archiveURL: url, memberPath: "nested/sample.txt", expectedIdentity: identity).load(entry)
            XCTFail("Replaced source must fail")
        } catch { }
    }

    @MainActor
    func testSearchResultOpensZIPAndTARAtMatchingMember() async throws {
        let root = temporaryURL("search-open")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let zipURL = root.appendingPathComponent("member.zip")
        let zip = try Archive(url: zipURL, accessMode: .create)
        let bytes = Data("memberneedle".utf8)
        try zip.addEntry(with: "deep/folder/match.pom", type: .file, uncompressedSize: Int64(bytes.count), compressionMethod: .deflate) { position, size in
            let start = Int(position)
            guard start < bytes.count else { return Data() }
            return bytes.subdata(in: start..<min(start + size, bytes.count))
        }
        let tarURL = root.appendingPathComponent("member.tar")
        try TarFixture.make([.file("deep/folder/match.pom", data: bytes)]).write(to: tarURL)
        let defaults = try isolatedTestDefaults().defaults
        let model = AppModel(userDefaults: defaults)
        try await waitForPanelArchiveNavigation(model.active)

        for archiveURL in [zipURL, zipURL, tarURL] {
            model.active.archiveSelection = []
            let outcome = try SearchService().search(SearchRequest(root: root, query: "memberneedle", regex: false,
                includeFiles: true, includeDirectories: false, minimumSize: 0, caseSensitive: false, searchContents: true))
            let result = try XCTUnwrap(outcome.results.first(where: { $0.entry.url == archiveURL }))
            model.showSearchSheet = true
            model.openSearchResult(result)
            XCTAssertFalse(model.showSearchSheet)
            model.searchSheetDidDismiss()
            try await waitForPanelArchiveNavigation(model.active)
            let browser = try XCTUnwrap(model.active.archiveBrowser)
            for _ in 0..<200 where browser.isLoading { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertNil(browser.errorMessage)
            XCTAssertEqual(browser.currentPathComponents, ["deep", "folder"])
            let match = try XCTUnwrap(browser.items.first { $0.name == "match.pom" })
            XCTAssertEqual(browser.searchSelectionPath, match.path)
            XCTAssertEqual(model.active.archiveSelection, [match.path])
            XCTAssertEqual(model.active.currentNavigationAddress, .archive(archiveURL.standardizedFileURL, ["deep", "folder"]))
        }
        model.active.leaveArchive()
        try await waitForPanelArchiveNavigation(model.active)
    }

    func testAdvancedContentSearchFindsStreamingTARMemberWithoutExtracting() throws {
        let archive = try write(entries: [
            .file("src/module.pom", data: Data("<artifactId>TarNeedle</artifactId>".utf8))
        ], name: "search.tar")
        let outcome = try SearchService().search(SearchRequest(root: archive.deletingLastPathComponent(), query: "tarneedle",
            regex: false, includeFiles: true, includeDirectories: false, minimumSize: 0,
            caseSensitive: false, searchContents: true))
        XCTAssertEqual(outcome.results.map(\.archiveMemberPath), ["src/module.pom"])
        XCTAssertTrue(outcome.results.first?.displayPath.hasSuffix("!/src/module.pom") == true)
        XCTAssertEqual(outcome.results.first?.entry.url, archive)
        XCTAssertFalse(outcome.reachedWorkLimit)
        XCTAssertFalse(FileManager.default.fileExists(atPath: archive.deletingLastPathComponent().appendingPathComponent("src").path))
        let archiveSize = try archive.resourceValues(forKeys: [.fileSizeKey]).fileSize ?? 0
        let limited = try SearchService(limits: SearchLimits(maxContentFileBytes: Int.max,
            maxContentBytesPerSearch: Int64(archiveSize + 4), maxEntriesPerSearch: 100)).search(
                SearchRequest(root: archive.deletingLastPathComponent(), query: "tarneedle", regex: false,
                    includeFiles: true, includeDirectories: false, minimumSize: 0, caseSensitive: false, searchContents: true))
        XCTAssertTrue(limited.reachedWorkLimit)

        let gzipFixture = try XCTUnwrap(fixture(named: "tiny.tar.gz"))
        let gzipRoot = temporaryURL("gzip-search")
        try FileManager.default.createDirectory(at: gzipRoot, withIntermediateDirectories: true)
        let gzip = gzipRoot.appendingPathComponent("sample.tar.gz")
        try FileManager.default.copyItem(at: gzipFixture, to: gzip)
        let gzipOutcome = try SearchService().search(SearchRequest(root: gzipRoot, query: "alpha",
            regex: false, includeFiles: true, includeDirectories: false, minimumSize: 0,
            caseSensitive: true, searchContents: true))
        XCTAssertEqual(gzipOutcome.results.map(\.archiveMemberPath), ["first.txt"])
        XCTAssertTrue(gzipOutcome.results.first?.displayPath.hasSuffix("!/first.txt") == true)
    }

    func testContentSearchCancellationInterruptsLargeGzipArchiveScan() async throws {
        let root = temporaryURL("cancel-gzip")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let tar = root.appendingPathComponent("large.tar")
        let gzip = root.appendingPathComponent("large.tar.gz")
        try TarFixture.make([.file("large.bin", data: Data(repeating: 0x61, count: 32 * 1_024 * 1_024))]).write(to: tar)
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/usr/bin/gzip")
        process.arguments = ["-c", tar.path]
        let output = Pipe()
        process.standardOutput = output
        try process.run()
        let compressed = output.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()
        XCTAssertEqual(process.terminationStatus, 0)
        try compressed.write(to: gzip)
        try FileManager.default.removeItem(at: tar)

        let request = SearchRequest(root: root, query: "never-present", regex: false, includeFiles: true,
            includeDirectories: false, minimumSize: 0, caseSensitive: false, searchContents: true)
        let worker = Task.detached {
            try SearchService().search(request) { _, bytes in
                // Cancel after reading expanded archive data, not before the scan starts.
                if bytes > Int64(compressed.count) { withUnsafeCurrentTask { $0?.cancel() } }
            }
        }
        do {
            _ = try await worker.value
            XCTFail("Expected gzip archive scan cancellation")
        } catch {
            XCTAssertTrue(error is CancellationError)
        }
    }

    func testReadsPlainAndGzipFixturesThroughFDReader() throws {
        for name in ["tiny.tar", "tiny.tar.gz"] {
            let source = try XCTUnwrap(fixture(named: name))
            let url = temporaryURL(name)
            try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            try FileManager.default.copyItem(at: source, to: url)
            let index = try ArchiveIndex.open(url)
            XCTAssertEqual(try index.items(in: "").map(\.name), ["folder", "first.txt"])
            XCTAssertFalse(try index.items(in: key("folder")).isEmpty)
        }
    }

    @MainActor
    func testLibArchiveTarGzCreationCanBeIndexedAndCopiedByTARReader() async throws {
        let root = temporaryURL("libarchive-targz-roundtrip")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        let source = root.appendingPathComponent("payload.txt")
        let archive = root.appendingPathComponent("payload.tar.gz")
        let destination = root.appendingPathComponent("extracted", isDirectory: true)
        let contents = Data("libarchive TAR.GZ round trip".utf8)
        try contents.write(to: source)

        _ = try await SystemArchiveService().createArchive([source], format: .tarGz, destination: archive)
        let index = try ArchiveIndex.open(archive)
        let item = try XCTUnwrap(index.items(in: "").first { $0.name == "payload.txt" })
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: false)
        try await ArchiveSelectionTestSupport.extract([item], of: index, to: destination)

        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("payload.txt")), contents)
    }

    func testPAXAndGNULongNamesPreserveUnicodeSpacesApostrophesAndNewlines() throws {
        let name = "résumé l'été\nnotes.txt"
        let paxURL = try write(entries: [.pax(name), .file("placeholder", data: Data("pax".utf8))], name: "pax.tar")
        let pax = try ArchiveIndex.open(paxURL)
        let item = try XCTUnwrap(try pax.items(in: "").first)
        XCTAssertEqual(Array(item.name.utf8), Array(name.utf8))
        XCTAssertEqual(try pax.items(in: "").count, 1)

        let longName = String(repeating: "long-name-", count: 15) + "🌱.txt"
        let gnuURL = try write(entries: [.gnuLongName(longName), .file("placeholder", data: Data())], name: "gnu.tar")
        let gnu = try ArchiveIndex.open(gnuURL)
        XCTAssertEqual(Array(try XCTUnwrap(gnu.items(in: "").first).name.utf8), Array(longName.utf8))
    }

    func testUnicodeCanonicalSpellingsRemainDistinctEntries() throws {
        let composed = "é.txt"
        let decomposed = "e\u{301}.txt"
        let archive = try write(entries: [.pax(composed), .file("one", data: Data()), .pax(decomposed), .file("two", data: Data())], name: "unicode.tar")
        let items = try ArchiveIndex.open(archive).items(in: "")
        XCTAssertEqual(items.count, 2)
        XCTAssertEqual(Set(items.map(\.path)).count, 2)
        XCTAssertEqual(Set(items.map { Data($0.name.utf8) }).count, 2)
    }

    func testUstarPreservesUnicodeCanonicalBytes() throws {
        let names = ["é-ustar.txt", "e\u{301}-ustar.txt"]
        let ustar = try write(entries: names.map { .file($0, data: Data()) }, name: "ustar-unicode.tar")
        let ustarNames = try ArchiveIndex.open(ustar).items(in: "").map { Data($0.name.utf8) }
        XCTAssertEqual(Set(ustarNames), Set(names.map { Data($0.utf8) }))
    }

    func testLegacyV7TarPreservesUnicodeCanonicalBytes() throws {
        let names = ["é-v7.txt", "e\u{301}-v7.txt"]
        let archive = try write(entries: names.map { .legacyFile($0, data: Data()) }, name: "v7-unicode.tar")
        let items = try ArchiveIndex.open(archive).items(in: "")
        XCTAssertEqual(Set(items.map { Data($0.name.utf8) }), Set(names.map { Data($0.utf8) }))
    }

    func testGNULongNamesPreserveUnicodeCanonicalBytes() throws {
        let names = ["é-gnu.txt", "e\u{301}-gnu.txt"]
        for name in names {
            let archive = try write(entries: [.gnuLongName(name), .file("placeholder", data: Data())], name: "gnu-unicode.tar")
            let item = try XCTUnwrap(try ArchiveIndex.open(archive).items(in: "").first)
            XCTAssertEqual(Data(item.name.utf8), Data(name.utf8))
        }
    }

    func testPAXExplicitUTF8PreservesComposedAndDecomposedBytes() throws {
        for name in ["é-only.txt", "e\u{301}-only.txt"] {
            let archive = try write(entries: [
                .paxAttributes([
                    ("hdrcharset", Data("ISO-IR 10646 2000 UTF-8".utf8)),
                    ("path", Data(name.utf8))
                ]),
                .file("placeholder", data: Data())
            ], name: "explicit-utf8.tar")
            let item = try XCTUnwrap(try ArchiveIndex.open(archive).items(in: "").first)
            XCTAssertEqual(Data(item.name.utf8), Data(name.utf8))
        }
    }

    func testPAXBinaryPreservesUTF8CanonicalBytesUnderBrowserPolicy() throws {
        for name in ["é-binary.txt", "e\u{301}-binary.txt"] {
            let archive = try write(entries: [
                .paxAttributes([
                    ("hdrcharset", Data("BINARY".utf8)),
                    ("path", Data(name.utf8))
                ]),
                .file("placeholder", data: Data())
            ], name: "binary-utf8.tar")
            let item = try XCTUnwrap(try ArchiveIndex.open(archive).items(in: "").first)
            XCTAssertEqual(Data(item.name.utf8), Data(name.utf8))
        }

        let invalid = try write(entries: [
            .paxAttributes([("hdrcharset", Data("BINARY".utf8)), ("path", Data([0xC3, 0x28]))]),
            .file("placeholder", data: Data())
        ], name: "binary-invalid-utf8.tar")
        XCTAssertThrowsError(try ArchiveIndex.open(invalid))
    }

    func testGzipTruncationAndCorruptTrailerFailClosed() throws {
        let source = try XCTUnwrap(fixture(named: "tiny.tar.gz"))
        let gzip = try Data(contentsOf: source)
        XCTAssertGreaterThan(gzip.count, 16)
        let truncated = try writeData(gzip.dropLast(8), name: "truncated-gzip.tar.gz")
        XCTAssertThrowsError(try ArchiveIndex.open(truncated))

        var corruptTrailer = gzip
        corruptTrailer[corruptTrailer.count - 8] ^= 0x01 // gzip CRC32
        let corrupt = try writeData(corruptTrailer, name: "bad-gzip-crc.tar.gz")
        XCTAssertThrowsError(try ArchiveIndex.open(corrupt))

        var trailingGarbage = gzip
        trailingGarbage.append(Data("garbage".utf8))
        let garbage = try writeData(trailingGarbage, name: "trailing-garbage.tar.gz")
        XCTAssertThrowsError(try ArchiveIndex.open(garbage))
    }

    func testTarGzSinglePassDecompressionReadsCompressedBytesOnce() async throws {
        let root = temporaryURL("targz-single-pass")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("payload.bin")
        // Non-trivial pseudo-random payload (> 128 KiB) so compressed size spans multiple 64 KiB read chunks.
        var payloadBytes = [UInt8](repeating: 0, count: 160 * 1024)
        var rng: UInt64 = 0x1234_5678_9ABC_DEF0
        for index in payloadBytes.indices {
            rng = rng &* 6364136223846793005 &+ 1442695040888963407
            payloadBytes[index] = UInt8(truncatingIfNeeded: rng >> 33)
        }
        let payload = Data(payloadBytes)
        try payload.write(to: source)
        let archive = root.appendingPathComponent("payload.tar.gz")
        _ = try await SystemArchiveService().createArchive([source], format: .tarGz, destination: archive)

        let compressedSize = UInt64(try Data(contentsOf: archive).count)
        XCTAssertGreaterThan(compressedSize, 64 * 1024)

        let fd = Darwin.open(archive.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(fd, 0)
        defer { Darwin.close(fd) }
        let token = try XCTUnwrap(ArchiveScanCancellation())
        let reader = try XCTUnwrap(rc_tar_reader_open_fd(fd, 1, token.pointer))
        defer { rc_tar_reader_close(reader) }

        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var seenEntries = 0
        var totalPayloadBytes = 0
        while true {
            var path: UnsafePointer<CChar>?
            var type: Int32 = 0
            var size: Int64 = 0
            let status = rc_tar_reader_next_header(reader, &path, &type, &size, ArchiveIndex.maximumExpandedBytes)
            if status == 0 { break }
            XCTAssertEqual(status, 1)
            seenEntries += 1
            while true {
                let count = buffer.withUnsafeMutableBytes {
                    rc_tar_reader_read_data(reader, $0.baseAddress, $0.count, ArchiveIndex.maximumExpandedBytes)
                }
                if count == 0 { break }
                XCTAssertGreaterThan(count, 0)
                totalPayloadBytes += Int(count)
            }
        }
        XCTAssertEqual(seenEntries, 1)
        XCTAssertEqual(totalPayloadBytes, payload.count)
        XCTAssertEqual(rc_tar_reader_raw_bytes_read(reader), compressedSize,
                       "Single-pass gzip validation must read the compressed archive exactly once")
        XCTAssertEqual(rc_archive_reader_filter_name(reader).map(String.init(cString:)), "gzip")

        // Also verify ArchiveIndex reports filter = gzip on the single-pass reader.
        let index = try ArchiveIndex.open(archive)
        XCTAssertEqual(index.detectedFilter, "gzip")
        XCTAssertEqual(try index.items(in: "").map(\.name), ["payload.bin"])
    }

    @MainActor
    func testArchiveF3ViewerOpensArchiveOnceWithAndWithoutCachedIndex() async throws {
        let root = temporaryURL("viewer-single-read")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        let source = root.appendingPathComponent("readme.txt")
        let expected = "Single-pass F3 viewer archive content"
        try Data(expected.utf8).write(to: source)

        let tarGz = root.appendingPathComponent("sample.tar.gz")
        _ = try await SystemArchiveService().createArchive([source], format: .tarGz, destination: tarGz)
        let disguised = root.appendingPathComponent("sample.dat")
        try FileManager.default.copyItem(at: tarGz, to: disguised)

        final class Counter: @unchecked Sendable {
            private let lock = NSLock()
            private var value = 0
            func increment() { lock.lock(); value += 1; lock.unlock() }
            var count: Int { lock.lock(); defer { lock.unlock() }; return value }
            func reset() { lock.lock(); value = 0; lock.unlock() }
        }

        let counter = Counter()

        // 1. Standalone ArchiveContentViewerLoader on .tar.gz and non-browsable extension (.dat): 1 open each.
        for archive in [tarGz, disguised] {
            counter.reset()
            let loader = ArchiveContentViewerLoader(
                archiveURL: archive,
                memberPath: "readme.txt",
                onArchiveOpen: { counter.increment() }
            )
            let state = try await loader.load(FileEntry(url: archive))
            guard case .text(let text) = state else {
                return XCTFail("Expected text state for \(archive.lastPathComponent)")
            }
            XCTAssertEqual(text.value, expected)
            XCTAssertEqual(counter.count, 1, "Standalone F3 member load must open \(archive.lastPathComponent) once")
        }

        // 2. ArchiveBrowserModel.viewerLoader(for:) reuses cachedIndex: 1 open on F3, and detects changed source.
        let browser = ArchiveBrowserModel(archiveURL: tarGz)
        defer { browser.dismiss() }
        for _ in 0..<200 where browser.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(browser.errorMessage)
        let item = try XCTUnwrap(browser.items.first { $0.name == "readme.txt" })
        var browserLoader = try XCTUnwrap(browser.viewerLoader(for: item))
        XCTAssertNotNil(browserLoader.cachedIndex)
        counter.reset()
        browserLoader.onArchiveOpen = { counter.increment() }
        let cachedState = try await browserLoader.load(FileEntry(url: tarGz))
        guard case .text(let cachedText) = cachedState else {
            return XCTFail("Expected text state from cached-index viewer loader")
        }
        XCTAssertEqual(cachedText.value, expected)
        XCTAssertEqual(counter.count, 1, "Cached-index F3 member load must open archive once")

        // 3. ContentViewerLoader opening a disguised archive directly: 1 open (no canIndexAny + open double read).
        counter.reset()
        let listingState = try await ContentViewerLoader(onArchiveOpen: { counter.increment() }).load(FileEntry(url: disguised))
        guard case .archive(let listing) = listingState else {
            return XCTFail("Expected archive listing for disguised archive")
        }
        XCTAssertEqual(listing.entries, ["readme.txt"])
        XCTAssertEqual(counter.count, 1, "Direct F3 archive listing must open disguised archive once")

        // 4. Cached-index loader still rejects a modified archive before reading.
        try Data("tampered".utf8).write(to: tarGz, options: .atomic)
        do {
            _ = try await browserLoader.load(FileEntry(url: tarGz))
            XCTFail("Expected sourceChanged after archive modification")
        } catch {
            XCTAssertEqual(error as? ArchiveBrowserError, .sourceChanged)
        }
    }

    func testPAXRejectsInvalidUTF8AndEmbeddedNULNames() throws {
        for path in [Data([0xC3, 0x28]), Data([0x61, 0x00, 0x62])] {
            let archive = try write(entries: [
                .paxAttributes([("path", path)]),
                .file("placeholder", data: Data())
            ], name: "invalid-pax.tar")
            XCTAssertThrowsError(try ArchiveIndex.open(archive), "PAX path bytes: \(Array(path))")
        }

        let legacy = try write(entries: [.rawFile([0xC3, 0x28], data: Data())], name: "invalid-ustar-utf8.tar")
        XCTAssertThrowsError(try ArchiveIndex.open(legacy))
    }

    func testPAXRejectsAnEmptyPathInsteadOfFallingBackToHeaderName() throws {
        let archive = try write(entries: [
            .paxAttributes([("path", Data())]),
            .file("placeholder", data: Data())
        ], name: "empty-pax-path.tar")
        XCTAssertThrowsError(try ArchiveIndex.open(archive))
    }

    func testUnsafeDuplicateAndCollidingPathsRejectWholeIndex() throws {
        for path in ["../escape", "/absolute", "a/../b", "a//b", "a/./b"] {
            let archive = try write(entries: [.file(path, data: Data())], name: "unsafe.tar")
            XCTAssertThrowsError(try ArchiveIndex.open(archive), path)
        }
        let duplicate = try write(entries: [.file("same", data: Data()), .file("same", data: Data())], name: "duplicate.tar")
        XCTAssertThrowsError(try ArchiveIndex.open(duplicate)) { XCTAssertEqual($0 as? ArchiveBrowserError, .duplicateEntry("same")) }
        let collision = try write(entries: [.file("parent", data: Data()), .file("parent/child", data: Data())], name: "collision.tar")
        XCTAssertThrowsError(try ArchiveIndex.open(collision))
    }

    func testSymlinkHardlinkAndSpecialEntriesAreInertRows() throws {
        let archive = try write(entries: [
            .link("symbolic", type: 0x32, target: "../../outside"),
            .link("hard", type: 0x31, target: "symbolic"),
            .special("device", type: 0x33)
        ], name: "links.tar")
        let items = try ArchiveIndex.open(archive).items(in: "")
        XCTAssertEqual(Set(items.map(\.kind)), [.link, .special])
        XCTAssertTrue(items.allSatisfy { !$0.isDirectory })
    }

    @MainActor
    func testFolderExtractionRejectsTARLinksAndSpecialMembersBeforePublishing() async throws {
        for entry in [TarFixture.Entry.link("folder/link", type: 0x32, target: "../../outside"),
                      .link("folder/hard", type: 0x31, target: "folder/good.txt"),
                      .special("folder/pipe", type: 0x36)] {
            let archive = try write(entries: [.file("folder/good.txt", data: Data("good".utf8)), entry], name: "unsafe-\(UUID().uuidString).tar")
            let destination = temporaryURL("target")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            let browser = ArchiveBrowserModel(archiveURL: archive)
            defer { browser.dismiss() }
            for _ in 0..<300 where browser.isLoading { try await Task.sleep(for: .milliseconds(10)) }
            XCTAssertFalse(browser.isLoading)
            XCTAssertNil(browser.errorMessage)
            let folder = try XCTUnwrap(browser.items.first { $0.name == "folder" })
            XCTAssertThrowsError(try browser.extractionMembers(for: [folder]))
            browser.open(folder)
            let paths = ["folder"] + browser.items.map { "folder/" + $0.name }
            let plan = try ArchiveSelectionExtractionPlan(archive: archive, paths: paths, destination: destination)
            do {
                try await plan.execute(using: SafeFileOperations(history: OperationHistory()), progress: { _ in })
                XCTFail("Unsafe folder contents must be rejected in staging too")
            } catch {}
            XCTAssertTrue(try FileManager.default.contentsOfDirectory(atPath: destination.path).isEmpty)
        }
    }

    func testTruncationBadChecksumWrongFormatAndChangedSourceFailClosed() throws {
        let truncated = try writeData(TarFixture.truncatedPayload(), name: "truncated.tar")
        XCTAssertThrowsError(try ArchiveIndex.open(truncated))
        var badHeader = TarFixture.make([.file("note", data: Data("hello".utf8))])
        badHeader[0] = badHeader[0] == 0x61 ? 0x62 : 0x61
        let badChecksum = try writeData(badHeader, name: "bad-checksum.tar")
        XCTAssertThrowsError(try ArchiveIndex.open(badChecksum))
        let wrongFilter = try write(entries: [.file("note", data: Data())], name: "wrong.tar.gz")
        XCTAssertThrowsError(try ArchiveIndex.open(wrongFilter))

        let archive = try write(entries: [.file("note", data: Data())], name: "changed.tar")
        let index = try ArchiveIndex.open(archive)
        try Data("changed".utf8).write(to: archive, options: .atomic)
        XCTAssertThrowsError(try index.items(in: "")) { XCTAssertEqual($0 as? ArchiveBrowserError, .sourceChanged) }
    }

    func testDepthPathAndExpansionLimitsRejectWholeIndex() throws {
        let deep = (0...ArchiveIndex.maximumDepth).map { "d\($0)" }.joined(separator: "/") + "/file"
        XCTAssertThrowsError(try ArchiveIndex.open(write(entries: [.gnuLongName(deep), .file("placeholder", data: Data())], name: "deep.tar")))
        let long = String(repeating: "x", count: ArchiveIndex.maximumPathScalars + 1)
        XCTAssertThrowsError(try ArchiveIndex.open(write(entries: [.gnuLongName(long), .file("placeholder", data: Data())], name: "long.tar")))
        let expanded = try write(entries: [.paxAttributes([("size", Data(String(ArchiveIndex.maximumExpandedBytes + 1).utf8))]), .large("large", size: 0)], name: "expanded.tar")
        XCTAssertThrowsError(try ArchiveIndex.open(expanded)) { XCTAssertEqual($0 as? ArchiveBrowserError, .expandedDataLimit) }
        let oversized = temporaryURL("oversized.tar")
        try FileManager.default.createDirectory(at: oversized.deletingLastPathComponent(), withIntermediateDirectories: true)
        let exactLimit = temporaryURL("exact-limit.tar")
        try FileManager.default.createDirectory(at: exactLimit.deletingLastPathComponent(), withIntermediateDirectories: true)
        let exactFD = open(exactLimit.path, O_CREAT | O_WRONLY, 0o600)
        XCTAssertGreaterThanOrEqual(exactFD, 0)
        XCTAssertEqual(ftruncate(exactFD, off_t(ArchiveIndex.maximumArchiveBytes)), 0)
        close(exactFD)
        XCTAssertTrue(ArchiveIndex.canIndex(exactLimit))
        let fd = open(oversized.path, O_CREAT | O_WRONLY, 0o600)
        XCTAssertGreaterThanOrEqual(fd, 0)
        XCTAssertEqual(ftruncate(fd, off_t(ArchiveIndex.maximumArchiveBytes + 1)), 0)
        close(fd)
        XCTAssertFalse(ArchiveIndex.canIndex(oversized))
        XCTAssertThrowsError(try ArchiveIndex.open(oversized)) { XCTAssertEqual($0 as? ArchiveBrowserError, .archiveTooLarge) }
    }

    func testLargeSeekableZIPAndTARCanBeIndexedWithinSafetyBudget() throws {
        let largeZIP = try makeSparseStoredZIP()
        let size = try FileManager.default.attributesOfItem(atPath: largeZIP.path)[.size] as? NSNumber
        XCTAssertGreaterThan(try XCTUnwrap(size).uint64Value, 1_073_741_824)
        XCTAssertTrue(ArchiveIndex.canIndexAny(largeZIP))

        let index = try ArchiveIndex.open(largeZIP)
        XCTAssertEqual(try index.items(in: "").map(\.name), ["large.bin"])

        let largeTAR = try writeData(TarFixture.make([.file("note.txt", data: Data("valid TAR".utf8))]), name: "large.tar")
        let descriptor = open(largeTAR.path, O_WRONLY | O_CLOEXEC)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        XCTAssertEqual(ftruncate(descriptor, off_t(2_147_483_648)), 0)
        close(descriptor)
        XCTAssertTrue(ArchiveIndex.canIndex(largeTAR))
        XCTAssertEqual(try ArchiveIndex.open(largeTAR).items(in: "").map(\.name), ["note.txt"])
    }

    func testCancelledScanClosesReaderWithoutPublishingIndex() throws {
        let archive = try write(entries: [.file("note", data: Data(repeating: 0x61, count: 1024))], name: "cancel.tar")
        let cancellation = try XCTUnwrap(ArchiveScanCancellation())
        cancellation.cancel()
        XCTAssertThrowsError(try ArchiveIndex.open(archive, cancellation: cancellation)) {
            XCTAssertEqual($0 as? ArchiveBrowserError, .cancelled)
        }
    }

    @MainActor
    func testSelectiveCopyOutPublishesOnlySelectedFileAndUndoRemovesIt() async throws {
        let payload = Data("safe tar payload".utf8)
        let archive = try write(entries: [.file("folder/one.txt", data: payload), .file("folder/two.txt", data: Data("two".utf8)),
                                          .file("skip.txt", data: Data("skip".utf8))], name: "copy.tar")
        let destination = temporaryURL("destination")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let index = try ArchiveIndex.open(archive)
        let folder = try XCTUnwrap(try index.items(in: "").first(where: { $0.name == "folder" }))
        let selected = try XCTUnwrap(try index.items(in: folder.path).first(where: { $0.name == "one.txt" }))
        let plan = try ArchiveSelectionTestSupport.plan([selected], of: index, to: destination)
        XCTAssertEqual(plan.paths, ["folder/one.txt"])
        let history = try await ArchiveSelectionTestSupport.extract([selected], of: index, to: destination)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("folder/one.txt")), payload)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.appendingPathComponent("folder").path), ["one.txt"])
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("skip.txt").path))
        try history.undo()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
    }

    @MainActor
    func testSelectiveCopyOutSupportsGzipAndTGZVariants() async throws {
        let gzipFixture = try XCTUnwrap(fixture(named: "tiny.tar.gz"))
        for archiveName in ["copy.tar.gz", "copy.tgz"] {
            let directory = temporaryURL("gzip-root")
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            let archive = directory.appendingPathComponent(archiveName)
            try FileManager.default.copyItem(at: gzipFixture, to: archive)
            let destination = directory.appendingPathComponent("destination")
            try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
            let index = try ArchiveIndex.open(archive)
            let item = try XCTUnwrap(try index.items(in: "").first(where: { $0.kind == .file }))
            let history = try await ArchiveSelectionTestSupport.extract([item], of: index, to: destination)
            XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(item.name)).count, Int(item.size), archiveName)
            try history.undo()
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [], archiveName)
        }
    }

    @MainActor
    func testSelectiveCopyOutMatchesCanonicalUnicodeSpellingByRawUTF8Bytes() async throws {
        let composed = "é.txt"
        let decomposed = "e\u{301}.txt"
        let archive = try write(entries: [.file(composed, data: Data("composed".utf8)), .file(decomposed, data: Data("decomposed".utf8))], name: "canonical.tar")
        let destination = temporaryURL("destination")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let index = try ArchiveIndex.open(archive)
        let selected = try XCTUnwrap(try index.items(in: "").first(where: { Data($0.name.utf8) == Data(decomposed.utf8) }))
        let history = try await ArchiveSelectionTestSupport.extract([selected], of: index, to: destination)
        let names = try FileManager.default.contentsOfDirectory(atPath: destination.path)
        XCTAssertEqual(names.map { Array($0.utf8) }, [Array(decomposed.utf8)])
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent(decomposed)), Data("decomposed".utf8))
        try history.undo()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
    }

    @MainActor
    func testSelectiveCopyOutRejectsLinkAndLateDestinationCollisionWithoutOverwrite() async throws {
        let archive = try write(entries: [.file("new.txt", data: Data("new".utf8)), .link("link", type: 0x32, target: "new.txt")], name: "collision.tar")
        let destination = temporaryURL("destination")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let index = try ArchiveIndex.open(archive)
        let rows = try index.items(in: "")
        let stagesBefore = try ArchiveSelectionTestSupport.stagingFolders()
        let history = OperationHistory()
        do {
            try await ArchiveSelectionTestSupport.extract([try XCTUnwrap(rows.first(where: { $0.kind == .link }))], of: index,
                                                          to: destination, history: history)
            XCTFail("A selected link must be refused")
        } catch {}
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])

        let collision = destination.appendingPathComponent("new.txt")
        do {
            // The first update comes from staging, before the publication checks the destination again.
            try await ArchiveSelectionTestSupport.extract([try XCTUnwrap(rows.first(where: { $0.name == "new.txt" }))], of: index,
                                                          to: destination, history: history, progress: { _ in
                if !FileManager.default.fileExists(atPath: collision.path) { try? Data("keep".utf8).write(to: collision) }
            })
            XCTFail("A late collision must be refused")
        } catch {
            XCTAssertEqual(error as? ArchiveServiceError, .destinationCollision("new.txt"))
        }
        XCTAssertEqual(try Data(contentsOf: collision), Data("keep".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["new.txt"])
        XCTAssertEqual(try ArchiveSelectionTestSupport.stagingFolders(), stagesBefore)
        XCTAssertFalse(history.canUndo)
    }

    /// Selected files keep their archive path, so the same name in two folders cannot collide (it did
    /// when the removed copy-out flattened them). An existing top-level name is refused before anything.
    @MainActor
    func testSelectiveCopyOutRejectsInitialDestinationCollisionAndDuplicateBasenames() async throws {
        let archive = try write(entries: [
            .file("first/same.txt", data: Data("one".utf8)),
            .file("second/same.txt", data: Data("two".utf8)),
            .file("root.txt", data: Data("root".utf8))
        ], name: "copy-plan-collisions.tar")
        let destination = temporaryURL("destination")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let index = try ArchiveIndex.open(archive)
        let folders = try index.items(in: "")
        let firstFolder = try XCTUnwrap(folders.first(where: { $0.name == "first" }))
        let secondFolder = try XCTUnwrap(folders.first(where: { $0.name == "second" }))
        let first = try XCTUnwrap(try index.items(in: firstFolder.path).first)
        let second = try XCTUnwrap(try index.items(in: secondFolder.path).first)
        let history = try await ArchiveSelectionTestSupport.extract([first, second], of: index, to: destination)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("first/same.txt")), Data("one".utf8))
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("second/same.txt")), Data("two".utf8))
        try history.undo()
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])

        let existing = destination.appendingPathComponent("root.txt")
        try Data("keep".utf8).write(to: existing)
        let rootFile = try XCTUnwrap(folders.first(where: { $0.name == "root.txt" }))
        XCTAssertThrowsError(try ArchiveSelectionTestSupport.plan([rootFile], of: index, to: destination)) {
            XCTAssertEqual($0 as? ArchiveServiceError, .destinationCollision("root.txt"))
        }
        XCTAssertEqual(try Data(contentsOf: existing), Data("keep".utf8))
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["root.txt"])
    }

    /// An edit through a descriptor that stays open keeps the size; Undo must still refuse it.
    @MainActor
    func testUndoRefusesFileEditedThroughOpenDescriptorAfterStagingAndRestoresIt() async throws {
        let archive = try write(entries: [.file("note.txt", data: Data("original!".utf8))], name: "undo-race.tar")
        let destination = temporaryURL("destination")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let index = try ArchiveIndex.open(archive)
        let item = try XCTUnwrap(try index.items(in: "").first)
        let history = try await ArchiveSelectionTestSupport.extract([item], of: index, to: destination)
        let output = destination.appendingPathComponent("note.txt")
        let descriptor = open(output.path, O_RDWR | O_NOFOLLOW)
        XCTAssertGreaterThanOrEqual(descriptor, 0)
        defer { close(descriptor) }
        let edited = Data("edited!!!".utf8)
        XCTAssertEqual(edited.count, Data("original!".utf8).count)
        let count = edited.withUnsafeBytes { raw in Darwin.write(descriptor, raw.baseAddress!, raw.count) }
        XCTAssertEqual(count, edited.count)
        XCTAssertEqual(fsync(descriptor), 0)
        XCTAssertThrowsError(try history.undo())
        XCTAssertEqual(try Data(contentsOf: output), edited)
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), ["note.txt"])
        XCTAssertTrue(history.canUndo)
    }

    @MainActor
    func testSelectiveCopyOutCancellationLeavesDestinationUnchanged() async throws {
        let archive = try write(entries: [.file("one.txt", data: Data(repeating: 0x61, count: 128 * 1024)), .file("two.txt", data: Data("two".utf8))], name: "cancel-copy.tar")
        let destination = temporaryURL("destination")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let index = try ArchiveIndex.open(archive)
        let stagesBefore = try ArchiveSelectionTestSupport.stagingFolders()
        let history = OperationHistory()
        do {
            // Cancelled after the first file was published, before the second.
            try await ArchiveSelectionTestSupport.extract(try index.items(in: ""), of: index, to: destination, history: history,
                                                          progress: { update in
                if update.completed > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            })
            XCTFail("Expected cancellation")
        } catch {
            XCTAssertTrue(ArchiveSelectionTestSupport.isCleanCancellation(error), "\(error)")
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
        XCTAssertEqual(try ArchiveSelectionTestSupport.stagingFolders(), stagesBefore)
        XCTAssertFalse(history.canUndo)
    }

    @MainActor
    func testSelectiveCopyOutCanCancelMidStreamWithoutLeavingStage() async throws {
        // Staging reports its bytes every 16 MiB, so the file is larger than that.
        let archive = try write(entries: [.file("large.bin", data: Data(repeating: 0x61, count: 20 * 1024 * 1024))], name: "cancel-midstream.tar")
        let destination = temporaryURL("destination")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let index = try ArchiveIndex.open(archive)
        let stagesBefore = try ArchiveSelectionTestSupport.stagingFolders()
        let history = OperationHistory()
        do {
            try await ArchiveSelectionTestSupport.extract(try index.items(in: ""), of: index, to: destination, history: history,
                                                          progress: { update in
                if update.completed == 0, (update.completedBytes ?? 0) > 0 { withUnsafeCurrentTask { $0?.cancel() } }
            })
            XCTFail("Expected mid-stream cancellation")
        } catch {
            XCTAssertEqual(error as? ArchiveServiceError, .cancelled)
        }
        XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: destination.path), [])
        XCTAssertEqual(try ArchiveSelectionTestSupport.stagingFolders(), stagesBefore)
        XCTAssertFalse(history.canUndo)
    }

    @MainActor
    func testAppModelTARCopyOutTargetsOtherPanelAndRecordsSingleUndo() async throws {
        let root = temporaryURL("source")
        let destination = temporaryURL("target")
        try FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let archive = root.appendingPathComponent("sample.tar")
        try TarFixture.make([.file("folder/note.txt", data: Data("archive data".utf8))]).write(to: archive)
        let defaults = try isolatedTestDefaults().defaults
        let model = AppModel(userDefaults: defaults)
        model.leftPanel.navigate(to: root)
        model.rightPanel.navigate(to: destination)
        for _ in 0..<300 where model.leftPanel.isLoading || model.rightPanel.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        let leftPath = model.leftPanel.directory
        let rightPath = model.rightPanel.directory
        model.leftPanel.selection = [archive.path]
        model.open(try FileEntry(url: archive))
        let browser = try XCTUnwrap(model.active.archiveBrowser)
        for _ in 0..<300 where browser.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(browser.errorMessage)
        browser.open(try XCTUnwrap(browser.items.first(where: { $0.name == "folder" })))
        let file = try XCTUnwrap(browser.items.first(where: { $0.name == "note.txt" }))
        model.leftPanel.archiveSelection = [file.path]
        let plan = try model.prepareArchiveSelectionExtraction()
        XCTAssertTrue(try FileObjectIdentity.capture(at: destination).matches(at: plan.destination))
        XCTAssertEqual(plan.paths, ["folder/note.txt"])
        model.confirmArchiveSelectionExtraction(plan)
        for _ in 0..<1_000 where model.mutationState != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.mutationState)
        XCTAssertEqual(try Data(contentsOf: destination.appendingPathComponent("folder/note.txt")), Data("archive data".utf8))
        XCTAssertEqual(model.leftPanel.directory, leftPath)
        XCTAssertEqual(model.rightPanel.directory, rightPath)
        XCTAssertTrue(model.history.canUndo)
        XCTAssertEqual(model.history.items.count, 1)
        model.undo()
        for _ in 0..<1_000 where model.mutationState != nil { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertNil(model.mutationState)
        XCTAssertFalse(FileManager.default.fileExists(atPath: destination.appendingPathComponent("folder/note.txt").path))
        XCTAssertFalse(model.history.canUndo)
        model.active.leaveArchive()
    }

    @MainActor
    func testLeadingDotSlashTAREntriesBrowseCopyOutAndExtractSafely() async throws {
        let payload = Data("dot-slash payload".utf8)
        for rootDir in [".", "./"] {
            let archive = try write(entries: [
                .directory(rootDir),
                .directory("./dir/"),
                .file("./dir/file.txt", data: payload)
            ], name: "dot-slash-\(rootDir == "." ? "dot" : "dotslash").tar")

            let index = try ArchiveIndex.open(archive)
            let rootItems = try index.items(in: "")
            XCTAssertEqual(rootItems.map(\.name), ["dir"])
            XCTAssertEqual(rootItems.first?.kind, .directory)

            let dirItem = try XCTUnwrap(rootItems.first)
            let dirItems = try index.items(in: dirItem.path)
            XCTAssertEqual(dirItems.map(\.name), ["file.txt"])
            XCTAssertEqual(index.components(for: try XCTUnwrap(dirItems.first).path), ["dir", "file.txt"])

            let copyDest = temporaryURL("copy-dot-slash")
            try FileManager.default.createDirectory(at: copyDest, withIntermediateDirectories: true)
            let history = try await ArchiveSelectionTestSupport.extract(dirItems, of: index, to: copyDest)
            XCTAssertEqual(try Data(contentsOf: copyDest.appendingPathComponent("dir/file.txt")), payload)
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: copyDest.path), ["dir"])
            try history.undo()
            XCTAssertEqual(try FileManager.default.contentsOfDirectory(atPath: copyDest.path), [])

            let extractDest = temporaryURL("extract-dot-slash")
            _ = try await SystemArchiveService().extractArchive(archive, to: extractDest)
            XCTAssertEqual(try Data(contentsOf: extractDest.appendingPathComponent("dir/file.txt")), payload)
        }
    }

    func testRejectsMidPathDotTraversalAndAbsoluteTAREntries() throws {
        for badPath in ["a/./b", "../escape", "/abs/path"] {
            let archive = try write(entries: [.file(badPath, data: Data("bad".utf8))], name: "bad-\(UUID().uuidString).tar")
            XCTAssertThrowsError(try ArchiveIndex.open(archive), "Expected unsafeEntry for \(badPath)") { error in
                XCTAssertEqual(error as? ArchiveBrowserError, .unsafeEntry(badPath))
            }
        }
    }

    @MainActor
    func testSelectedExtractionPreservesSafePermissionsAndMTime() async throws {
        let expectedMTime: UInt64 = 1_650_000_123
        let archive = try write(entries: [
            .file("./exec.sh", data: Data("#!/bin/sh\n".utf8), mode: 0o4755, mtime: expectedMTime),
            .file("./readonly.txt", data: Data("read".utf8), mode: 0o444, mtime: expectedMTime)
        ], name: "metadata.tar")

        let destination = temporaryURL("metadata-dest")
        try FileManager.default.createDirectory(at: destination, withIntermediateDirectories: true)
        let index = try ArchiveIndex.open(archive)
        let items = try index.items(in: "")
        try await ArchiveSelectionTestSupport.extract(items, of: index, to: destination)

        let execPath = destination.appendingPathComponent("exec.sh").path
        let execAttrs = try FileManager.default.attributesOfItem(atPath: execPath)
        XCTAssertEqual((execAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o755)
        let execDate = try XCTUnwrap(execAttrs[.modificationDate] as? Date)
        XCTAssertEqual(Int(execDate.timeIntervalSince1970), Int(expectedMTime))

        let roPath = destination.appendingPathComponent("readonly.txt").path
        let roAttrs = try FileManager.default.attributesOfItem(atPath: roPath)
        XCTAssertEqual((roAttrs[.posixPermissions] as? NSNumber)?.intValue, 0o644)
        let roDate = try XCTUnwrap(roAttrs[.modificationDate] as? Date)
        XCTAssertEqual(Int(roDate.timeIntervalSince1970), Int(expectedMTime))
    }

    @MainActor
    func testBrowserModelBackAndForwardNavigateWithinArchive() async throws {
        let archive = try write(entries: [.file("folder/deeper/note.txt", data: Data())], name: "history.tar")
        let model = ArchiveBrowserModel(archiveURL: archive)
        for _ in 0..<200 where model.isLoading {
            try await Task.sleep(nanoseconds: 10_000_000)
        }
        XCTAssertFalse(model.isLoading)
        XCTAssertNil(model.errorMessage)

        let folder = try XCTUnwrap(model.items.first(where: { $0.name == "folder" }))
        model.open(folder)
        let deeper = try XCTUnwrap(model.items.first(where: { $0.name == "deeper" }))
        model.open(deeper)
        XCTAssertEqual(model.currentPathComponents, ["folder", "deeper"])
        XCTAssertTrue(model.canGoBack)

        model.goBack()
        XCTAssertEqual(model.currentPathComponents, ["folder"])
        XCTAssertTrue(model.canGoForward)
        model.goForward()
        XCTAssertEqual(model.currentPathComponents, ["folder", "deeper"])
        model.goBack()
        model.goBack()
        XCTAssertEqual(model.currentPathComponents, [])
        XCTAssertFalse(model.canGoBack)
        XCTAssertTrue(model.canGoForward)
        model.dismiss()
    }

    @MainActor
    func testPanelFilterPreservesTARSelectionAndNeverCommitsPreview() async throws {
        let archive = try write(entries: [.file("keep.txt", data: Data()), .file("hidden.txt", data: Data())], name: "panel-filter.tar")
        let panel = PanelModel(directory: archive.deletingLastPathComponent())
        for _ in 0..<200 where panel.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(panel.isLoading)
        panel.enterArchive(at: archive)
        let browser = try XCTUnwrap(panel.archiveBrowser)
        for _ in 0..<200 where browser.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(browser.isLoading)
        XCTAssertNil(browser.errorMessage)
        defer { panel.leaveArchive() }
        // libarchive panel selections use opaque navigation keys, not display paths.
        let keepID = try XCTUnwrap(browser.visibleItems.first { $0.name == "keep.txt" }?.path)
        let hiddenID = try XCTUnwrap(browser.visibleItems.first { $0.name == "hidden.txt" }?.path)
        XCTAssertNotEqual(keepID, "keep.txt")
        panel.archiveSelection = [hiddenID]
        panel.quickSearchQuery = "keep"
        XCTAssertEqual(panel.visibleArchiveRows.map { $0.entry.name }, ["keep.txt"])
        XCTAssertTrue(panel.visibleArchiveSelection.isEmpty)
        XCTAssertEqual(panel.hiddenSelectedItemCount, 1)
        panel.moveQuickSearchPreview(by: 1)
        XCTAssertNotNil(panel.quickSearchPreviewID)
        XCTAssertEqual(panel.archiveSelection, [hiddenID])
        panel.quickSearchQuery = ""
        XCTAssertEqual(panel.visibleArchiveSelection, [hiddenID])
    }

    @MainActor
    func testArchiveMaskReplacesOnlyFilteredVisibleActualMembers() async throws {
        let archive = try write(entries: [.file("Keep.TXT", data: Data()), .file("hidden.md", data: Data())], name: "mask-selection.tar")
        let panel = PanelModel(directory: archive.deletingLastPathComponent())
        for _ in 0..<200 where panel.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(panel.isLoading)
        panel.enterArchive(at: archive)
        let browser = try XCTUnwrap(panel.archiveBrowser)
        for _ in 0..<200 where browser.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(browser.isLoading)
        XCTAssertNil(browser.errorMessage)
        defer { panel.leaveArchive() }
        let keepID = try XCTUnwrap(browser.visibleItems.first { $0.name == "Keep.TXT" }?.path)
        let hiddenID = try XCTUnwrap(browser.visibleItems.first { $0.name == "hidden.md" }?.path)
        panel.archiveSelection = [hiddenID]
        panel.quickSearchQuery = ".txt"
        XCTAssertTrue(panel.replaceSelection(matching: "keep*"))
        XCTAssertEqual(panel.archiveSelection, [keepID])
        XCTAssertEqual(panel.visibleArchiveSelection, [keepID])
        XCTAssertEqual(panel.visibleSelectedItemCount, 1)
        XCTAssertEqual(panel.hiddenSelectedItemCount, 0)
        panel.setParentRowSelected(true)
        XCTAssertTrue(panel.replaceSelection(matching: "*"))
        XCTAssertFalse(panel.parentRowSelected)
        XCTAssertEqual(panel.archiveSelection, [keepID], "Synthetic parent is not an archive member")
        panel.quickSearchQuery = "no-match"
        XCTAssertTrue(panel.replaceSelection(matching: "*"))
        XCTAssertTrue(panel.archiveSelection.isEmpty)
        panel.quickSearchQuery = ""
        XCTAssertTrue(panel.archiveSelection.isEmpty)
    }

    @MainActor
    func testArchiveMaskAddAndRemoveKeepHiddenMembersSelected() async throws {
        let archive = try write(entries: [
            .file("keep.txt", data: Data()), .file("keep.jpg", data: Data()), .file("hidden.txt", data: Data())
        ], name: "mask-add-remove.tar")
        let panel = PanelModel(directory: archive.deletingLastPathComponent())
        for _ in 0..<200 where panel.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(panel.isLoading)
        panel.enterArchive(at: archive)
        let browser = try XCTUnwrap(panel.archiveBrowser)
        for _ in 0..<200 where browser.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(browser.isLoading)
        XCTAssertNil(browser.errorMessage)
        defer { panel.leaveArchive() }
        let txtID = try XCTUnwrap(browser.visibleItems.first { $0.name == "keep.txt" }?.path)
        let jpgID = try XCTUnwrap(browser.visibleItems.first { $0.name == "keep.jpg" }?.path)
        let hiddenID = try XCTUnwrap(browser.visibleItems.first { $0.name == "hidden.txt" }?.path)
        panel.archiveSelection = [txtID, hiddenID]
        panel.quickSearchQuery = "keep"
        XCTAssertTrue(panel.applySelectionMask("*.jpg", mode: .add))
        XCTAssertEqual(panel.archiveSelection, [txtID, jpgID, hiddenID])
        XCTAssertTrue(panel.applySelectionMask("*.txt", mode: .remove))
        XCTAssertEqual(panel.archiveSelection, [jpgID, hiddenID], "Hidden member stays selected")
        XCTAssertFalse(panel.parentRowSelected)
    }

    @MainActor
    func testArchiveInversionPreservesHiddenKeysAndTogglesOnlyVisibleMembers() async throws {
        let archive = try write(entries: [
            .file("visible-one.txt", data: Data()), .file("visible-two.txt", data: Data()),
            .file("hidden.txt", data: Data()), .file("visible-folder/member.txt", data: Data())
        ], name: "invert-selection.tar")
        let panel = PanelModel(directory: archive.deletingLastPathComponent())
        for _ in 0..<200 where panel.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(panel.isLoading)
        panel.enterArchive(at: archive)
        let browser = try XCTUnwrap(panel.archiveBrowser)
        for _ in 0..<200 where browser.isLoading { try await Task.sleep(for: .milliseconds(10)) }
        XCTAssertFalse(browser.isLoading)
        XCTAssertNil(browser.errorMessage)
        defer { panel.leaveArchive() }
        let firstID = try XCTUnwrap(browser.visibleItems.first { $0.name == "visible-one.txt" }?.path)
        let hiddenID = try XCTUnwrap(browser.visibleItems.first { $0.name == "hidden.txt" }?.path)
        panel.archiveSelection = [firstID, hiddenID]
        panel.quickSearchQuery = "visible"
        let visibleIDs = Set(panel.visibleArchiveRows.map(\.archivePath))
        XCTAssertEqual(visibleIDs.count, 3)
        XCTAssertTrue(panel.invertVisibleSelection())
        XCTAssertEqual(panel.archiveSelection, visibleIDs.subtracting([firstID]).union([hiddenID]))
        XCTAssertEqual(panel.visibleArchiveSelection, visibleIDs.subtracting([firstID]))
        XCTAssertEqual(panel.hiddenSelectedItemCount, 1)
        XCTAssertEqual(panel.visibleSelectedItemCount, 2)
        XCTAssertTrue(panel.invertVisibleSelection())
        XCTAssertEqual(panel.archiveSelection, [firstID, hiddenID])
        panel.quickSearchQuery = "no-match"
        XCTAssertTrue(panel.invertVisibleSelection())
        XCTAssertEqual(panel.archiveSelection, [firstID, hiddenID])
        XCTAssertTrue(panel.visibleArchiveSelection.isEmpty)
        panel.quickSearchQuery = ""
        panel.setParentRowSelected(true)
        XCTAssertTrue(panel.invertVisibleSelection())
        XCTAssertFalse(panel.parentRowSelected)
        XCTAssertEqual(panel.archiveSelection, Set(browser.visibleItems.map(\.path)))
    }

    @MainActor
    func testBrowserModelBreadcrumbNavigatesToAncestorAndRoot() async throws {
        let archive = try write(entries: [.file("folder/deeper/note.txt", data: Data())], name: "breadcrumb.tar")
        let model = ArchiveBrowserModel(archiveURL: archive)
        for _ in 0..<200 where model.isLoading { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(model.isLoading)
        XCTAssertNil(model.errorMessage)

        model.open(try XCTUnwrap(model.items.first(where: { $0.name == "folder" })))
        model.open(try XCTUnwrap(model.items.first(where: { $0.name == "deeper" })))
        model.goToBreadcrumb(["folder"])
        XCTAssertEqual(model.currentPathComponents, ["folder"])
        XCTAssertEqual(model.items.map(\.name), ["deeper"])
        XCTAssertTrue(model.canGoBack)

        model.goToBreadcrumb([])
        XCTAssertTrue(model.currentPathComponents.isEmpty)
        XCTAssertEqual(model.items.map(\.name), ["folder"])
        model.dismiss()
    }

    private func fixture(named name: String) -> URL? {
        #if SWIFT_PACKAGE
        Bundle.module.url(forResource: name, withExtension: nil)
        #else
        Bundle(for: Self.self).url(forResource: name, withExtension: nil)
        #endif
    }
    @MainActor
    func testLiveFilterUsesLoadedTARBasenamesAndExcludesHiddenSelection() async throws {
        let archive = try write(entries: [
            .file("folder/Film 2024.mkv", data: Data()),
            .file("folder/literal*star.txt", data: Data()),
            .file("outside.txt", data: Data())
        ], name: "filter.tar")
        let model = ArchiveBrowserModel(archiveURL: archive)
        for _ in 0..<200 where model.isLoading { try await Task.sleep(nanoseconds: 10_000_000) }
        XCTAssertFalse(model.isLoading)
        XCTAssertNil(model.errorMessage)
        model.open(try XCTUnwrap(model.items.first(where: { $0.name == "folder" })))

        model.openFilter(focus: false)
        XCTAssertTrue(model.isFilterPresented)
        XCTAssertFalse(model.shouldFocusFilterField)
        XCTAssertEqual(model.filterFocusRequest, 0)
        model.closeFilter()
        model.openFilter()
        XCTAssertEqual(model.filterFocusRequest, 1)
        XCTAssertTrue(model.shouldFocusFilterField)
        model.closeFilter()
        model.openFilter()
        XCTAssertEqual(model.filterFocusRequest, 2)
        model.filterQuery = "film*2024"
        XCTAssertTrue(model.visibleItems.isEmpty, "A mask with * must match the whole name (#214)")
        model.filterQuery = "film*2024*"
        let film = try XCTUnwrap(model.visibleItems.first)
        XCTAssertEqual(film.name, "Film 2024.mkv")
        let hidden = try XCTUnwrap(model.items.first(where: { $0.name == "literal*star.txt" }))
        XCTAssertEqual(model.visibleSelection(from: [film.path, hidden.path]), [film.path])
        model.filterQuery = #"literal\*"#
        XCTAssertEqual(model.selectedVisibleItems(from: [film.path, hidden.path]).map(\.name), ["literal*star.txt"])

        model.openFilter()
        model.filterQuery = "missing"
        XCTAssertTrue(model.visibleItems.isEmpty)
        model.cancelFilter()
        XCTAssertTrue(model.isFilterPresented)
        XCTAssertEqual(model.filterQuery, "")
        model.cancelFilter()
        XCTAssertFalse(model.isFilterPresented)
        model.openFilter()
        model.filterQuery = "missing"
        model.goToParent()
        XCTAssertEqual(model.currentPathComponents, [])
        XCTAssertEqual(model.filterQuery, "")
        XCTAssertFalse(model.isFilterPresented)
        model.dismiss()
    }

    private func key(_ path: String) -> String { path.utf8.map { String(format: "%02x", $0) }.joined() }
    private func temporaryURL(_ name: String) -> URL {
        let directory = FileManager.default.temporaryDirectory.resolvingSymlinksInPath().appendingPathComponent(UUID().uuidString)
        ownedFixtureDirectories.append(directory)
        return directory.appendingPathComponent(name)
    }
    private func write(entries: [TarFixture.Entry], name: String) throws -> URL { try writeData(TarFixture.make(entries), name: name) }

    private func makeSparseStoredZIP() throws -> URL {
        XCTAssertEqual(crc32OfZeroes(1), 0xd202ef8d)
        let directory = temporaryURL("large-zip")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let largeURL = directory.appendingPathComponent("large-stored.zip")
        let descriptor = open(largeURL.path, O_CREAT | O_EXCL | O_RDWR | O_CLOEXEC, S_IRUSR | S_IWUSR)
        guard descriptor >= 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
        defer { close(descriptor) }

        let name = Data("large.bin".utf8)
        let payloadLength = UInt32(1_073_741_824 + 4_096)
        let checksum = crc32OfZeroes(UInt64(payloadLength))
        var localHeader = Data()
        appendUInt32(0x04034b50, to: &localHeader)
        appendUInt16(20, to: &localHeader)
        appendUInt16(0, to: &localHeader)
        appendUInt16(0, to: &localHeader)
        appendUInt16(0, to: &localHeader)
        appendUInt16(0, to: &localHeader)
        appendUInt32(checksum, to: &localHeader)
        appendUInt32(payloadLength, to: &localHeader)
        appendUInt32(payloadLength, to: &localHeader)
        appendUInt16(UInt16(name.count), to: &localHeader)
        appendUInt16(0, to: &localHeader)
        localHeader.append(name)

        var centralDirectory = Data()
        appendUInt32(0x02014b50, to: &centralDirectory)
        appendUInt16(20, to: &centralDirectory)
        appendUInt16(20, to: &centralDirectory)
        appendUInt16(0, to: &centralDirectory)
        appendUInt16(0, to: &centralDirectory)
        appendUInt16(0, to: &centralDirectory)
        appendUInt16(0, to: &centralDirectory)
        appendUInt32(checksum, to: &centralDirectory)
        appendUInt32(payloadLength, to: &centralDirectory)
        appendUInt32(payloadLength, to: &centralDirectory)
        appendUInt16(UInt16(name.count), to: &centralDirectory)
        appendUInt16(0, to: &centralDirectory)
        appendUInt16(0, to: &centralDirectory)
        appendUInt16(0, to: &centralDirectory)
        appendUInt16(0, to: &centralDirectory)
        appendUInt32(0, to: &centralDirectory)
        appendUInt32(0, to: &centralDirectory)
        centralDirectory.append(name)

        let directoryOffset = UInt32(localHeader.count) + payloadLength
        var endRecord = Data()
        appendUInt32(0x06054b50, to: &endRecord)
        appendUInt16(0, to: &endRecord)
        appendUInt16(0, to: &endRecord)
        appendUInt16(1, to: &endRecord)
        appendUInt16(1, to: &endRecord)
        appendUInt32(UInt32(centralDirectory.count), to: &endRecord)
        appendUInt32(directoryOffset, to: &endRecord)
        appendUInt16(0, to: &endRecord)

        try writeAll(localHeader, to: descriptor, at: 0)
        try writeAll(centralDirectory, to: descriptor, at: off_t(directoryOffset))
        try writeAll(endRecord, to: descriptor, at: off_t(directoryOffset) + off_t(centralDirectory.count))
        return largeURL
    }

    private func writeAll(_ data: Data, to descriptor: Int32, at offset: off_t) throws {
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var written = 0
            while written < bytes.count {
                let result = pwrite(descriptor, base.advanced(by: written), bytes.count - written,
                                   offset + off_t(written))
                if result < 0 && errno == EINTR { continue }
                guard result > 0 else { throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
                written += result
            }
        }
    }

    private func appendUInt16(_ value: UInt16, to data: inout Data) {
        data.append(UInt8(value & 0xff))
        data.append(UInt8(value >> 8))
    }

    private func appendUInt32(_ value: UInt32, to data: inout Data) {
        appendUInt16(UInt16(value & 0xffff), to: &data)
        appendUInt16(UInt16(value >> 16), to: &data)
    }

    private func crc32OfZeroes(_ length: UInt64) -> UInt32 {
        func advanceZeroByte(_ input: UInt32) -> UInt32 {
            var value = input
            for _ in 0..<8 { value = (value >> 1) ^ ((value & 1 == 1) ? 0xedb88320 : 0) }
            return value
        }
        func apply(_ matrix: [UInt32], to value: UInt32) -> UInt32 {
            var result: UInt32 = 0
            for bit in 0..<32 where value & (UInt32(1) << bit) != 0 { result ^= matrix[bit] }
            return result
        }
        var power = (0..<32).map { advanceZeroByte(UInt32(1) << $0) }
        var remaining = length
        var state = UInt32.max
        while remaining > 0 {
            if remaining & 1 == 1 { state = apply(power, to: state) }
            let previousPower = power
            power = previousPower.map { apply(previousPower, to: $0) }
            remaining >>= 1
        }
        return state ^ UInt32.max
    }

    private func writeData(_ data: Data, name: String) throws -> URL {
        let directory = temporaryURL("root")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let url = directory.appendingPathComponent(name)
        try data.write(to: url)
        return url
    }
}

private enum TarFixture {
    enum Entry {
        case file(String, data: Data, mode: UInt64 = 0o644, mtime: UInt64 = 1_700_000_000)
        case directory(String, mode: UInt64 = 0o755, mtime: UInt64 = 1_700_000_000)
        case legacyFile(String, data: Data)
        case rawFile([UInt8], data: Data)
        case large(String, size: UInt64)
        case link(String, type: UInt8, target: String)
        case special(String, type: UInt8)
        case pax(String)
        case paxAttributes([(String, Data)])
        case gnuLongName(String)
    }

    static func make(_ entries: [Entry]) -> Data {
        var result = Data()
        for entry in entries {
            switch entry {
            case .file(let path, let data, let mode, let mtime):
                appendHeader(path: path, type: 0x30, data: data, mode: mode, mtime: mtime, to: &result)
            case .directory(let path, let mode, let mtime):
                appendHeader(path: path, type: 0x35, data: Data(), mode: mode, mtime: mtime, to: &result)
            case .legacyFile(let path, let data): appendHeader(path: path, type: 0x30, data: data, legacy: true, to: &result)
            case .rawFile(let pathBytes, let data): appendHeader(pathBytes: pathBytes, type: 0x30, data: data, to: &result)
            case .large(let path, let size): appendHeader(path: path, type: 0x30, data: Data(), declaredSize: size, to: &result)
            case .link(let path, let type, let target): appendHeader(path: path, type: type, link: target, data: Data(), to: &result)
            case .special(let path, let type): appendHeader(path: path, type: type, data: Data(), to: &result)
            case .pax(let path):
                appendHeader(path: "PaxHeaders.0/name", type: 0x78, data: paxRecords([("path", Data(path.utf8))]), to: &result)
            case .paxAttributes(let attributes):
                appendHeader(path: "PaxHeaders.0/name", type: 0x78, data: paxRecords(attributes), to: &result)
            case .gnuLongName(let path):
                var long = Data(path.utf8); long.append(0)
                appendHeader(path: "././@LongLink", type: 0x4c, data: long, to: &result)
            }
        }
        result.append(Data(repeating: 0, count: 1024))
        return result
    }

    static func truncatedPayload() -> Data {
        var result = Data()
        appendHeader(path: "note", type: 0x30, data: Data(), declaredSize: 20, to: &result)
        result.append(Data("short".utf8))
        return result
    }

    private static func paxRecords(_ attributes: [(String, Data)]) -> Data {
        var result = Data()
        for (key, contents) in attributes {
            var value = Data("\(key)=".utf8)
            value.append(contents)
            value.append(10)
            var length = value.count + 2
            while true {
                let updated = value.count + String(length).utf8.count + 1
                if updated == length {
                    var record = Data("\(length) ".utf8)
                    record.append(value)
                    result.append(record)
                    break
                }
                length = updated
            }
        }
        return result
    }

    private static func appendHeader(path: String, type: UInt8, link: String = "", data: Data, declaredSize: UInt64? = nil, mode: UInt64 = 0o644, mtime: UInt64 = 1_700_000_000, legacy: Bool = false, to archive: inout Data) {
        appendHeader(pathBytes: Array(path.utf8), type: type, link: link, data: data, declaredSize: declaredSize, mode: mode, mtime: mtime, legacy: legacy, to: &archive)
    }

    private static func appendHeader(pathBytes: [UInt8], type: UInt8, link: String = "", data: Data, declaredSize: UInt64? = nil, mode: UInt64 = 0o644, mtime: UInt64 = 1_700_000_000, legacy: Bool = false, to archive: inout Data) {
        var header = [UInt8](repeating: 0, count: 512)
        put(pathBytes, in: &header, at: 0, limit: 100)
        octal(mode, in: &header, at: 100, count: 8)
        octal(0, in: &header, at: 108, count: 8)
        octal(0, in: &header, at: 116, count: 8)
        octal(declaredSize ?? UInt64(data.count), in: &header, at: 124, count: 12)
        octal(mtime, in: &header, at: 136, count: 12)
        for index in 148..<156 { header[index] = 32 }
        header[156] = type
        put(Array(link.utf8), in: &header, at: 157, limit: 100)
        if !legacy {
            put(Array("ustar\0".utf8), in: &header, at: 257, limit: 6)
            put(Array("00".utf8), in: &header, at: 263, limit: 2)
        }
        let checksum = header.reduce(0) { $0 + Int($1) }
        let checksumText = String(format: "%06o", checksum)
        put(Array(checksumText.utf8), in: &header, at: 148, limit: 6)
        header[154] = 0; header[155] = 32
        archive.append(contentsOf: header)
        archive.append(data)
        let remainder = data.count % 512
        if remainder != 0 { archive.append(Data(repeating: 0, count: 512 - remainder)) }
    }

    private static func octal(_ value: UInt64, in bytes: inout [UInt8], at offset: Int, count: Int) {
        let text = String(format: "%0*llo", count - 1, value)
        put(Array(text.utf8), in: &bytes, at: offset, limit: count - 1)
        bytes[offset + count - 1] = 0
    }
    private static func put(_ value: [UInt8], in bytes: inout [UInt8], at offset: Int, limit: Int) {
        for (index, byte) in value.prefix(limit).enumerated() { bytes[offset + index] = byte }
    }
}
