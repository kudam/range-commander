import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct TitlebarToolbarInstaller: NSViewRepresentable {
    let panel: PanelModel
    let model: AppModel
    let colorScheme: ColorScheme

    func makeCoordinator() -> Coordinator { Coordinator() }

    func makeNSView(context: Context) -> AccessoryAnchorView {
        let view = AccessoryAnchorView()
        view.onWindowChange = { [weak coordinator = context.coordinator] window in
            coordinator?.attach(to: window)
        }
        context.coordinator.update(panel: panel, model: model, colorScheme: colorScheme)
        return view
    }

    func updateNSView(_ view: AccessoryAnchorView, context: Context) {
        context.coordinator.update(panel: panel, model: model, colorScheme: colorScheme)
        if let window = view.window { context.coordinator.attach(to: window) }
    }

    final class Coordinator {
        private weak var window: NSWindow?
        private var accessory: NSTitlebarAccessoryViewController?
        private var hostingView: NSHostingView<AnyView>?
        private var observers: [NSObjectProtocol] = []
        private var toolbarContent: (CGFloat) -> AnyView = { _ in AnyView(EmptyView()) }

        func update(panel: PanelModel, model: AppModel, colorScheme: ColorScheme) {
            toolbarContent = { centerY in
                AnyView(NavigationToolbarContent(panel: panel, model: model, controlCenterY: centerY)
                    .environment(\.colorScheme, colorScheme))
            }
            updateAccessoryWidth()
        }

        func attach(to newWindow: NSWindow?) {
            guard let newWindow else { return }
            if window === newWindow {
                updateAccessoryWidth()
                return
            }

            detach()
            window = newWindow
            // The accessory owns this titlebar row. Keep the window's title
            // for system menus/accessibility without drawing it over controls.
            newWindow.titleVisibility = .hidden

            let controller = NSTitlebarAccessoryViewController()
            // The accessory takes the side the standard buttons leave free.
            controller.layoutAttribute = newWindow.windowTitlebarLayoutDirection == .rightToLeft ? .left : .right
            let hosting = NSHostingView(rootView: AnyView(toolbarContent(20).frame(width: 700, height: 40)))
            controller.view = hosting

            accessory = controller
            hostingView = hosting
            newWindow.addTitlebarAccessoryViewController(controller)

            let center = NotificationCenter.default
            for name in [NSWindow.didResizeNotification, NSWindow.didEnterFullScreenNotification, NSWindow.didExitFullScreenNotification] {
                observers.append(center.addObserver(forName: name, object: newWindow, queue: .main) { [weak self] _ in
                    self?.updateAccessoryWidth()
                })
            }
            updateAccessoryWidth()
        }

        private func updateAccessoryWidth() {
            guard let window, let hostingView else { return }
            // Reserve the entire standard-button group, including the zoom
            // button. The close button alone underestimates the occupied width.
            let buttonFrames = [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton]
                .compactMap { window.standardWindowButton($0) }
                .map { $0.convert($0.bounds, to: nil) }
            let width = Self.accessoryWidth(
                windowWidth: window.frame.width,
                buttonFrames: buttonFrames,
                buttonsOnRight: window.windowTitlebarLayoutDirection == .rightToLeft
            )
            // NSTitlebarAccessoryViewController sizes its accessory from the
            // NSView frame. Updating only SwiftUI's proposed frame leaves the
            // initial 700pt NSHostingView bounds in place and clips its content.
            hostingView.setFrameSize(NSSize(width: width, height: 40))
            // V16 search center is 1pt below the traffic-light centers. Convert
            // the native button position into this host's top-down coordinates;
            // the SVG's absolute y=18 includes the window's y=12 origin.
            let centerY: CGFloat
            if let button = window.standardWindowButton(.closeButton) {
                let nativeY = button.convert(button.bounds, to: hostingView).midY
                let topDownY = hostingView.isFlipped ? nativeY : hostingView.bounds.height - nativeY
                centerY = min(max(topDownY + 1, 14), 26)
            } else {
                centerY = 20
            }
            hostingView.rootView = AnyView(toolbarContent(centerY).frame(width: width, height: 40))
        }

        /// Width left for the accessory beside the standard window buttons,
        /// which sit at the right edge in a right-to-left session.
        static func accessoryWidth(windowWidth: CGFloat, buttonFrames: [CGRect], buttonsOnRight: Bool) -> CGFloat {
            let reserved: CGFloat
            if buttonsOnRight {
                reserved = windowWidth - (buttonFrames.map(\.minX).min() ?? windowWidth)
            } else {
                reserved = buttonFrames.map(\.maxX).max() ?? 0
            }
            return max(0, windowWidth - reserved - 16)
        }

        private func detach() {
            observers.forEach(NotificationCenter.default.removeObserver)
            observers.removeAll()
            if let window, let accessory,
               let index = window.titlebarAccessoryViewControllers.firstIndex(of: accessory) {
                window.removeTitlebarAccessoryViewController(at: index)
            }
            window = nil
            accessory = nil
            hostingView = nil
        }

        deinit { detach() }
    }
}

final class AccessoryAnchorView: NSView {
    var onWindowChange: ((NSWindow?) -> Void)?

    override func viewDidMoveToWindow() {
        super.viewDidMoveToWindow()
        onWindowChange?(window)
    }
}

private struct NavigationToolbarContent: View {
    let panel: PanelModel
    let model: AppModel
    let controlCenterY: CGFloat
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @AppStorage("showFunctionKeyBar") private var showFunctionKeyBar = true

    var body: some View {
        HStack(spacing: 0) {
            navigationControls
            if showFunctionKeyBar {
                newFileButton(iconOnly: true)
            }
            Spacer(minLength: 10)
            primaryActionsRow
            Spacer(minLength: 10)
            HStack(spacing: 9) {
                moreToolsMenu
            }
            // The accessory's own right edge aligns with the window edge. Keep
            // the controls comfortably inset from the window edge.
            .padding(.trailing, 13)
        }
        .padding(.horizontal, 10)
        // Padding participates in layout and hit testing; visual offsets do not.
        .frame(height: 28, alignment: .center)
        .padding(.top, controlCenterY - 14)
        .frame(height: 40, alignment: .top)
        .background(Color.clear)
    }

    private var navigationControls: some View {
        Group {
            Button { panel.goBack() } label: {
                Image(systemName: "chevron.backward").font(.system(size: 15))
            }
            .buttonStyle(GlassToolbarButtonStyle())
            .disabled(!panel.canGoBack)
            .help(L10n.string("navigation.back"))
            .accessibilityLabel(L10n.string("navigation.back"))
            .contextMenu { HistoryNavigationMenu(panel: panel, back: true) }

            Button { panel.goForward() } label: {
                Image(systemName: "chevron.forward").font(.system(size: 15))
            }
            .buttonStyle(GlassToolbarButtonStyle())
            .disabled(!panel.canGoForward)
            .help(L10n.string("navigation.forward"))
            .accessibilityLabel(L10n.string("navigation.forward"))
            .contextMenu { HistoryNavigationMenu(panel: panel, back: false) }

            Button { model.goHome() } label: {
                Image(systemName: "house").font(.system(size: 15))
            }
            .buttonStyle(GlassToolbarButtonStyle())
            .disabled(panel.isRemoteReadOnly)
            .help(L10n.string("navigation.home"))
            .accessibilityLabel(L10n.string("navigation.home"))

            Group {
                if panel.isLoading {
                    Button { panel.cancelLoading() } label: {
                        Image(systemName: "xmark.circle").font(.system(size: 15))
                    }
                    .help(L10n.string("navigation.cancelLoading"))
                } else if panel.permissionTarget != nil && !panel.needsTrashFullDiskAccess {
                    Button { Task { await model.requestAccess(for: panel) } } label: {
                        Image(systemName: "lock.open").font(.system(size: 15))
                    }
                    .help(L10n.string("navigation.allowFolderAccess"))
                    .accessibilityLabel(L10n.string("navigation.allowFolderAccess"))
                } else {
                    Button { panel.refreshListing() } label: {
                        Image(systemName: "arrow.clockwise").font(.system(size: 15))
                    }
                    .help(L10n.string("navigation.refreshPanel"))
                    .accessibilityLabel(L10n.string("navigation.refreshPanel"))
                    .disabled(panel.isBrowsingArchive)
                }
            }
            .buttonStyle(GlassToolbarButtonStyle())
        }
    }

    private var moreToolsMenu: some View {
        Menu {
                    Button(L10n.string("navigation.swap.action")) { model.performMenuCommand(.swapPanels) }
                        .disabled(!model.canSwapPanels)
                        .help(model.swapPanelsUnavailableReason ?? L10n.string("navigation.swap.help"))
                    if let reason = model.swapPanelsUnavailableReason {
                        Text(reason)
                    }
                    Button(L10n.string("navigation.otherPanel.action")) { model.performMenuCommand(.openInOtherPanel) }
                        .disabled(!model.canOpenFolderInOtherPanel)
                        .help(model.openFolderInOtherPanelUnavailableReason ?? L10n.string("navigation.otherPanel.help"))
                    if let reason = model.openFolderInOtherPanelUnavailableReason {
                        Text(reason)
                    }
                    Button(L10n.string("selectionMask.action")) { model.selectByMask() }
                        .disabled(!model.canSelectByMask)
                        .help(panel.selectionUnavailableReason ?? L10n.string("selectionMask.help"))
                    Button(L10n.string("selectionInvert.action")) { model.invertSelection() }
                        .disabled(!model.canInvertSelection)
                        .help(panel.selectionUnavailableReason ?? L10n.string("selectionInvert.help"))
                    Divider()
                    ConnectionsMenu(model: model)
                    Divider()

                    Button { model.performMenuCommand(.comparePanels) } label: {
                        Label(L10n.string("comparison.action"), systemImage: "arrow.left.arrow.right")
                    }
                    .disabled(!model.canStartFolderComparison)
                    .help(model.folderComparisonUnavailableReason ?? L10n.string("comparison.metadataDisclaimer"))
                    .accessibilityHint(model.folderComparisonUnavailableReason ?? L10n.string("comparison.metadataDisclaimer"))

                    Divider()

                    Button { model.previewSelection() } label: {
                        Label(L10n.string("action.viewer"), systemImage: "doc.text.magnifyingglass")
                    }
                    .disabled((panel.isBrowsingArchive ? panel.visibleArchiveSelection.count != 1 : panel.selectedEntries.isEmpty))

                    Menu(L10n.string("menu.archive")) {
                        ArchiveMenuItems(panel: panel, model: model)
                    }
        } label: {
            Image(systemName: "ellipsis")
                .font(.system(size: 15))
                .frame(width: 28, height: 20)
                .background(GlassPalette.field(for: colorScheme), in: RoundedRectangle(cornerRadius: 6))
                .overlay(RoundedRectangle(cornerRadius: 6).strokeBorder(GlassPalette.hairline(for: colorScheme, contrast: contrast), lineWidth: 0.6))
                .frame(width: 28, height: 28)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .help(L10n.string("navigation.moreTools"))
        .accessibilityLabel(L10n.string("navigation.moreTools"))
    }

    private var destinationName: String {
        model.inactive.directory.lastPathComponent.isEmpty ? "/" : model.inactive.directory.lastPathComponent
    }

    private var hasSelection: Bool { !panel.selectedEntries.isEmpty }

    private var primaryActionsRow: some View {
        HStack(spacing: 8) {
            if !showFunctionKeyBar {
            Button { model.performFileCommand(.copy) } label: {
                Text(L10n.string(panel.isBrowsingArchive ? "toolbar.extract" : "toolbar.copy")).font(.system(size: 15, weight: .medium))
            }
            .buttonStyle(GlassToolbarButtonStyle())
            .accessibilityLabel(panel.isBrowsingArchive ? L10n.string("archive.selected.extract") : L10n.string("action.copy", destinationName))
            .help(model.fileCommandDisabledReason(.copy) ?? (panel.isBrowsingArchive ? (model.archiveExtractionUnavailableReason ?? L10n.string("archive.selected.help"))
                : (model.inactive.isFTPRemote ? L10n.string("ftp.upload.help") : L10n.string("help.copy", model.inactive.directory.path))))
            .disabled(!model.canInvokeCopySelection)

            Button { model.performFileCommand(.move) } label: {
                Text(L10n.string("toolbar.move")).font(.system(size: 15, weight: .medium))
            }
            .buttonStyle(GlassToolbarButtonStyle())
            .accessibilityLabel(L10n.string("action.move", destinationName))
            .help(model.fileCommandDisabledReason(.move) ?? L10n.string("help.move", model.inactive.directory.path))
            .disabled(!hasSelection || !model.canMoveSelection || !model.canAcceptFileOperationInput)

            Button { model.openSingleRenameSheet() } label: {
                Text(L10n.string("toolbar.rename")).font(.system(size: 15, weight: .medium))
            }
            .buttonStyle(GlassToolbarButtonStyle())
            .help(panel.isBrowsingArchive ? L10n.string("archive.panel.unavailable") : L10n.string("action.rename"))
            .accessibilityLabel(L10n.string("action.rename"))
            .disabled(!model.canRenameActiveSelection)

            Button(role: .destructive) { model.requestTrash() } label: {
                Text(L10n.string(panel.isFTPRemote || panel.isSFTPRemote ? "ftp.delete.confirmAction" : "toolbar.trash")).font(.system(size: 15, weight: .medium))
            }
            .buttonStyle(GlassToolbarButtonStyle())
            .help(model.fileCommandDisabledReason(.trash) ?? L10n.string(panel.isFTPRemote || panel.isSFTPRemote ? "remote.mutation.noUndo" : "action.trash.key"))
            .accessibilityLabel(L10n.string(panel.isFTPRemote || panel.isSFTPRemote ? "ftp.delete.confirmAction" : "action.trash.key"))
            .disabled(!hasSelection || !model.canDeleteActiveSelection)

            Button { model.openNewFolderSheet() } label: {
                Text(L10n.string("toolbar.newFolder")).font(.system(size: 15, weight: .medium))
            }
            .buttonStyle(GlassToolbarButtonStyle())
            .help(panel.isBrowsingArchive ? L10n.string("archive.panel.unavailable") : L10n.string("action.newFolder.key"))
            .accessibilityLabel(L10n.string("action.newFolder.key"))
            .disabled(!model.canCreateDirectoryInActivePanel)

            }

            if !showFunctionKeyBar {
                newFileButton(iconOnly: false)
            }
        }
    }

    private func newFileButton(iconOnly: Bool) -> some View {
        Button {
            if let panelID = model.panelID(containing: panel.id) {
                model.openNewFileSheet(in: panel, panelID: panelID)
            }
        } label: {
            if iconOnly {
                Image(systemName: "doc.badge.plus").font(.system(size: 15))
            } else {
                Text(L10n.string("toolbar.newFile")).font(.system(size: 15, weight: .medium))
            }
        }
        .buttonStyle(GlassToolbarButtonStyle())
        .help(L10n.string("action.newFile"))
        .accessibilityLabel(L10n.string("action.newFile"))
        .disabled(!model.canCreateNewFile(in: panel))
    }

}

/// Shared by the menu bar and toolbar so archive availability cannot drift.
struct ArchiveMenuItems: View {
    let panel: PanelModel
    let model: AppModel
    var usesMenuShortcut = false

    var body: some View {
        let testDisabledReason = model.archiveTestUnavailableReason(in: panel)
        if panel.isBrowsingArchive {
            Button(L10n.string("archive.navigation.close")) { panel.leaveArchive() }
            Divider()
        }
        Button(L10n.string("action.createArchive")) { model.createArchive() }
            .disabled(panel.selectedEntries.isEmpty || !model.canMutateActivePanel)
        Button(L10n.string("action.extractArchive")) { model.extractArchiveSelection() }
            .disabled(panel.selectedEntries.isEmpty || !model.canMutateActivePanel)
        if usesMenuShortcut {
            MenuCommandButton(model: model, command: .testArchive,
                              help: testDisabledReason ?? L10n.string("archive.test.help"))
        } else {
            Button(L10n.string("action.testArchive")) { model.testArchiveSelection(in: panel) }
                .disabled(model.hasBlockingModalPresentation || testDisabledReason != nil)
                .help(testDisabledReason ?? L10n.string("archive.test.help"))
        }
    }
}


struct HistoryNavigationMenu: View {
    let panel: PanelModel
    let back: Bool
    @State private var availability: [Int: Bool] = [:]

    var body: some View {
        let entries = back ? panel.backHistoryMenu : panel.forwardHistoryMenu
        ForEach(Array(entries.enumerated()), id: \.offset) { index, address in
            Button(address.path) { panel.navigateHistory(back: back, count: index + 1) }
                .disabled(availability[index] != true)
        }
        .task {
            let remote = panel.isRemoteReadOnly
            var result: [Int: Bool] = [:]
            for (index, address) in entries.enumerated() {
                if remote || MountedVolumeTable.isPossiblyNetwork(address.directoryURL) {
                    // Unknown network availability is checked only on explicit navigation.
                    result[index] = true
                } else {
                    result[index] = (try? await BoundedFileSystemWork.localMetadata.run {
                        Self.existsWithoutFollowingLinks(address)
                    }) ?? false
                }
            }
            availability = result
        }
    }

    // Resolve each symlink ourselves, checking the kernel mount snapshot before
    // touching the next component. Network targets remain unknown, not probed.
    nonisolated static func existsWithoutFollowingLinks(_ address: PanelNavigationAddress) -> Bool {
        let url: URL
        switch address {
        case .directory(let directory): url = directory
        case .archive(let archive, _): url = archive
        }
        var remaining = url.standardizedFileURL.pathComponents.filter { $0 != "/" }
        var resolved = "/"
        var links = 0
        while !remaining.isEmpty {
            let component = remaining.removeFirst()
            let candidate = (resolved as NSString).appendingPathComponent(component)
            if MountedVolumeTable.isPossiblyNetwork(URL(fileURLWithPath: candidate)) { return true }
            var info = stat()
            guard lstat(candidate, &info) == 0 else { return false }
            guard info.st_mode & S_IFMT == S_IFLNK else {
                resolved = candidate
                continue
            }
            links += 1
            guard links <= 40 else { return false }
            var buffer = [CChar](repeating: 0, count: Int(PATH_MAX) + 1)
            let length = readlink(candidate, &buffer, Int(PATH_MAX))
            guard length > 0, length < Int(PATH_MAX) else { return false }
            buffer[length] = 0
            let destination = String(cString: buffer)
            var components = destination.hasPrefix("/") ? [] : (resolved as NSString).pathComponents.filter { $0 != "/" }
            for part in destination.split(separator: "/") {
                if part == "." { continue }
                if part == ".." { if !components.isEmpty { components.removeLast() } }
                else { components.append(String(part)) }
            }
            remaining = components + remaining
            resolved = "/"
        }
        return true
    }
}
