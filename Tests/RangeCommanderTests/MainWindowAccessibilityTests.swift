@preconcurrency import AppKit
import Foundation
import KeyboardShortcuts
import SwiftUI
import XCTest
@testable import RangeCommander

/// #199: keyboard-only and VoiceOver access to the main window. No test sends mouse or drag
/// events, ejects a real volume or reads the owner's settings.
@MainActor
final class MainWindowAccessibilityTests: XCTestCase {
    private let english = Locale(identifier: "en")
    private let czech = Locale(identifier: "cs")

    private func isolatedModel(volumeUnmounter: @escaping VolumeUnmounter = { _ in
        throw NSError(domain: "MainWindowAccessibilityTests", code: 1)
    }) -> AppModel {
        let defaults = try! isolatedTestDefaults().defaults
        return AppModel(userDefaults: defaults, volumeUnmounter: volumeUnmounter)
    }

    private func temporaryDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.resolvingSymlinksInPath()
            .appendingPathComponent("MainWindowAccessibilityTests-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        addTeardownBlock { try? FileManager.default.removeItem(at: url) }
        return url
    }

    private func wait(_ description: String, _ predicate: () -> Bool) async throws {
        for _ in 0..<400 {
            if predicate() { return }
            try await Task.sleep(nanoseconds: 5_000_000)
        }
        XCTFail("Timed out waiting for \(description)")
    }

    // MARK: Transfers commands

    func testPauseAndCancelAreCustomizableCommandsWithFreeDefaults() throws {
        _ = NSApplication.shared
        let commands = AppShortcuts.Command.allCases
        XCTAssertTrue(commands.contains(.pauseTransfer))
        XCTAssertTrue(commands.contains(.cancelTransfer))
        XCTAssertEqual(AppShortcuts.Command.pauseTransfer.defaultShortcut, .init(.p, modifiers: [.command, .option]))
        XCTAssertEqual(AppShortcuts.Command.cancelTransfer.defaultShortcut, .init(.period, modifiers: .command))
        let defaults = commands.compactMap(\.defaultShortcut)
        XCTAssertEqual(Set(defaults).count, defaults.count, "Every default key is unique")
        // The only fixed key in the menus is Move Here (⌥⌘V).
        XCTAssertFalse(defaults.contains(.init(.v, modifiers: [.command, .option])))
        for command in [AppShortcuts.Command.pauseTransfer, .cancelTransfer] {
            let defaultShortcut = try XCTUnwrap(command.defaultShortcut)
            XCTAssertNotNil(defaultShortcut.toSwiftUI)
            XCTAssertEqual(AppShortcuts.shared.validate(defaultShortcut, for: command), .allow,
                           "\(command) can be recorded again with its default key")
            XCTAssertFalse(AppShortcuts.contextAllows(command, textInputFocused: true, terminalFocused: false, modalPresented: false),
                           "Text fields keep ⌘. and their other keys")
            XCTAssertFalse(AppShortcuts.contextAllows(command, textInputFocused: false, terminalFocused: false, modalPresented: true),
                           "Dialogs keep ⌘. as their own Cancel")
            XCTAssertFalse(AppShortcuts.contextAllows(command, textInputFocused: false, terminalFocused: true, modalPresented: false))
            XCTAssertTrue(AppShortcuts.contextAllows(command, textInputFocused: false, terminalFocused: false, modalPresented: false))
        }
        let grouped = ShortcutSettingsGroups.all.flatMap(\.commands)
        XCTAssertEqual(Set(grouped), Set(commands), "Settings lists every command")
        XCTAssertEqual(grouped.count, commands.count, "Settings lists every command once")
        XCTAssertEqual(ShortcutSettingsGroups.all.first { $0.commands.contains(.pauseTransfer) }?.key, "transfers")
        XCTAssertEqual(L10n.string("settings.shortcuts.group.transfers", locale: czech), "Přenosy")
        XCTAssertEqual(L10n.string("transfers.menu.cancel", locale: english), "Cancel Operation")
        XCTAssertEqual(L10n.string("transfers.menu.cancel", locale: czech), "Zrušit operaci")
    }

    func testPauseAndCancelMenuItemsFollowTheirAssignments() {
        _ = NSApplication.shared
        let registry = AppShortcuts.shared
        let saved = AppShortcuts.Command.allCases.map { ($0, registry.shortcut($0)) }
        defer { for (command, shortcut) in saved { KeyboardShortcuts.setShortcut(shortcut, for: command.name) } }
        registry.restoreDefaults()
        let menu = NSMenu()
        let pause = NSMenuItem(title: L10n.string("transfers.menu.pause"), action: nil, keyEquivalent: "")
        let resume = NSMenuItem(title: L10n.string("transfers.menu.resume"), action: nil, keyEquivalent: "")
        let cancel = NSMenuItem(title: L10n.string("transfers.menu.cancel"), action: nil, keyEquivalent: "")
        let dialogCancel = NSMenuItem(title: L10n.string("dialog.cancel"), action: nil, keyEquivalent: "")
        [pause, resume, cancel, dialogCancel].forEach(menu.addItem)
        registry.bindMenuItems(in: menu)
        XCTAssertEqual(pause.keyEquivalent, "p")
        XCTAssertEqual(pause.keyEquivalentModifierMask, [.command, .option])
        XCTAssertEqual(resume.keyEquivalent, "p", "Pause and Resume are one command")
        XCTAssertEqual(cancel.keyEquivalent, ".")
        XCTAssertEqual(cancel.keyEquivalentModifierMask, .command)
        XCTAssertEqual(dialogCancel.keyEquivalent, "", "Other Cancel items never take the command's key")
    }

    func testPauseIsAvailableExactlyWhenTheStripShowsItsButton() {
        let model = isolatedModel()
        XCTAssertNil(model.transferPausePhase)
        model.mutationState = MutationState(id: UUID(), progress: MutationProgress(kind: .copy, completed: 0, total: 1))
        XCTAssertNil(model.transferPausePhase, "Operations without a pause control show no Pause button")
        model.mutationState?.transferPause = .running
        XCTAssertEqual(model.transferPausePhase, .running)
        XCTAssertEqual(model.transferPauseMenuTitleKey, "transfers.menu.pause")
        model.mutationState?.transferPause = .paused
        XCTAssertEqual(model.transferPauseMenuTitleKey, "transfers.menu.resume")
        model.mutationState?.transferPause = .pausing
        XCTAssertEqual(model.transferPauseMenuTitleKey, "transfers.menu.resume")
        model.mutationState?.isCancelling = true
        XCTAssertNil(model.transferPausePhase, "A cancelling operation hides Pause")
    }

    func testCancelCommandUsesTheStripsCancelActionsInTheirOrder() {
        let model = isolatedModel()
        XCTAssertNil(model.currentTransferCancelTarget)
        XCTAssertFalse(model.cancelCurrentTransfer())

        // Every target at once: the menu follows the strip's order, top to bottom.
        model.mutationState = MutationState(id: UUID(), progress: MutationProgress(kind: .copy, completed: 0, total: 1))
        model.isPreparingPermanentDelete = true
        let deletion = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        defer { deletion.cancel() }
        model.permanentDeleteTask = deletion
        model.permanentDeleteProgress = PermanentDeleteProgress(total: 3, completed: 1)
        let download = Task<Void, Never> { try? await Task.sleep(for: .seconds(30)) }
        defer { download.cancel() }
        model.ftpDownloadTask = download
        model.isFTPDownloadBusy = true
        XCTAssertEqual(TransferCancelTarget.allCases, [.mutation, .permanentDeletePreparation, .permanentDelete, .ftpDownload])

        XCTAssertEqual(model.currentTransferCancelTarget, .mutation)
        XCTAssertTrue(model.cancelCurrentTransfer())
        XCTAssertEqual(model.mutationState?.isCancelling, true, "cancelMutation ran")
        XCTAssertFalse(model.canCancelTransfer(.mutation), "The strip disables Cancel while cancelling")

        XCTAssertEqual(model.currentTransferCancelTarget, .permanentDeletePreparation)
        XCTAssertTrue(model.cancelCurrentTransfer())
        XCTAssertFalse(model.isPreparingPermanentDelete, "cancelPermanentDeletePreparation ran")

        XCTAssertEqual(model.currentTransferCancelTarget, .permanentDelete)
        XCTAssertTrue(model.cancelCurrentTransfer())
        XCTAssertEqual(model.permanentDeleteProgress?.isCancelling, true, "cancelPermanentDelete ran")
        XCTAssertTrue(deletion.isCancelled)

        XCTAssertEqual(model.currentTransferCancelTarget, .ftpDownload)
        XCTAssertTrue(model.cancelCurrentTransfer())
        XCTAssertTrue(download.isCancelled, "cancelFTPDownload ran")
    }

    func testCancelCommandRespectsTheStripsDisabledStatesAndSkipsTheQueue() {
        let model = isolatedModel()
        model.mutationState = MutationState(id: UUID(), progress: MutationProgress(kind: .copy, completed: 0, total: 1), isFinishing: true)
        XCTAssertFalse(model.canCancelTransfer(.mutation), "Finishing operations cannot be cancelled")
        XCTAssertNil(model.currentTransferCancelTarget)
        XCTAssertFalse(model.cancelCurrentTransfer())
        XCTAssertEqual(model.mutationState?.isCancelling, false)

        model.mutationState = nil
        model.permanentDeleteProgress = PermanentDeleteProgress(total: 2, completed: 0, isCancelling: true)
        XCTAssertNil(model.currentTransferCancelTarget)

        model.permanentDeleteProgress = nil
        model.queuedFileOperations = [QueuedFileOperation(kind: .copy, sources: [URL(fileURLWithPath: "/tmp/a")],
                                                          targetDirectory: URL(fileURLWithPath: "/tmp/b"))]
        XCTAssertNil(model.currentTransferCancelTarget, "Waiting operations are not cancelled by the command")
        XCTAssertFalse(model.cancelCurrentTransfer())
        XCTAssertEqual(model.queuedFileOperations.count, 1)
    }

    // MARK: Go menu

    private func volumeStore(places: [LocalVolume], volumes: [MountedVolume], ejectable: Set<String>) -> LocalVolumeStore {
        var loader = LocalVolumeLoader()
        loader.mounts = { volumes }
        loader.localMetadata = { mount in
            LocalVolumeCandidate(url: mount.url, name: mount.url.lastPathComponent, isLocal: true,
                                 isEjectable: ejectable.contains(mount.url.path))
        }
        return LocalVolumeStore(loader: loader, loadPlaces: { places })
    }

    func testGoMenuListsPlacesAndVolumesFromTheBarsStore() async throws {
        let home = try temporaryDirectory()
        let disk = try temporaryDirectory()
        let system = try temporaryDirectory()
        let places = [LocalVolume(url: home, name: "Home", symbol: "house")]
        let store = volumeStore(places: places, volumes: [
            MountedVolume(url: system, source: "/dev/disk1", isLocal: true),
            MountedVolume(url: disk, source: "/dev/disk2", isLocal: true)
        ], ejectable: [disk.path])
        XCTAssertTrue(PlacesAndVolumesMenuContent(store: store, ejectingVolumeIDs: []).isEmpty,
                      "The menu reads the loaded snapshot and loads nothing itself")
        await store.reload()

        var content = PlacesAndVolumesMenuContent(store: store, ejectingVolumeIDs: [])
        XCTAssertEqual(content.places.map(\.title), ["Home"])
        XCTAssertEqual(Set(content.volumes.map(\.volume.id)), [system.standardizedFileURL.path, disk.standardizedFileURL.path])
        XCTAssertTrue(content.volumes.allSatisfy(\.isEnabled))
        XCTAssertEqual(content.ejectable.map(\.volume.id), [disk.standardizedFileURL.path], "Eject appears where the bar offers it")
        XCTAssertEqual(content.ejectable.map(\.title), [L10n.string("volume.eject", disk.lastPathComponent)])
        XCTAssertEqual(content.ejectable.map(\.isEnabled), [true])

        content = PlacesAndVolumesMenuContent(store: store, ejectingVolumeIDs: [disk.standardizedFileURL.path])
        XCTAssertEqual(content.ejectable.map(\.isEnabled), [false], "A running eject cannot be requested again")

        let unavailable = LocalVolume(url: disk, name: "Gone", availability: .unavailable)
        XCTAssertFalse(PlacesAndVolumesMenuContent(places: [], volumes: [unavailable], ejectingVolumeIDs: []).volumes[0].isEnabled,
                       "Unavailable volumes are disabled like their bar buttons")
        XCTAssertEqual(L10n.string("menu.go.places", locale: czech), "Místa")
        XCTAssertEqual(L10n.string("menu.go.volumes", locale: english), "Disks")
    }

    func testGoMenuOpensAVolumeInTheActivePanel() async throws {
        let model = isolatedModel()
        let first = try temporaryDirectory()
        let disk = try temporaryDirectory()
        model.rightPanel.navigate(to: first)
        model.activate(.right, requestFocus: false)
        model.openVolumeFromMenu(LocalVolume(url: disk, name: "Disk"))
        try await wait("navigation") { model.rightPanel.directory == disk.standardizedFileURL && !model.rightPanel.isLoading }
        XCTAssertEqual(model.activePanel, .right)
        XCTAssertNotEqual(model.leftPanel.directory, disk.standardizedFileURL)
    }

    func testGoMenuNetworkNavigationIsDroppedWhenTheActiveTabChanges() async throws {
        let model = isolatedModel()
        let start = try temporaryDirectory()
        let share = try temporaryDirectory()
        var loader = LocalVolumeLoader()
        loader.networkProbe = { _ in Thread.sleep(forTimeInterval: 0.2) }
        model.volumeStore = LocalVolumeStore(loader: loader, loadPlaces: { [] })
        model.rightPanel.navigate(to: start)
        try await wait("first load") { !model.rightPanel.isLoading }
        model.activate(.right, requestFocus: false)
        let original = model.rightPanel

        model.openVolumeFromMenu(LocalVolume(url: share, name: "Share", isNetwork: true))
        model.createTab(in: .right)
        await model.volumeMenuNavigationTask?.value
        XCTAssertEqual(original.directory, start.standardizedFileURL,
                       "Like the bar, a tab switch drops a pending network navigation")

        model.openVolumeFromMenu(LocalVolume(url: share, name: "Share", isNetwork: true))
        await model.volumeMenuNavigationTask?.value
        try await wait("network navigation") { model.rightPanel.directory == share.standardizedFileURL }
    }

    // MARK: File list labels

    private func tableView(entries: [FileEntry], panelID: PanelID, isActive: Bool, label: String) -> FileTableView {
        FileTableView(
            entries: entries, panelID: panelID, selection: .constant([]), showsParentRow: false,
            parentRowSelected: false, quickSearchPreviewID: nil, isActive: isActive,
            exportCapability: .localFilesystem, colorScheme: .light, onActivate: {}, onGoParent: {},
            onParentSelection: { _ in }, onOpen: { _ in }, sortOrder: .nameAscending, onSort: { _, _ in },
            panelAccessibilityLabel: label
        )
    }

    func testPanelLabelsNameTheSideFolderAndActiveStateInBothLanguages() {
        XCTAssertEqual(PanelAccessibility.label(panelID: .left, location: "Documents", isActive: true, locale: english),
                       "Left panel, Documents, active")
        XCTAssertEqual(PanelAccessibility.label(panelID: .right, location: "Documents", isActive: false, locale: english),
                       "Right panel, Documents, inactive")
        XCTAssertEqual(PanelAccessibility.label(panelID: .left, location: "Dokumenty", isActive: false, locale: czech),
                       "Levý panel, Dokumenty, neaktivní")
        XCTAssertEqual(PanelAccessibility.label(panelID: .right, location: "Dokumenty", isActive: true, locale: czech),
                       "Pravý panel, Dokumenty, aktivní")
    }

    func testPanelLocationNamesCoverLocalRootsArchivesAndRemoteFolders() async throws {
        let directory = try temporaryDirectory()
        let panel = PanelModel(directory: directory)
        XCTAssertEqual(panel.accessibilityLocationName, directory.lastPathComponent)
        XCTAssertEqual(PanelModel.accessibilityLocationName(for: .directory(URL(fileURLWithPath: "/")), remoteLabel: nil),
                       PanelPathRoot.startupVolumeName)
        XCTAssertEqual(PanelModel.accessibilityLocationName(for: .archive(URL(fileURLWithPath: "/tmp/set.zip"), []), remoteLabel: nil), "set.zip")
        XCTAssertEqual(PanelModel.accessibilityLocationName(for: .archive(URL(fileURLWithPath: "/tmp/set.zip"), ["docs", "old"]), remoteLabel: nil), "old")
        XCTAssertEqual(PanelModel.accessibilityLocationName(for: .directory(URL(string: "sftp://host.example/srv/www")!), remoteLabel: "host.example"), "www")
        XCTAssertEqual(PanelModel.accessibilityLocationName(for: .directory(URL(string: "ftp://host.example/")!), remoteLabel: "host.example"), "host.example")
    }

    func testFileTableAndIconGridExposeAndUpdateTheirPanelLabel() throws {
        _ = NSApplication.shared
        let view = tableView(entries: [], panelID: .left, isActive: true, label: "Left panel, A, active")
        let coordinator = view.makeCoordinator()
        let scrollView = NSScrollView(frame: NSRect(x: 0, y: 0, width: 400, height: 200))
        let table = FileTableView.ContextFileTableView(frame: scrollView.bounds)
        table.dataSource = coordinator
        table.delegate = coordinator
        scrollView.documentView = table
        coordinator.tableView = table
        view.updateScrollView(scrollView, coordinator: coordinator)
        XCTAssertEqual(table.accessibilityLabel(), "Left panel, A, active")
        tableView(entries: [], panelID: .left, isActive: false, label: "Left panel, B, inactive")
            .updateScrollView(scrollView, coordinator: coordinator)
        XCTAssertEqual(table.accessibilityLabel(), "Left panel, B, inactive", "Navigation and activation update the label")

        let configuration = tableView(entries: [], panelID: .right, isActive: true, label: "Right panel, C, active")
        let grid = FileIconGridView.Coordinator(configuration)
        let collection = FileIconGridView.CollectionView(frame: NSRect(x: 0, y: 0, width: 380, height: 400))
        grid.collection = collection
        collection.owner = grid
        collection.collectionViewLayout = NSCollectionViewFlowLayout()
        collection.register(FileIconGridView.IconItem.self, forItemWithIdentifier: FileIconGridView.IconItem.identifier)
        collection.dataSource = grid
        grid.update(configuration)
        XCTAssertEqual(collection.accessibilityLabel(), "Right panel, C, active")
        grid.update(tableView(entries: [], panelID: .right, isActive: false, label: "Right panel, D, inactive"))
        XCTAssertEqual(collection.accessibilityLabel(), "Right panel, D, inactive")
    }

    // MARK: Live filter

    func testLiveFilterAnnouncesOnlyAChangedHighlight() async throws {
        let directory = try temporaryDirectory()
        for name in ["alpha.txt", "alpine.txt", "beta.txt"] {
            try Data().write(to: directory.appendingPathComponent(name))
        }
        let panel = PanelModel(directory: directory)
        var announcements: [String] = []
        panel.quickSearchAnnouncer = { announcements.append($0) }
        try await wait("panel load") { !panel.isLoading && panel.entries.count == 3 }

        panel.openQuickSearch()
        panel.quickSearchQuery = "al"
        XCTAssertEqual(announcements, [L10n.string("quickSearch.announcement", "alpha.txt")])
        panel.quickSearchQuery = "alp"
        XCTAssertEqual(announcements.count, 1, "The highlight did not change, so nothing is repeated")
        panel.moveQuickSearchPreview(by: 1)
        XCTAssertEqual(announcements.last, L10n.string("quickSearch.announcement", "alpine.txt"))
        panel.quickSearchQuery = "zzz"
        XCTAssertEqual(announcements.count, 2, "Losing the highlight announces no name")
        panel.quickSearchQuery = "beta"
        XCTAssertEqual(announcements.last, L10n.string("quickSearch.announcement", "beta.txt"))
        XCTAssertEqual(L10n.string("quickSearch.announcement", locale: czech, "a.txt"), "Zvýrazněno: a.txt")
    }

    func testSelectingARowMovesTheHighlightWithoutRepeatingAndLaterChangesAreAnnounced() async throws {
        let directory = try temporaryDirectory()
        for name in ["alpha.txt", "alpine.txt"] {
            try Data().write(to: directory.appendingPathComponent(name))
        }
        let panel = PanelModel(directory: directory)
        var announcements: [String] = []
        panel.quickSearchAnnouncer = { announcements.append($0) }
        try await wait("panel load") { !panel.isLoading && panel.entries.count == 2 }
        let alpine = try XCTUnwrap(panel.entries.first { $0.name == "alpine.txt" })

        panel.openQuickSearch()
        panel.quickSearchQuery = "al"
        XCTAssertEqual(announcements, [L10n.string("quickSearch.announcement", "alpha.txt")])
        panel.focusQuickSearchEntry(alpine.id)
        XCTAssertEqual(panel.quickSearchPreviewID, alpine.id)
        XCTAssertEqual(announcements.count, 1, "VoiceOver reads the row the user selected itself")
        panel.quickSearchQuery = "alp"
        XCTAssertEqual(panel.quickSearchPreviewID, panel.entries.first { $0.name == "alpha.txt" }?.id)
        XCTAssertEqual(announcements, [L10n.string("quickSearch.announcement", "alpha.txt"),
                                       L10n.string("quickSearch.announcement", "alpha.txt")],
                       "Typing moves the highlight back to alpha, which is a change to announce")
    }

    // MARK: Image names (#246)

    private struct AccessibilityItem { let role: String; let label: String }

    /// SwiftUI creates its accessibility elements only for an assistive client, so the test
    /// asks for them the way VoiceOver does and turns that off again afterwards. The window
    /// is never shown and gets no events.
    private func hostForAccessibility(_ view: some View, size: NSSize) -> NSView {
        _ = NSApplication.shared
        setEnhancedUserInterface(true)
        let hosting = NSHostingView(rootView: view)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size), styleMask: [.titled],
                              backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.contentView = hosting
        addTeardownBlock { @MainActor in
            self.setEnhancedUserInterface(false)
            window.contentView = nil
        }
        hosting.layoutSubtreeIfNeeded()
        RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.3))
        return hosting
    }

    private func setEnhancedUserInterface(_ enabled: Bool) {
        // The attribute has no typed setter; the selector avoids the deprecated declaration.
        _ = NSApp.perform(NSSelectorFromString("accessibilitySetValue:forAttribute:"),
                          with: NSNumber(value: enabled), with: "AXEnhancedUserInterface")
    }

    /// SwiftUI's elements do not all declare `NSAccessibilityProtocol`, so they are read by selector.
    private func accessibilityItems(in element: NSObject) -> [AccessibilityItem] {
        func value(_ name: String) -> Any? {
            let selector = NSSelectorFromString(name)
            guard element.responds(to: selector) else { return nil }
            return element.perform(selector)?.takeUnretainedValue()
        }
        let item = AccessibilityItem(role: value("accessibilityRole") as? String ?? "",
                                     label: value("accessibilityLabel") as? String ?? "")
        let children = value("accessibilityChildren") as? [NSObject] ?? []
        return [item] + children.flatMap { accessibilityItems(in: $0) }
    }

    private func imageLabels(in view: NSView) -> [String] {
        accessibilityItems(in: view).filter { $0.role == NSAccessibility.Role.image.rawValue }.map(\.label)
    }

    func testTransferOutcomeNamesInBothLanguages() {
        let expected: [(CompletedTransferOutcome, String, String)] = [
            (.completed, "Completed", "Dokončeno"), (.cancelled, "Cancelled", "Zrušeno"), (.failed, "Failed", "Selhalo"),
        ]
        for (outcome, englishName, czechName) in expected {
            XCTAssertEqual(L10n.string(outcome.accessibilityLabelKey, locale: english), englishName)
            XCTAssertEqual(L10n.string(outcome.accessibilityLabelKey, locale: czech), czechName)
            XCTAssertEqual(outcome.accessibilityLabel, L10n.string(outcome.accessibilityLabelKey))
        }
    }

    func testTransfersNameStatusImagesByOutcomeAndHideDecorativeIcons() throws {
        let model = isolatedModel()
        let outcomes: [CompletedTransferOutcome] = [.completed, .cancelled, .failed]
        model.completedTransfers = outcomes.map {
            CompletedTransfer(id: UUID(), title: "Copy", detail: "a — b", outcome: $0, completedAt: Date())
        }
        // The active operation and a queued one each show a kind icon beside the kind's name.
        model.mutationState = MutationState(id: UUID(), progress: MutationProgress(kind: .copy, completed: 0, total: 1))
        let folder = try temporaryDirectory()
        model.queuedFileOperations = [QueuedFileOperation(kind: .move, sources: [folder.appendingPathComponent("a")],
                                                          targetDirectory: folder)]
        let hosting = hostForAccessibility(
            TransferStatusStrip(model: model, isExpanded: .constant(true), maxHeight: 800, openTerminal: {}),
            size: NSSize(width: 900, height: 800))
        XCTAssertEqual(imageLabels(in: hosting), outcomes.map(\.accessibilityLabel),
                       "Only the status images are exposed, each named by its outcome")
    }

    func testCollapsedTransfersBarNamesTheLastResultByOutcome() {
        let model = isolatedModel()
        model.completedTransfers = [CompletedTransfer(id: UUID(), title: "Test", detail: "summary", outcome: .failed,
                                                      completedAt: Date(), kind: .archiveTest)]
        let hosting = hostForAccessibility(
            TransferStatusStrip(model: model, isExpanded: .constant(false), maxHeight: 800, openTerminal: {}),
            size: NSSize(width: 900, height: 60))
        let buttons = accessibilityItems(in: hosting).filter { $0.role == NSAccessibility.Role.button.rawValue }
        let toggle = buttons.first { $0.label.hasPrefix(L10n.string("transfers.title")) }
        XCTAssertEqual(toggle?.label.contains(CompletedTransferOutcome.failed.accessibilityLabel), true,
                       "The bar's button reads the result's outcome: \(buttons.map(\.label))")
    }

    func testPathSeparatorsAreHiddenFromAccessibility() async throws {
        // The test reads the symbol's automatic name in the current language first.
        let chevron = hostForAccessibility(Image(systemName: "chevron.right"), size: NSSize(width: 40, height: 40))
        let automaticName = try XCTUnwrap(imageLabels(in: chevron).first)
        XCTAssertFalse(automaticName.isEmpty)

        let folder = try temporaryDirectory().appendingPathComponent("alpha/beta", isDirectory: true)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let defaults = try isolatedTestDefaults().defaults
        defaults.set(folder.path, forKey: "RangeCommander.panel.left.path")
        defaults.set(folder.path, forKey: "RangeCommander.panel.right.path")
        let model = AppModel(userDefaults: defaults)
        let hosting = hostForAccessibility(MainView().environment(model).defaultAppStorage(defaults),
                                           size: NSSize(width: 1400, height: 700))
        try await wait("both path bars") {
            accessibilityItems(in: hosting).filter { $0.role == NSAccessibility.Role.button.rawValue && $0.label == "alpha" }.count == 2
        }
        XCTAssertFalse(imageLabels(in: hosting).contains(automaticName),
                       "No path separator is read as \(automaticName)")

        // Quick View still hides the panel behind it.
        model.toggleQuickView()
        try await wait("the right panel hidden behind Quick View") {
            accessibilityItems(in: hosting).filter { $0.role == NSAccessibility.Role.table.rawValue }.count == 1
        }
        XCTAssertEqual(accessibilityItems(in: hosting).filter { $0.label == "alpha" }.count, 1)
    }

    // MARK: Increase Contrast

    func testDefaultOutlinesAndHairlinesAreUnchanged() {
        for scheme in [ColorScheme.light, .dark] {
            XCTAssertEqual(GlassPalette.hairline(for: scheme, contrast: .standard), GlassPalette.hairline(for: scheme))
            XCTAssertEqual(GlassPalette.paneOutline(isActive: true, for: scheme, contrast: .standard, differentiateWithoutColor: false),
                           PaneOutlineStyle(color: GlassPalette.activeOutline(for: scheme), lineWidth: 1.05))
            XCTAssertEqual(GlassPalette.paneOutline(isActive: false, for: scheme, contrast: .standard, differentiateWithoutColor: false),
                           PaneOutlineStyle(color: GlassPalette.hairline(for: scheme), lineWidth: 0.7))
            XCTAssertEqual(GlassPalette.activeTabOutlineWidth(contrast: .standard, differentiateWithoutColor: false), 1.05)
        }
    }

    func testIncreaseContrastStrengthensLinesAndMarksTheActivePanelByWidth() {
        for scheme in [ColorScheme.light, .dark] {
            XCTAssertGreaterThanOrEqual(GlassPalette.hairlineOpacity(for: scheme, contrast: .increased), 0.5)
            XCTAssertLessThanOrEqual(GlassPalette.hairlineOpacity(for: scheme, contrast: .standard), 0.22)
            XCTAssertNotEqual(GlassPalette.hairline(for: scheme, contrast: .increased), GlassPalette.hairline(for: scheme))
            for (contrast, differentiate) in [(ColorSchemeContrast.increased, false), (.standard, true), (.increased, true)] {
                let active = GlassPalette.paneOutline(isActive: true, for: scheme, contrast: contrast, differentiateWithoutColor: differentiate)
                let inactive = GlassPalette.paneOutline(isActive: false, for: scheme, contrast: contrast, differentiateWithoutColor: differentiate)
                // Half of the stroke is clipped by the pane, so 3 pt shows as 1.5 pt.
                XCTAssertGreaterThanOrEqual(active.lineWidth, 3)
                XCTAssertGreaterThanOrEqual(active.lineWidth, inactive.lineWidth * 3, "Width alone tells the panels apart")
                XCTAssertGreaterThan(GlassPalette.activeTabOutlineWidth(contrast: contrast, differentiateWithoutColor: differentiate), 1.05)
            }
        }
    }
}
