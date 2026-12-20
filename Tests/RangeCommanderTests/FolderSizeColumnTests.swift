@preconcurrency import AppKit
import Foundation
import SwiftUI
import XCTest
import ZIPFoundation
@testable import RangeCommander

/// #206: Calculate Folder Sizes fills the Size column. Only disposable folders in the temporary
/// directory are scanned; scans that must stay running use a gate instead of timing, and keys are
/// sent straight to `MainView.handleKeyEvent`, never as system events.
extension RangeCommanderTests {
    // MARK: Fixtures

    private func folderSizeFixture(_ folders: [String: Int], files: [String: Int] = [:]) throws -> URL {
        let root = try temporaryDirectory()
        for (name, bytes) in folders {
            let folder = root.appendingPathComponent(name, isDirectory: true)
            try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
            if bytes > 0 { try Data(repeating: 1, count: bytes).write(to: folder.appendingPathComponent("content.bin")) }
        }
        for (name, bytes) in files { try Data(repeating: 2, count: bytes).write(to: root.appendingPathComponent(name)) }
        return root
    }

    private func folderSizeModel(at directory: URL, defaults: UserDefaults? = nil) async throws -> AppModel {
        let model = AppModel(previewService: InertPreviewService(), userDefaults: defaults ?? isolatedSessionDefaults())
        model.activate(.left)
        model.leftPanel.navigate(to: directory)
        try await waitForPanel(model.leftPanel)
        return model
    }

    private func entryID(_ name: String, in panel: PanelModel) throws -> String {
        try XCTUnwrap(panel.entries.first { $0.name == name }, "Missing \(name)").id
    }

    private func sizes(_ panel: PanelModel) -> [String: UInt64] {
        Dictionary(uniqueKeysWithValues: panel.folderSizes.map { (URL(fileURLWithPath: $0.key).lastPathComponent, $0.value.logicalBytes) })
    }

    private func escapeEvent() throws -> NSEvent {
        try XCTUnwrap(NSEvent.keyEvent(
            with: .keyDown, location: .zero, modifierFlags: [], timestamp: 0, windowNumber: 0, context: nil,
            characters: "\u{1B}", charactersIgnoringModifiers: "\u{1B}", isARepeat: false, keyCode: 53
        ))
    }

    /// A window whose list holds the focus, like the main window's panel.
    private func listWindow() -> NSWindow {
        _ = NSApplication.shared
        let window = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 300, height: 200),
                              styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        let table = NSTableView()
        window.contentView?.addSubview(table)
        XCTAssertTrue(window.makeFirstResponder(table))
        return window
    }

    // MARK: Targets and enablement

    func testCalculateFolderSizesTargetsSelectedOrAllVisibleFoldersFromTheListingOnly() async throws {
        let root = try folderSizeFixture(["alpha": 1, "beta": 2, "gamma": 3], files: ["file.txt": 4])
        let outside = try temporaryDirectory()
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("linked"), withDestinationURL: outside)
        let model = try await folderSizeModel(at: root)
        let panel = model.leftPanel
        let names = { (entries: [FileEntry]) in entries.map(\.name).sorted() }

        // Nothing selected: every visible real folder, never a file or a link to a folder.
        XCTAssertEqual(names(model.folderSizeTargets(in: panel)), ["alpha", "beta", "gamma"])
        XCTAssertTrue(model.canPerformMenuCommand(.folderSizes))

        // The live filter limits "visible".
        panel.quickSearchQuery = "be"
        XCTAssertEqual(names(model.folderSizeTargets(in: panel)), ["beta"])
        panel.quickSearchQuery = ""

        // A selection: only its folders.
        panel.selection = [try entryID("gamma", in: panel), try entryID("file.txt", in: panel)]
        XCTAssertEqual(names(model.folderSizeTargets(in: panel)), ["gamma"])
        panel.selection = [try entryID("file.txt", in: panel)]
        XCTAssertFalse(model.canPerformMenuCommand(.folderSizes), "A selection without folders has nothing to calculate")
        XCTAssertFalse(model.canCalculateFolderSizes(in: panel, capability: .localFilesystem))

        // Enablement reads the listing, not the disk: a folder replaced by a link still counts.
        panel.selection = [try entryID("alpha", in: panel)]
        try FileManager.default.removeItem(at: root.appendingPathComponent("alpha"))
        try FileManager.default.createSymbolicLink(at: root.appendingPathComponent("alpha"), withDestinationURL: outside)
        XCTAssertTrue(model.canCalculateFolderSizes(in: panel, capability: .localFilesystem))
        XCTAssertFalse(model.canCalculateFolderSizes(in: panel, capability: .unavailable))
    }

    func testCalculateFolderSizesIsUnavailableInArchivesAndRemotePanels() async throws {
        let root = try folderSizeFixture(["folder": 1])
        let zipURL = root.appendingPathComponent("set.zip")
        let archive = try Archive(url: zipURL, accessMode: .create)
        let bytes = Data("inside".utf8)
        try archive.addEntry(with: "inner/file.txt", type: .file, uncompressedSize: Int64(bytes.count),
                             compressionMethod: .none) { offset, count in
            bytes.subdata(in: Int(offset)..<min(bytes.count, Int(offset) + count))
        }
        let model = try await folderSizeModel(at: root)
        let panel = model.leftPanel
        XCTAssertTrue(model.canPerformMenuCommand(.folderSizes))

        panel.enterArchive(at: zipURL)
        try await waitUntil("archive opens") { panel.isBrowsingArchive && panel.archiveBrowser?.isLoading == false }
        XCTAssertFalse(model.canPerformMenuCommand(.folderSizes))

        let remote = PanelModel(directory: root)
        try await waitForPanel(remote)
        remote.attachRemoteReadOnly(at: root, label: "server")
        try await waitForPanel(remote)
        XCTAssertFalse(remote.entries.isEmpty)
        let capability = FileExportCapability.resolve(isRemoteReadOnly: remote.isRemoteReadOnly,
                                                      isMountedSMB: remote.smbLocation != nil,
                                                      isBrowsingArchive: remote.isBrowsingArchive)
        XCTAssertFalse(model.canCalculateFolderSizes(in: remote, capability: capability))
    }

    // MARK: Values, markers and sorting

    func testFolderSizesBecomeFinalAndSortFoldersByTheirCalculatedSize() async throws {
        let root = try folderSizeFixture(["alpha": 10, "beta": 3, "gamma": 7, "delta": 50], files: ["zfile": 100])
        let model = try await folderSizeModel(at: root)
        let panel = model.leftPanel

        // Sorted by size before any folder is known: folders by name, then files.
        panel.setSortOrder(for: .size, ascending: true)
        try await waitForPanel(panel)
        XCTAssertEqual(panel.entries.map(\.name), ["alpha", "beta", "delta", "gamma", "zfile"])

        panel.selection = [try entryID("alpha", in: panel), try entryID("beta", in: panel), try entryID("gamma", in: panel)]
        let selection = panel.selection
        model.performMenuCommand(.folderSizes)
        try await waitUntil("three folders calculated") {
            panel.folderSizes.count == 3 && panel.folderSizes.values.allSatisfy(\.isFinal) && !panel.folderSizeScanner.isRunning
        }
        XCTAssertEqual(sizes(panel), ["alpha": 10, "beta": 3, "gamma": 7])
        for value in panel.folderSizes.values {
            XCTAssertEqual(value.status, .completed)
            XCTAssertNil(value.annotation, "A final value is not marked")
            XCTAssertEqual(value.displayText, FileEntry.formattedSize(Int64(value.logicalBytes)))
        }
        // The end of the run reorders once; a folder without a size counts as the smallest.
        try await waitUntil("reordered after the run") { panel.entries.map(\.name) == ["delta", "beta", "gamma", "alpha", "zfile"] }
        XCTAssertEqual(panel.selection, selection, "Reordering keeps the selection")

        // Changing the sort reloads the listing but keeps the calculated values.
        panel.setSortOrder(for: .size, ascending: false)
        try await waitForPanel(panel)
        XCTAssertEqual(panel.entries.map(\.name), ["alpha", "gamma", "beta", "delta", "zfile"])
        XCTAssertEqual(sizes(panel), ["alpha": 10, "beta": 3, "gamma": 7])
    }

    func testUnfinishedFolderSizesAreMarkedAndUnreadableItemsGiveAPartialValue() async throws {
        for status in [FolderSizeColumnValue.Status.queued, .scanning, .partial, .cancelled] {
            let value = FolderSizeColumnValue(status: status, logicalBytes: 2048)
            XCTAssertFalse(value.isFinal, "\(status)")
            XCTAssertNotEqual(value.displayText, FileEntry.formattedSize(2048), "\(status) is visibly marked")
            XCTAssertNotNil(value.annotation, "\(status) explains itself in the help tag and to VoiceOver")
        }
        for locale in [Locale(identifier: "en"), Locale(identifier: "cs")] {
            for key in ["folderSizes.action", "folderSizes.value.scanning", "folderSizes.value.atLeast",
                        "folderSizes.note.queued", "folderSizes.note.scanning", "folderSizes.note.partial",
                        "folderSizes.note.cancelled"] {
                XCTAssertNotEqual(L10n.string(key, locale: locale), key, "\(key) in \(locale.identifier)")
            }
        }

        let root = try folderSizeFixture(["private": 0])
        let model = try await folderSizeModel(at: root)
        let panel = model.leftPanel
        panel.folderSizeScanner.makeIterator = { folder in
            ArrayFolderSizeIterator([.regularFile(folder.appendingPathComponent("readable"), 5),
                                     .failure(folder.appendingPathComponent("denied"))])
        }
        model.performMenuCommand(.folderSizes)
        try await waitUntil("partial value") { panel.folderSizes.values.first?.status == .partial }
        let value = try XCTUnwrap(panel.folderSizes.values.first)
        XCTAssertEqual(value.logicalBytes, 5)
        XCTAssertEqual(value.annotation, L10n.string("folderSizes.note.partial", FileEntry.formattedSize(5)))
    }

    // MARK: Cancellation

    func testEscapeStopsRunningFolderSizesBeforeItClosesTheFilter() async throws {
        let root = try folderSizeFixture(["alpha": 1, "beta": 1])
        let model = try await folderSizeModel(at: root)
        let panel = model.leftPanel
        let gate = FolderSizeScanGate()
        defer { gate.release(10) }
        panel.folderSizeScanner.makeIterator = { gate.iterator(root: $0) }
        let window = listWindow()
        defer { window.close() }

        model.performMenuCommand(.folderSizes)
        try await gate.waitUntilStarted(2)
        panel.openQuickSearch()
        XCTAssertTrue(panel.isLiveFilterActive)

        XCTAssertTrue(MainView.handleKeyEvent(try escapeEvent(), model: model, keyWindow: window, toggleTerminal: {}))
        XCTAssertFalse(panel.folderSizeScanner.hasActiveWork)
        XCTAssertTrue(panel.isLiveFilterActive, "The first Escape only stops the calculation")
        XCTAssertEqual(Set(panel.folderSizes.values.map(\.status)), [.cancelled])

        gate.release(2)
        try await waitUntil("scans end") { !panel.folderSizeScanner.isRunning }
        XCTAssertEqual(gate.nextCalls, 2, "Each scan stopped after the item it was reading")
        XCTAssertEqual(Set(panel.folderSizes.values.map(\.status)), [.cancelled])

        XCTAssertTrue(MainView.handleKeyEvent(try escapeEvent(), model: model, keyWindow: window, toggleTerminal: {}))
        XCTAssertFalse(panel.isLiveFilterActive, "With nothing to stop, Escape closes the filter")
    }

    func testNavigationRefreshAndTabsStopFolderSizesAndDropTheirValues() async throws {
        let root = try folderSizeFixture(["alpha": 1, "beta": 1])
        let model = try await folderSizeModel(at: root)
        let panel = model.leftPanel
        let gate = FolderSizeScanGate()
        defer { gate.release(20) }
        panel.folderSizeScanner.makeIterator = { gate.iterator(root: $0) }

        // Navigation.
        model.performMenuCommand(.folderSizes)
        try await gate.waitUntilStarted(2)
        panel.navigate(to: root.appendingPathComponent("alpha"))
        XCTAssertTrue(panel.folderSizes.isEmpty)
        XCTAssertFalse(panel.folderSizeScanner.hasActiveWork)
        gate.release(2)
        try await waitUntil("navigation stops the scans") { !panel.folderSizeScanner.isRunning }
        XCTAssertEqual(gate.nextCalls, 2)
        try await waitForPanel(panel)
        XCTAssertTrue(panel.folderSizes.isEmpty, "A stopped scan does not bring its value back")

        // Refresh drops finished values.
        panel.navigate(to: root)
        try await waitForPanel(panel)
        panel.folderSizeScanner.makeIterator = { FolderSizeService.fileSystemIterator(root: $0) }
        model.performMenuCommand(.folderSizes)
        try await waitUntil("values") { panel.folderSizes.count == 2 && !panel.folderSizeScanner.isRunning }
        model.refresh()
        XCTAssertTrue(panel.folderSizes.isEmpty)
        try await waitForPanel(panel)

        // Switching to another tab stops the scan but keeps what it found; closing the tab drops it.
        panel.folderSizeScanner.makeIterator = { gate.iterator(root: $0) }
        model.performMenuCommand(.folderSizes)
        try await gate.waitUntilStarted(4)
        model.createTab(in: .left)
        XCTAssertFalse(panel.folderSizeScanner.hasActiveWork)
        XCTAssertEqual(Set(panel.folderSizes.values.map(\.status)), [.cancelled])
        gate.release(2)
        try await waitUntil("tab change stops the scans") { !panel.folderSizeScanner.isRunning }
        XCTAssertEqual(gate.nextCalls, 4)
        XCTAssertTrue(model.closeTab(panel, in: .left))
        XCTAssertTrue(panel.folderSizes.isEmpty)
    }

    func testRefreshButtonDropsFolderSizesAndOpeningFromOutsideInANewTabStopsThem() async throws {
        let root = try folderSizeFixture(["alpha": 1, "beta": 1])
        let model = try await folderSizeModel(at: root)
        let panel = model.leftPanel
        model.performMenuCommand(.folderSizes)
        try await waitUntil("values") { panel.folderSizes.count == 2 && !panel.folderSizeScanner.isRunning }

        // The toolbar's Refresh button refreshes one panel and drops its sizes, like the command.
        panel.refreshListing()
        XCTAssertTrue(panel.folderSizes.isEmpty)
        try await waitForPanel(panel)
        XCTAssertTrue(panel.folderSizes.isEmpty)

        // A folder opened from outside in a new tab leaves this tab, so its scan stops.
        let gate = FolderSizeScanGate()
        defer { gate.release(10) }
        panel.folderSizeScanner.makeIterator = { gate.iterator(root: $0) }
        model.performMenuCommand(.folderSizes)
        try await gate.waitUntilStarted(2)
        model.requestExternalOpen([root.appendingPathComponent("alpha")], opensNewTab: true)
        try await waitUntil("new tab") { model.tabs(for: .left).count == 2 }
        XCTAssertFalse(panel.folderSizeScanner.hasActiveWork)
        XCTAssertEqual(Set(panel.folderSizes.values.map(\.status)), [.cancelled])
        gate.release(10)
        try await waitUntil("scans end") { !panel.folderSizeScanner.isRunning }
    }

    func testStoppedRunReordersByTheSizesItFoundWhenItEnds() async throws {
        let root = try folderSizeFixture(["a": 0, "b": 0])
        let model = try await folderSizeModel(at: root)
        let panel = model.leftPanel
        panel.setSortOrder(for: .size, ascending: true)
        try await waitForPanel(panel)
        XCTAssertEqual(panel.entries.map(\.name), ["a", "b"])
        let gate = FolderSizeScanGate()
        defer { gate.release(10) }
        // "a" finishes with 100 bytes; "b" is held after its first item and then stopped.
        panel.folderSizeScanner.makeIterator = { url in
            url.lastPathComponent == "b" ? gate.iterator(root: url)
                : ArrayFolderSizeIterator([.regularFile(url.appendingPathComponent("x"), 100)])
        }
        let window = listWindow()
        defer { window.close() }
        model.performMenuCommand(.folderSizes)
        try await gate.waitUntilStarted(1)
        try await waitUntil("a is final") { panel.folderSizes.values.contains(where: \.isFinal) }

        XCTAssertTrue(MainView.handleKeyEvent(try escapeEvent(), model: model, keyWindow: window, toggleTerminal: {}))
        gate.release(3)
        try await waitUntil("run ends") { !panel.folderSizeScanner.isRunning }
        // The stopped scan ends with the value the stop already showed; the end must still reorder.
        try? await waitUntil("reordered after the stopped run") { panel.entries.map(\.name) == ["b", "a"] }
        XCTAssertEqual(panel.entries.map(\.name), ["b", "a"], "The end of a stopped run reorders by the sizes it found")
    }

    func testRunningFolderSizesKeepTheirVolumeInUse() async throws {
        let root = try folderSizeFixture(["alpha": 1])
        let model = try await folderSizeModel(at: root)
        let panel = model.leftPanel
        let gate = FolderSizeScanGate()
        defer { gate.release(10) }
        panel.folderSizeScanner.makeIterator = { gate.iterator(root: $0) }
        model.performMenuCommand(.folderSizes)
        try await gate.waitUntilStarted(1)
        XCTAssertEqual(panel.folderSizeScanner.scannedRoots.map(\.lastPathComponent), ["alpha"])
        XCTAssertTrue(model.folderSizeColumnRoots.contains { $0.lastPathComponent == "alpha" })
        model.cancelAllFolderSizeCalculations()
        XCTAssertFalse(panel.folderSizeScanner.hasActiveWork)
        XCTAssertTrue(model.folderSizeColumnRoots.contains { $0.lastPathComponent == "alpha" },
                      "A stopped scan uses the volume until it has really ended")
        gate.release(1)
        try await waitUntil("scan ends") { !panel.folderSizeScanner.isRunning }
        XCTAssertTrue(model.folderSizeColumnRoots.isEmpty)
    }

    // MARK: Limits and batching

    func testFolderSizeScansRespectTheConcurrencyLimit() async throws {
        XCTAssertEqual(FolderSizeColumnScanner.concurrencyLimit(isPossiblyNetwork: false), 2)
        XCTAssertEqual(FolderSizeColumnScanner.concurrencyLimit(isPossiblyNetwork: true), 1)
        let root = try folderSizeFixture(["a": 0, "b": 0, "c": 0, "d": 0, "e": 0])
        for limit in [2, 1] {
            let gate = FolderSizeScanGate()
            defer { gate.release(10) }
            let scanner = FolderSizeColumnScanner()
            scanner.makeIterator = { gate.iterator(root: $0) }
            let targets = ["a", "b", "c", "d", "e"].map { name in
                let url = root.appendingPathComponent(name, isDirectory: true)
                return (id: url.path, url: url)
            }
            scanner.start(targets, concurrencyLimit: limit)
            try await gate.waitUntilStarted(limit)
            XCTAssertEqual(gate.started, limit, "Only \(limit) scans start")
            gate.release(5)
            try await waitUntil("all scans end") { !scanner.isRunning }
            XCTAssertEqual(gate.started, 5)
            XCTAssertLessThanOrEqual(gate.maxActive, limit)
            XCTAssertLessThanOrEqual(scanner.maxConcurrentScans, limit)
        }
    }

    func testFolderSizeUpdatesAreBatchedForTheModelAndTheTable() async throws {
        let names = (0..<40).map { String(format: "folder%02d", $0) }
        let root = try folderSizeFixture(Dictionary(uniqueKeysWithValues: names.map { ($0, 1) }))
        var flushes: [@MainActor () -> Void] = []
        let scanner = FolderSizeColumnScanner()
        scanner.scheduleFlush = { _, flush in flushes.append(flush) }
        var published: [[String: FolderSizeColumnValue]] = []
        scanner.onPublish = { values, _ in published.append(values) }
        let entries = try names.map { try FileEntry(url: root.appendingPathComponent($0, isDirectory: true)) }

        scanner.start(entries.map { (id: $0.id, url: $0.url) }, concurrencyLimit: 2)
        XCTAssertEqual(published.count, 1, "Starting shows the queued folders at once")
        try await waitUntil("all scans end") { !scanner.isRunning }
        XCTAssertEqual(published.count, 1, "Finished scans wait for the next interval")
        XCTAssertEqual(flushes.count, 1, "One interval is scheduled at a time")
        flushes.removeFirst()()
        XCTAssertEqual(published.count, 2)
        let values = try XCTUnwrap(published.last)
        XCTAssertEqual(values.count, 40)
        XCTAssertTrue(values.values.allSatisfy { $0.isFinal && $0.logicalBytes == 1 })

        // The table reloads only the Size cells of the rows whose value changed.
        let makeView: ([String: FolderSizeColumnValue]) -> FileTableView = { sizes in
            FileTableView(entries: entries, panelID: .left, selection: .constant([]), showsParentRow: false,
                          parentRowSelected: false, quickSearchPreviewID: nil, isActive: true,
                          exportCapability: .localFilesystem, colorScheme: .light, onActivate: {}, onGoParent: {},
                          onParentSelection: { _ in }, onOpen: { _ in }, sortOrder: .nameAscending,
                          onSort: { _, _ in }, folderSizes: sizes)
        }
        let initial = makeView(published[0])
        let coordinator = initial.makeCoordinator()
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 2000))
        let table = FileTableView.ContextFileTableView(frame: scrollView.bounds)
        for key in FileSortKey.allCases { table.addTableColumn(NSTableColumn(identifier: .init(key.rawValue))) }
        table.dataSource = coordinator
        table.delegate = coordinator
        scrollView.documentView = table
        coordinator.tableView = table
        initial.updateScrollView(scrollView, coordinator: coordinator)
        let rowReloads = coordinator.rowReloadCount
        var partial = published[0]
        for name in names.prefix(3) { partial[root.appendingPathComponent(name).path] = values[root.appendingPathComponent(name).path] }
        makeView(partial).updateScrollView(scrollView, coordinator: coordinator)
        XCTAssertEqual(coordinator.rowReloadCount, rowReloads, "No full reload for new sizes")
        XCTAssertEqual(coordinator.folderSizeReloads, 1)
        XCTAssertEqual(coordinator.lastFolderSizeReloadRows, IndexSet(0..<3))
        let sizeColumn = try XCTUnwrap(table.tableColumns.first { $0.identifier.rawValue == FileSortKey.size.rawValue })
        let cell = try XCTUnwrap(coordinator.tableView(table, viewFor: sizeColumn, row: 0) as? FileTextTableCellView)
        XCTAssertEqual(cell.valueField.stringValue, FileEntry.formattedSize(1))
        let queued = try XCTUnwrap(coordinator.tableView(table, viewFor: sizeColumn, row: 5) as? FileTextTableCellView)
        XCTAssertEqual(queued.valueField.stringValue, FolderSizeColumnValue(status: .queued, logicalBytes: 0).displayText)
        XCTAssertEqual(queued.toolTip, L10n.string("folderSizes.note.queued"))
        makeView(partial).updateScrollView(scrollView, coordinator: coordinator)
        XCTAssertEqual(coordinator.folderSizeReloads, 1, "An unchanged batch reloads nothing")
    }

    // MARK: Nothing is kept

    func testFolderSizesAreNeverSaved() async throws {
        let root = try folderSizeFixture(["alpha": 3])
        let store = try isolatedTestDefaults()
        let defaults = store.defaults
        let suiteName = store.suiteName
        let model = try await folderSizeModel(at: root, defaults: defaults)
        model.performMenuCommand(.folderSizes)
        try await waitUntil("value") { model.leftPanel.folderSizes.count == 1 && !model.leftPanel.folderSizeScanner.isRunning }
        model.persistPanelSession()
        // The session is saved as JSON data; read it as text.
        let saved = (defaults.persistentDomain(forName: suiteName) ?? [:]).map { key, value in
            "\(key)=" + ((value as? Data).flatMap { String(data: $0, encoding: .utf8) } ?? String(describing: value))
        }.joined(separator: "\n").replacingOccurrences(of: "\\/", with: "/")
        XCTAssertTrue(saved.contains(root.lastPathComponent), "The session itself is saved")
        XCTAssertFalse(saved.contains(FileEntry.formattedSize(3)), saved)

        let restored = AppModel(previewService: InertPreviewService(), userDefaults: defaults)
        try await waitForPanel(restored.leftPanel)
        XCTAssertEqual(restored.leftPanel.directory.standardizedFileURL, root.standardizedFileURL)
        XCTAssertTrue(restored.leftPanel.folderSizes.isEmpty)
    }
}

/// Holds every scan in its first read until the test releases it, and counts the scans that exist
/// at the same time (an iterator lives exactly as long as its scan).
final class FolderSizeScanGate: @unchecked Sendable {
    private let lock = NSLock()
    private let permits = DispatchSemaphore(value: 0)
    private var startedCount = 0
    private var activeCount = 0
    private var maxActiveCount = 0
    private var nextCallCount = 0

    var started: Int { lock.withLock { startedCount } }
    var maxActive: Int { lock.withLock { maxActiveCount } }
    var nextCalls: Int { lock.withLock { nextCallCount } }

    func iterator(root: URL) -> any FolderSizeNodeIterator {
        lock.withLock {
            activeCount += 1
            maxActiveCount = max(maxActiveCount, activeCount)
        }
        return GatedFolderSizeIterator(gate: self, nodes: (1...3).map { .regularFile(root.appendingPathComponent("f\($0)"), 1) })
    }

    func release(_ count: Int) { for _ in 0..<count { permits.signal() } }

    func waitUntilStarted(_ count: Int) async throws {
        let deadline = ProcessInfo.processInfo.systemUptime + 5
        while started < count {
            guard ProcessInfo.processInfo.systemUptime < deadline else {
                throw FolderSizeScanGateTimeout(started: started, expected: count)
            }
            try await Task.sleep(for: .milliseconds(10))
        }
    }

    fileprivate func enter() {
        lock.withLock { startedCount += 1 }
        _ = permits.wait(timeout: .now() + 10)
    }

    fileprivate func countNext() { lock.withLock { nextCallCount += 1 } }
    fileprivate func end() { lock.withLock { activeCount -= 1 } }
}

private struct FolderSizeScanGateTimeout: Error {
    let started: Int
    let expected: Int
}

private final class GatedFolderSizeIterator: FolderSizeNodeIterator {
    private let gate: FolderSizeScanGate
    private var nodes: [FolderSizeNode]
    private var hasEntered = false

    init(gate: FolderSizeScanGate, nodes: [FolderSizeNode]) {
        self.gate = gate
        self.nodes = nodes
    }

    deinit { gate.end() }

    func next() -> FolderSizeNode? {
        if !hasEntered {
            hasEntered = true
            gate.enter()
        }
        gate.countNext()
        return nodes.isEmpty ? nil : nodes.removeFirst()
    }
}
