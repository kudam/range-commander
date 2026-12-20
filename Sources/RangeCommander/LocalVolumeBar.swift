import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

/// One passive snapshot for every bar in the window, independent of its layout.
@MainActor @Observable
final class LocalVolumeStore {
    private(set) var volumes: [LocalVolume] = []
    private(set) var places: [LocalVolume] = []
    private let loader: LocalVolumeLoader
    private let loadPlaces: @Sendable () async -> [LocalVolume]
    @ObservationIgnored private var reloadTask: Task<([LocalVolume], [LocalVolume]), Never>?

    init(loader: LocalVolumeLoader = LocalVolumeLoader(),
         loadPlaces: @escaping @Sendable () async -> [LocalVolume] = { await LocalVolumeStore.defaultPlaces() }) {
        self.loader = loader
        self.loadPlaces = loadPlaces
    }

    func reload() async {
        if let reloadTask {
            _ = await reloadTask.value
            return
        }
        let task = Task { [loader, loadPlaces] in
            async let places = loadPlaces()
            let volumes = await loader.load()
            return await (places, volumes)
        }
        reloadTask = task
        let snapshot = await task.value
        places = snapshot.0
        volumes = snapshot.1
        reloadTask = nil
    }

    func availabilityForUserNavigation(to volume: LocalVolume) async -> VolumeAvailability {
        let availability = await loader.availabilityForUserNavigation(to: volume)
        if let index = volumes.firstIndex(where: { $0.id == volume.id }) {
            volumes[index].availability = availability
        }
        return availability
    }

    /// Opens a Places or volume entry in a panel, as the bar does. A network volume is first
    /// probed off the main actor; the caller cancels the returned task when it is superseded,
    /// or says through `isStillTarget` whether the panel is still the one to navigate.
    func open(_ volume: LocalVolume, in panel: PanelModel,
              isStillTarget: @escaping @MainActor (PanelModel) -> Bool = { _ in true }) -> Task<Void, Never>? {
        guard volume.isNetwork else { panel.navigate(to: volume.url); return nil }
        let address = panel.currentNavigationAddress
        return Task { [weak panel] in
            let availability = await self.availabilityForUserNavigation(to: volume)
            guard !Task.isCancelled, let panel, panel.currentNavigationAddress == address,
                  isStillTarget(panel) else { return }
            if availability == .available { panel.navigate(to: volume.url) }
        }
    }

    nonisolated private static func defaultPlaces() async -> [LocalVolume] {
        let home = await FolderPermissionStore.userHomeDirectory
        let cloud = home.appendingPathComponent("Library/Mobile Documents/com~apple~CloudDocs", isDirectory: true)
        let places = try? await BoundedFileSystemWork.localMetadata.run {
            let trash = try? FileManager.default.url(for: .trashDirectory, in: .userDomainMask, appropriateFor: nil, create: false)
            return LocalVolumeCatalog.places(home: home, cloud: FileManager.default.fileExists(atPath: cloud.path) ? cloud : nil, trash: trash)
        }
        return places ?? LocalVolumeCatalog.places(home: home, cloud: nil, trash: nil)
    }
}

struct SharedVolumeBar: View {
    let appModel: AppModel
    let store: LocalVolumeStore

    var body: some View {
        let target = appModel.activePanel
        HStack(alignment: .top, spacing: 8) {
            Label(L10n.string(target == .left ? "panel.left" : "panel.right"),
                  systemImage: target == .left ? "arrow.left" : "arrow.right")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.primary)
                .padding(.horizontal, 8)
                .frame(height: 24)
                .background(.regularMaterial, in: Capsule())
                .help(L10n.string("volume.activePanel.help"))
            LocalVolumeBar(panel: appModel.active, appModel: appModel, store: store,
                           onActivate: { appModel.activate(target) },
                           onDetachRemote: { appModel.disconnectRemote(from: target) })
        }
        .padding(.horizontal, 6)
    }
}

struct LocalVolumeBar: View {
    let panel: PanelModel
    let appModel: AppModel
    let store: LocalVolumeStore
    let onActivate: () -> Void
    let onDetachRemote: () -> Void
    @State private var navigationTask: Task<Void, Never>?
    @AppStorage("singleRowPlacesAndVolumes") private var singleRowPlacesAndVolumes = false

    var body: some View {
        VStack(spacing: 0) {
            row(store.places + (singleRowPlacesAndVolumes ? store.volumes : []), showRemote: true)
            if !singleRowPlacesAndVolumes {
                row(store.volumes, showRemote: false)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .onChange(of: panel.id) { _, _ in navigationTask?.cancel() }
        .onDisappear { navigationTask?.cancel() }
    }

    private func row(_ items: [LocalVolume], showRemote: Bool) -> some View {
        OverflowRow {
            HStack(spacing: 5) {
                if showRemote && panel.isRemoteReadOnly {
                    Button {
                        onActivate()
                        onDetachRemote()
                    } label: {
                        Label(panel.remoteLabel ?? L10n.string("remote.location"), systemImage: "network")
                    }
                    .buttonStyle(.borderless)
                }
                ForEach(items) { volume in volumeButton(volume) }
            }
            .padding(.leading, 1)
            .padding(.trailing, 8)
        }
        .frame(height: 24, alignment: .leading)
        .frame(maxWidth: .infinity, alignment: .leading)
    }

    private func volumeButton(_ volume: LocalVolume) -> some View {
        HStack(spacing: 2) {
            Button {
                onActivate()
                if panel.isRemoteReadOnly { onDetachRemote() }
                openVolume(volume)
            } label: {
                Label(volume.displayName, systemImage: volume.displaySymbol)
                    .lineLimit(1)
                    .font(.system(size: 12.25, weight: .medium))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 3)
                    .background(Capsule().fill(.ultraThinMaterial))
            }
            .buttonStyle(.borderless)
            .disabled(!volume.canNavigate)
            .help(volume.helpText)
            .accessibilityLabel(L10n.string("volume.goTo", volume.displayName))
            if appModel.ejectingVolumeIDs.contains(volume.id) {
                ProgressView()
                    .controlSize(.mini)
                    .help(L10n.string("volume.ejecting", volume.name))
                    .accessibilityLabel(L10n.string("volume.ejecting", volume.name))
            } else if volume.canEject {
                Button {
                    appModel.ejectVolume(volume)
                } label: { Image(systemName: "eject") }
                .buttonStyle(.borderless)
                .help(L10n.string("volume.eject", volume.name))
                .accessibilityLabel(L10n.string("volume.eject", volume.name))
            }
        }
    }

    private func openVolume(_ volume: LocalVolume) {
        navigationTask?.cancel()
        navigationTask = store.open(volume, in: panel)
    }
}

/// The Go menu's copy of the bar: the same snapshot, the same availability and the same Eject
/// buttons, without any file-system access of its own.
struct PlacesAndVolumesMenuContent {
    struct Entry: Identifiable {
        let volume: LocalVolume
        let title: String
        let isEnabled: Bool
        var id: String { volume.id }
    }

    let places: [Entry]
    let volumes: [Entry]
    let ejectable: [Entry]

    init(places: [LocalVolume], volumes: [LocalVolume], ejectingVolumeIDs: Set<String>) {
        self.places = places.map { Entry(volume: $0, title: $0.displayName, isEnabled: $0.canNavigate) }
        self.volumes = volumes.map { Entry(volume: $0, title: $0.displayName, isEnabled: $0.canNavigate) }
        ejectable = volumes.filter(\.canEject).map {
            Entry(volume: $0, title: L10n.string("volume.eject", $0.name), isEnabled: !ejectingVolumeIDs.contains($0.id))
        }
    }

    @MainActor
    init(store: LocalVolumeStore, ejectingVolumeIDs: Set<String>) {
        self.init(places: store.places, volumes: store.volumes, ejectingVolumeIDs: ejectingVolumeIDs)
    }

    var isEmpty: Bool { places.isEmpty && volumes.isEmpty }
}


private struct OverflowRow<Content: View>: View {
    @ViewBuilder let content: Content
    @State private var hiddenEdges: Edge.Set = []

    var body: some View {
        ScrollView(.horizontal, showsIndicators: false) {
            content
        }
        .onScrollGeometryChange(for: Edge.Set.self) { geometry in
            var edges: Edge.Set = []
            if geometry.contentOffset.x > geometry.contentInsets.leading + 1 { edges.insert(.leading) }
            if geometry.visibleRect.maxX < geometry.contentSize.width - 1 { edges.insert(.trailing) }
            return edges
        } action: { _, edges in
            hiddenEdges = edges
        }
        .overlay(alignment: .leading) {
            if hiddenEdges.contains(.leading) { cue("chevron.backward") }
        }
        .overlay(alignment: .trailing) {
            if hiddenEdges.contains(.trailing) { cue("chevron.forward") }
        }
    }

    private func cue(_ symbol: String) -> some View {
        Image(systemName: symbol)
            .font(.system(size: 10, weight: .bold))
            .padding(3)
            .background(.regularMaterial, in: Capsule())
            .allowsHitTesting(false)
            .accessibilityHidden(true)
    }
}

/// Each menu targets its own panel; the shortcut belongs only to the active pane.
struct PanelQuickAccessMenu: View {
    let model: AppModel
    let panel: PanelModel
    @ObservedObject private var favorites: FavoriteFolders
    let panelID: PanelID
    let isActive: Bool

    init(model: AppModel, panel: PanelModel, panelID: PanelID, isActive: Bool) {
        self.model = model
        self.panel = panel
        self.favorites = model.favoriteFolders
        self.panelID = panelID
        self.isActive = isActive
    }

    var body: some View {
        QuickAccessPopUpButton(
            model: model, panel: panel, panelID: panelID,
            favorites: favorites.folders, isActive: isActive
        )
        .frame(width: 32, height: 21)
    }
}

/// SwiftUI Menu's shortcut does not expand the menu on macOS. Invoke the native
/// pull-down button instead, using the same control for mouse and keyboard input.
private struct QuickAccessPopUpButton: NSViewRepresentable {
    let model: AppModel
    let panel: PanelModel
    let panelID: PanelID
    let favorites: [FavoriteFolder]
    let isActive: Bool

    func makeCoordinator() -> Coordinator { Coordinator(parent: self) }

    func makeNSView(context: Context) -> NSPopUpButton {
        let button = NSPopUpButton(frame: .zero, pullsDown: true)
        button.isBordered = false
        button.controlSize = .small
        button.setAccessibilityLabel(L10n.string("quickAccess.title"))
        button.toolTip = L10n.string("quickAccess.help")
        context.coordinator.button = button
        context.coordinator.installShortcut()
        context.coordinator.configureMenu()
        return button
    }

    func updateNSView(_ button: NSPopUpButton, context: Context) {
        // The menu is rebuilt in menuNeedsUpdate(_:) when it opens, by click or ⌘D.
        context.coordinator.parent = self
    }

    static func dismantleNSView(_ button: NSPopUpButton, coordinator: Coordinator) {
        coordinator.removeShortcut()
    }

    @MainActor
    final class Coordinator: NSObject, NSMenuDelegate {
        var parent: QuickAccessPopUpButton
        weak var button: NSPopUpButton?
        private var eventMonitor: Any?
        private var actions: [Int: () -> Void] = [:]

        init(parent: QuickAccessPopUpButton) { self.parent = parent }

        func installShortcut() {
            eventMonitor = NSEvent.addLocalMonitorForEvents(matching: .keyDown) { [weak self] event in
                guard event.charactersIgnoringModifiers?.lowercased() == "d",
                      event.modifierFlags.intersection([.command, .option, .control, .shift]) == .command else { return event }
                // Return only a Sendable decision across the actor boundary;
                // the native event remains in the monitor's synchronous callback.
                let handled = MainActor.assumeIsolated {
                    guard let self, self.canOpenFromKeyboard else { return false }
                    // Open after key dispatch so native menu tracking does not
                    // reenter the window's current key-event delivery.
                    DispatchQueue.main.async { [weak self] in
                        guard let self, self.canOpenFromKeyboard else { return }
                        self.button?.performClick(nil)
                    }
                    return true
                }
                return handled ? nil : event
            }
        }

        private var canOpenFromKeyboard: Bool {
            guard parent.isActive,
                  parent.model.activePanel == parent.panelID,
                  parent.model.active === parent.panel,
                  let window = button?.window,
                  window === NSApp.keyWindow,
                  window.sheetParent == nil,
                  NSApp.modalWindow == nil,
                  !parent.model.hasBlockingModalPresentation else { return false }
            return !TerminalUtilityState.ownsResponder(window.firstResponder)
        }

        func removeShortcut() {
            if let eventMonitor { NSEvent.removeMonitor(eventMonitor) }
            eventMonitor = nil
        }

        func menuNeedsUpdate(_ menu: NSMenu) {
            configureMenu(menu)
        }

        func configureMenu(_ existingMenu: NSMenu? = nil) {
            guard let button else { return }
            actions.removeAll()
            let menu = existingMenu ?? NSMenu()
            menu.removeAllItems()
            menu.delegate = self
            menu.autoenablesItems = false
            let title = NSMenuItem(title: "", action: nil, keyEquivalent: "")
            title.image = NSImage(systemSymbolName: "star", accessibilityDescription: L10n.string("quickAccess.title"))
            menu.addItem(title)
            let model = parent.model
            let panel = parent.panel
            let panelID = parent.panelID
            let local = !panel.isRemoteReadOnly
            addLabel(L10n.string("favorites.title"), to: menu)
            if model.favoriteFolders.folders.isEmpty {
                addLabel(L10n.string("favorites.empty"), to: menu)
            } else {
                for favorite in model.favoriteFolders.folders {
                    addAction("\(favorite.name) — \(favorite.path)", enabled: local, to: menu) {
                        guard !panel.isRemoteReadOnly else { return }
                        model.openFavorite(favorite, in: panelID)
                    }
                }
            }
            addAction(L10n.string("favorites.addCurrent"), enabled: local && !panel.isBrowsingArchive, to: menu) {
                model.addFavorite(for: panelID)
            }
            if local && !panel.isBrowsingArchive,
               let favorite = model.favoriteFolders.folders.first(where: { $0.path == panel.directory.standardizedFileURL.path }) {
                addAction(L10n.string("favorites.remove", favorite.name), enabled: true, to: menu) {
                    model.removeFavorite(favorite)
                }
            }
            menu.addItem(.separator())
            addLabel(L10n.string("quickAccess.recent"), to: menu)
            if panel.recentLocalDirectories.isEmpty {
                addLabel(L10n.string("quickAccess.recentEmpty"), to: menu)
            } else {
                for directory in panel.recentLocalDirectories {
                    addAction(directory.path, enabled: local, to: menu) {
                        guard !panel.isRemoteReadOnly else { return }
                        model.activate(panelID)
                        panel.navigate(to: directory)
                    }
                }
            }
            if !local { addLabel(L10n.string("quickAccess.localOnly"), to: menu) }
            if button.menu !== menu { button.menu = menu }
        }

        private func addLabel(_ title: String, to menu: NSMenu) {
            let item = NSMenuItem(title: title, action: nil, keyEquivalent: "")
            item.isEnabled = false
            menu.addItem(item)
        }

        private func addAction(_ title: String, enabled: Bool, to menu: NSMenu, action: @escaping () -> Void) {
            let item = NSMenuItem(title: title, action: #selector(chooseDestination(_:)), keyEquivalent: "")
            item.tag = actions.count
            actions[item.tag] = action
            item.target = self
            item.isEnabled = enabled
            menu.addItem(item)
        }

        @objc private func chooseDestination(_ sender: NSMenuItem) {
            actions[sender.tag]?()
        }
    }
}

enum VolumeAvailability: Sendable {
    case available, unavailable, unknown
}

struct LocalVolumeCandidate: Sendable {
    let url: URL
    let name: String?
    let isLocal: Bool?
    var isEjectable: Bool = false
    var isRemovable: Bool = false
    var availability: VolumeAvailability = .available
}

enum LocalVolumeCatalog {
    static func places(home: URL, cloud: URL?, trash: URL?) -> [LocalVolume] {
        var result = [LocalVolume(url: home, name: L10n.string("volume.home"), symbol: "house")]
        if let cloud { result.append(LocalVolume(url: cloud, name: "iCloud Drive", symbol: "icloud")) }
        if let trash { result.append(LocalVolume(url: trash, name: L10n.string("volume.trash"), symbol: "trash")) }
        return result
    }

    static func catalog(_ candidates: [LocalVolumeCandidate],
                        startupVolumeName: String = PanelPathRoot.startupVolumeName) -> [LocalVolume] {
        var unique: [String: LocalVolume] = [:]
        for candidate in candidates {
            let normalized = candidate.url.standardizedFileURL
            let fallbackName = normalized.path == "/" ? startupVolumeName : normalized.lastPathComponent
            let name = candidate.name.flatMap { $0.isEmpty ? nil : $0 } ?? fallbackName

            // A false volumeIsLocal value identifies network volumes such as SMB.
            // They are mounted volumes too, so keep them in the drive bar.
            unique[normalized.path] = LocalVolume(url: normalized, name: name, canEject: candidate.isEjectable || candidate.isRemovable || candidate.isLocal == false, availability: candidate.availability, isNetwork: candidate.isLocal == false)
        }

        return unique.values.sorted { lhs, rhs in
            if lhs.url.path == "/" { return true }
            if rhs.url.path == "/" { return false }
            return lhs.name.localizedStandardCompare(rhs.name) == .orderedAscending
        }
    }
}

struct LocalVolume: Identifiable, Sendable {
    let url: URL
    let name: String
    var canEject: Bool = false
    var availability: VolumeAvailability = .available
    var isNetwork = false

    var symbol: String = "externaldrive"

    // A permission prompt can outlive the bounded probe. Allow an explicit retry
    // without requiring a mount notification or another app activation first.
    var canNavigate: Bool { isNetwork || availability != .unavailable }

    var displayName: String {
        switch availability {
        case .available: name
        case .unavailable: L10n.string("volume.unavailableNamed", name)
        case .unknown: name
        }
    }

    var displaySymbol: String {
        if availability == .unavailable { return "exclamationmark.triangle" }
        return isNetwork ? "network" : symbol
    }

    var helpText: String {
        switch availability {
        case .available: url.path
        case .unavailable: L10n.string("volume.unavailable")
        case .unknown: L10n.string("volume.unknown")
        }
    }

    var id: String { url.path }
}
