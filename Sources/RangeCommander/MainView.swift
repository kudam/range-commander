import AppKit
import SwiftUI
import UniformTypeIdentifiers

struct MainView: View {
    @Environment(AppModel.self) private var model
    @Environment(\.colorScheme) private var colorScheme
    @State private var isTransferDetailsExpanded = false
    @StateObject private var utility = TerminalUtilityState()
    @State private var volumeReloadID = UUID()
    @AppStorage("sharedPlacesAndVolumes") private var sharedPlacesAndVolumes = true
    @AppStorage("showFunctionKeyBar") private var showFunctionKeyBar = true
    @AppStorage(PaneSplitLayout.storageKey) private var paneSplitRatio = PaneSplitLayout.defaultRatio

    var body: some View {
        @Bindable var model = model
        GeometryReader { geometry in
        VStack(spacing: 8) {
            if sharedPlacesAndVolumes {
                SharedVolumeBar(appModel: model, store: model.volumeStore)
            }
            DualPaneSplitView(ratio: $paneSplitRatio) {
                let isQuickView = model.quickViewPanelID == .left
                VStack(spacing: 0) {
                    FilePanelView(
                        panel: model.activePanel(for: .left),
                        appModel: model,
                        volumeStore: model.volumeStore,
                        showsVolumeBar: !sharedPlacesAndVolumes,
                        panelID: .left,
                        tabs: model.tabs(for: .left),
                        isActive: model.activePanel == .left,
                        onActivate: { model.activate(.left) },
                        onOpen: model.open,
                        onRequestAccess: { Task { await model.requestAccess(for: model.leftPanel) } },
                        onDetachRemote: { model.disconnectRemote(from: .left) },
                        onSelectTab: { model.activateTab($0, in: .left) },
                        onNewTab: { model.createTab(in: .left) },
                        onCloseTab: { _ = model.closeTab($0, in: .left) },
                        onPreviousTab: { model.cycleTab(in: .left, by: -1) },
                        onNextTab: { model.cycleTab(in: .left, by: 1) },
                        onQuickLook: { model.quickLookSelection(in: .left) },
                        isFTPDownloadBusy: model.isFTPDownloadBusy(for:)
                    )
                    .id(model.activePanel(for: .left).id)
                }
                .opacity(isQuickView ? 0 : 1)
                .allowsHitTesting(!isQuickView)
                // An explicit `false` would expose everything inside marked hidden (#246).
                .accessibilityHidden(true, isEnabled: isQuickView)
                .overlay {
                    if isQuickView {
                        QuickViewPanel(model: model, onActivate: { model.activate(.left) })
                    }
                }
                .padding(.vertical, 5)
                .padding(.leading, 5)
            } right: {
                let isQuickView = model.quickViewPanelID == .right
                VStack(spacing: 0) {
                    FilePanelView(
                        panel: model.activePanel(for: .right),
                        appModel: model,
                        volumeStore: model.volumeStore,
                        showsVolumeBar: !sharedPlacesAndVolumes,
                        panelID: .right,
                        tabs: model.tabs(for: .right),
                        isActive: model.activePanel == .right,
                        onActivate: { model.activate(.right) },
                        onOpen: model.open,
                        onRequestAccess: { Task { await model.requestAccess(for: model.rightPanel) } },
                        onDetachRemote: { model.disconnectRemote(from: .right) },
                        onSelectTab: { model.activateTab($0, in: .right) },
                        onNewTab: { model.createTab(in: .right) },
                        onCloseTab: { _ = model.closeTab($0, in: .right) },
                        onPreviousTab: { model.cycleTab(in: .right, by: -1) },
                        onNextTab: { model.cycleTab(in: .right, by: 1) },
                        onQuickLook: { model.quickLookSelection(in: .right) },
                        isFTPDownloadBusy: model.isFTPDownloadBusy(for:)
                    )
                    .id(model.activePanel(for: .right).id)
                }
                .opacity(isQuickView ? 0 : 1)
                .allowsHitTesting(!isQuickView)
                // An explicit `false` would expose everything inside marked hidden (#246).
                .accessibilityHidden(true, isEnabled: isQuickView)
                .overlay {
                    if isQuickView {
                        QuickViewPanel(model: model, onActivate: { model.activate(.right) })
                    }
                }
                .padding(.vertical, 5)
                .padding(.trailing, 5)
            }
            .padding(.horizontal, 1)
            .padding(.vertical, 2)

            RemoteEditStrip(model: model)
            transferDock(maxHeight: max(32, geometry.size.height * 0.3 - 22))
                .fixedSize(horizontal: false, vertical: true)
            if showFunctionKeyBar {
                FunctionKeyBar(model: model)
            }
        }
        }
        .padding(.horizontal, 11)
        .padding(.vertical, 7)
        .onReceive(NotificationCenter.default.publisher(for: .toggleTerminal)) { _ in toggleTerminal() }
        .task(id: volumeReloadID) { await model.volumeStore.reload() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didMountNotification)) { _ in volumeReloadID = UUID() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didUnmountNotification)) { _ in volumeReloadID = UUID() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didRenameVolumeNotification)) { _ in volumeReloadID = UUID() }
        .onReceive(NSWorkspace.shared.notificationCenter.publisher(for: NSWorkspace.didWakeNotification)) { _ in volumeReloadID = UUID() }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in volumeReloadID = UUID() }
        .background {
            DesktopWindowBackdrop()
                .overlay(GlassPalette.canvasTint(for: colorScheme))
            .ignoresSafeArea()
        }
        .overlay(alignment: .topLeading) {
            TitlebarToolbarInstaller(panel: model.active, model: model, colorScheme: colorScheme)
                .frame(width: 0, height: 0)
                .allowsHitTesting(false)
        }
        .background(KeyEventBridge { event in
            Self.handleKeyEvent(event, model: model, keyWindow: NSApp.keyWindow, toggleTerminal: toggleTerminal)
        })
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.willTerminateNotification)) { _ in
            model.previewService.close()
        }
        .sheet(isPresented: $model.showBatchRenameSheet) {
            BatchRenameSheet(
                sources: model.renameSources,
                service: model.renameService,
                applyPlan: model.applyRename,
                onApplied: model.renameApplied
            )
        }
        .sheet(isPresented: $model.showSingleRenameSheet) {
            if let source = model.singleRenameSource {
                SingleRenameSheet(
                    source: source,
                    service: model.renameService,
                    applyPlan: model.applyRename,
                    onApplied: model.renameApplied
                )
            }
        }
        .sheet(isPresented: $model.showSearchSheet, onDismiss: model.searchSheetDidDismiss) {
            SearchSheet(
                root: model.active.directory,
                service: model.searchService,
                includeHidden: model.showHiddenLocalFiles,
                onOpen: model.openSearchResult
            )
        }
        .sheet(isPresented: $model.showNewFolderSheet) {
            NewFolderSheet(isRemote: model.canMutateFTPActivePanel) { name in model.createNewFolder(named: name) }
        }
        .sheet(isPresented: $model.showNewFileSheet, onDismiss: model.cancelNewFileSheet) {
            NewFileSheet { name in model.createNewFile(named: name) }
        }
        .sheet(isPresented: $model.showSymbolicLinkSheet, onDismiss: model.cancelSymbolicLinkSheet) {
            if let target = model.symbolicLinkTarget {
                SymbolicLinkSheet(defaultName: target.defaultName, source: target.source.path,
                                  destination: target.directory.path) { name in model.createSymbolicLink(named: name) }
            }
        }
        .sheet(isPresented: $model.showSMBConnectionSheet) {
            SMBConnectionSheet(
                recentServers: model.recentSMBServers,
                isConnecting: model.smbIsConnecting,
                statusMessage: model.smbStatusMessage,
                onConnect: model.connectSMB(address:),
                onRetry: model.retrySMBConnection,
                onCancel: model.cancelSMBConnection
            )
        }
        .sheet(isPresented: $model.showFTPManagerSheet) {
            FTPConnectionManagerView(
                panelLocation: model.active.ftpRemoteLocation,
                model: model.ftpManager,
                localDestination: { model.active.directory },
                onDownloaded: { model.active.load() }
            )
        }
        .sheet(isPresented: $model.showSFTPManagerSheet) {
            SFTPConnectionManagerView(panelLocation: model.active.sftpRemoteLocation,
                                      panelIsConnected: model.active.isSFTPConnected, model: model.sftpManager)
        }
        .modifier(ViewerWindowLauncherModifier(model: model))
        .confirmationDialog(
            L10n.string("dialog.trash.title"),
            isPresented: $model.showTrashConfirmation,
            titleVisibility: .visible
        ) {
            Button(L10n.string("action.moveToTrash"), role: .destructive) { model.confirmTrash() }
            Button(L10n.string("dialog.cancel"), role: .cancel) { model.cancelTrashConfirmation() }
        } message: {
            if let summary = model.localTrashConfirmationSummary {
                Text(summary.message)
            }
        }
        .confirmationDialog(L10n.string("delete.permanent.title"), isPresented: $model.showPermanentDeleteConfirmation,
                           titleVisibility: .visible) {
            Button(L10n.string("delete.permanent.action"), role: .destructive) { model.confirmPermanentDelete() }
            Button(L10n.string("dialog.cancel"), role: .cancel) { model.cancelPermanentDeleteConfirmation() }
        } message: {
            if let summary = model.permanentDeleteConfirmationSummary {
                Text(summary.permanentDeleteMessage + "\n\n" + L10n.string("delete.permanent.warning"))
            }
        }
        .alert(L10n.string("dialog.operationFailed"), isPresented: $model.isErrorAlertPresented) {
            Button("OK", role: .cancel) { model.presentError(nil) }
        } message: {
            Text(model.errorMessage ?? L10n.string("error.unknown"))
        }
        .sheet(isPresented: $model.isMirrorRecoveryPresented) {
            if let journal = model.mirrorRecoveryJournal {
                VStack(alignment: .leading, spacing: 12) {
                    Text(L10n.string("folderMirror.recoveryTitle")).font(.headline)
                    Text(L10n.string("folderMirror.recoveryMessage", journal.destinationRoot.lastPathComponent))
                    Text(journal.destinationRoot.path).textSelection(.enabled)
                    Text(L10n.string("folderMirror.recoveryStaging"))
                    Text(journal.stagingRoot.path).textSelection(.enabled)
                    Text(L10n.string("folderMirror.recoveryDiscardExplanation"))
                    HStack {
                        Button(L10n.string("folderMirror.recoveryLater"), action: model.deferMirrorRecovery)
                        Button(L10n.string("folderMirror.recoveryDiscard"), action: model.discardMirrorRecovery)
                        Button(L10n.string("folderMirror.recoveryRollback"), role: .destructive, action: model.rollbackMirrorRecovery)
                    }
                }.padding().frame(minWidth: 500)
            }
        }
        .modifier(ReplacedOriginalsSheetModifier(model: model))
        .sheet(item: $model.folderComparisonPresentation, onDismiss: model.folderComparisonSheetDidDismiss) { presentation in
            FolderComparisonSheet(
                presentation: presentation,
                onCancel: model.cancelFolderComparison,
                onClose: model.dismissFolderComparison,
                onBeginCopy: model.beginFolderCopy,
                onBeginUpdate: model.beginFolderUpdate,
                onBeginMirror: model.beginFolderMirror,
                onChooseCopyDirection: model.chooseFolderCopyDirection,
                onConfirmCopy: model.confirmFolderCopyPlan,
                onCancelCopy: model.cancelFolderCopyFlow,
                onCopyRow: model.beginFolderRowCopy,
                onPreviewSelection: model.beginFolderSelectionCopy,
                onRefresh: model.refreshFolderComparison,
                canChangeOptions: model.canChangeFolderComparisonOptions,
                onSetOptions: { model.setFolderComparisonOptions(includeHiddenEntries: $0, compareFileContents: $1) }
            )
        }
        .sheet(item: $model.fileContentComparisonPresentation, onDismiss: model.fileContentComparisonSheetDidDismiss) { presentation in
            FileContentComparisonSheet(
                presentation: presentation,
                onCancel: model.cancelFileContentComparison,
                onClose: model.dismissFileContentComparison
            )
        }
        .sheet(item: $model.folderSizePresentation, onDismiss: model.dismissFolderSize) { presentation in
            FolderSizeSheet(
                presentation: presentation,
                onCancel: model.cancelFolderSize,
                onClose: model.dismissFolderSize
            )
        }
        .sheet(item: $model.checksumPresentation) { presentation in
            FileChecksumSheet(presentation: presentation) { model.checksumPresentation = nil }
        }
        .sheet(item: $model.itemInformationPresentation, onDismiss: model.dismissItemInformation) { presentation in
            ItemInformationSheet(presentation: presentation, onClose: model.dismissItemInformation,
                                 onEditPermissions: MountedVolumeTable.isPossiblyNetwork(presentation.url) ? nil : {
                model.makePermissionEditor(urls: [presentation.url])
            })
        }
        .sheet(item: $model.permissionEditorPresentation) { editor in
            PermissionEditorSheet(editor: editor) { model.permissionEditorPresentation = nil }
        }
    }

    @MainActor
    static func handleKeyEvent(
        _ event: NSEvent,
        model: AppModel,
        keyWindow: NSWindow?,
        toggleTerminal: () -> Void
    ) -> Bool {
        guard let keyWindow,
              !model.hasBlockingModalPresentation,
              NSApp.modalWindow == nil,
              keyWindow.sheetParent == nil else {
            return false
        }
        if TerminalUtilityState.ownsResponder(keyWindow.firstResponder) {
            if AppShortcuts.shared.command(for: event) == .toggleTerminal { toggleTerminal(); return true }
            return false
        }
        // Let the real responder own Space; never also feed it into name filtering.
        if LiveFilterKeyRouting.defersSpaceToResponder(keyCode: event.keyCode, characters: event.characters) {
            return false
        }
        if let command = AppShortcuts.shared.command(for: event) {
            let textFocused = keyWindow.firstResponder is NSTextField || keyWindow.firstResponder is NSTextView
            guard AppShortcuts.contextAllows(command, textInputFocused: textFocused, terminalFocused: false, modalPresented: false) else { return false }
            switch command {
            case .viewList: model.active.setViewMode(.list)
            case .viewIcons: model.active.setViewMode(.icons)
            case .toggleTerminal: toggleTerminal()
            case .newTab: model.createTab(in: model.activePanel)
            case .closeTab: model.closeActiveTabOrWindow(in: keyWindow)
            case .previousTab: model.cycleTab(in: model.activePanel, by: -1)
            case .nextTab: model.cycleTab(in: model.activePanel, by: 1)
            case .editPath:
                guard !model.active.isBrowsingArchive else { return false }
                model.active.requestPathEditing()
            case .refresh: model.refresh()
            case .undo:
                guard model.history.canUndo && !model.isMutationBusy else { return false }
                model.undo()
            case .search: model.openSearchSheet()
            case .batchRename:
                guard !model.active.selectedEntries.isEmpty && model.canMutateActivePanel else { return false }
                model.openBatchRenameSheet()
            case .quickLook: _ = model.handleQuickLookShortcut(in: model.activePanel)
            case .rename, .viewer, .edit, .copy, .move, .newFolder, .trash:
                model.performFileCommand(command)
            case .pauseTransfer:
                guard model.transferPausePhase != nil else { return false }
                model.toggleTransferPause()
            case .cancelTransfer:
                // With nothing to cancel, the key keeps its ordinary meaning.
                guard model.cancelCurrentTransfer() else { return false }
            case .back, .forward, .home, .parentFolder, .showTrash, .swapPanels, .openInOtherPanel, .selectByMask, .invertSelection,
                 .itemInfo, .showHiddenFiles, .quickView, .copyPath, .duplicate, .copyAs, .newFile,
                 .compareContents, .compareBytes, .comparePanels, .checksum, .folderSize, .folderSizes, .symbolicLink, .testArchive:
                // An unavailable command leaves the key to the list, as its disabled menu item does.
                guard model.canPerformMenuCommand(command) else { return false }
                if command == .selectByMask {
                    // Its prompt is modal: open it after this key event has been delivered.
                    DispatchQueue.main.async { model.performMenuCommand(command) }
                } else {
                    model.performMenuCommand(command)
                }
            }
            return true
        }
        if keyWindow.firstResponder is NSTextField || keyWindow.firstResponder is NSTextView {
            return false
        }
        // Fixed second keys (#202), before the live filter so they keep their meaning there.
        let modifiers = event.modifierFlags.intersection([.command, .option, .control, .shift])
        if modifiers == .command && event.keyCode == 125 { // ⌘↓ opens like Return.
            model.openSelection()
            return true
        }
        if modifiers == .command && event.keyCode == 51 { // ⌘⌫ moves to the Trash like F8.
            guard model.canPerformFileCommand(.trash) else { return false }
            model.performFileCommand(.trash)
            return true
        }
        let activePanel = model.active
        // #206: Escape first stops the active panel's folder sizes. Only a second Escape reaches
        // the live filter, so stopping a calculation never also clears what the user typed. A text
        // field keeps its own Escape (handled above), as everywhere in macOS.
        if event.keyCode == 53, modifiers.isEmpty, activePanel.cancelFolderSizeCalculation() {
            return true
        }
        let filterAction = LiveFilterKeyRouting.action(
            keyCode: event.keyCode,
            modifiers: event.modifierFlags,
            characters: event.characters,
            charactersIgnoringModifiers: event.charactersIgnoringModifiers,
            filterActive: activePanel.isLiveFilterActive,
            listFocused: LiveFilterKeyRouting.listHasFocus(firstResponder: keyWindow.firstResponder),
            textInputFocused: false
        )
        switch filterAction {
        case .open:
            activePanel.openQuickSearch()
            return true
        case .previous:
            activePanel.moveQuickSearchPreview(by: -1)
            return true
        case .next:
            activePanel.moveQuickSearchPreview(by: 1)
            return true
        case .insert(let characters):
            activePanel.typeIntoQuickSearch(characters)
            return true
        case .activate:
            model.openSelection()
            return true
        case .cancel:
            activePanel.cancelQuickSearch()
            return true
        case nil:
            break
        }
        guard event.modifierFlags.intersection(.deviceIndependentFlagsMask).isEmpty else { return false }
        switch event.keyCode {
        case 36, 76: // Return / keypad Enter
            model.openSelection()
            return true
        case 48: // Tab
            model.activate(model.activePanel == .left ? .right : .left)
            return true
        case 51: // Backspace
            model.goParent()
            return true
        default:
            return false
        }
    }

    private func toggleTerminal() {
        if utility.selection == .terminal { hideTerminal() }
        else { utility.select(.terminal, directory: TerminalUtilityState.localDirectory(for: model.active)) }
    }

    private func hideTerminal() {
        utility.select(.transfers)
        model.active.requestTableFocus()
    }

    private func transferDock(maxHeight: CGFloat) -> some View {
        VStack(spacing: 6) {
            if utility.selection == .terminal {
                HStack {
                    Button(L10n.string("transfers.title")) { hideTerminal() }
                    Text(L10n.string("terminal.title")).fontWeight(.medium)
                    Button(L10n.string("terminal.hide")) { hideTerminal() }
                    Spacer()
                    if utility.hasEnded {
                        Button(L10n.string("terminal.newSession")) {
                            utility.restart(directory: TerminalUtilityState.localDirectory(for: model.active))
                        }
                    }
                    if utility.hasSession {
                        Button(L10n.string("terminal.close")) { utility.requestClose() }
                            .disabled(utility.isClosing)
                    }
                }
                .buttonStyle(.borderless)
            }
            // Keep the PTY view mounted in an overlay. Overlay content does not
            // reserve space when Transfers is selected, preserving its session
            // without shrinking the file panels.
            TransferStatusStrip(model: model, isExpanded: $isTransferDetailsExpanded, maxHeight: maxHeight, openTerminal: {
                toggleTerminal()
            })
                .opacity(utility.selection == .transfers ? 1 : 0)
                .allowsHitTesting(utility.selection == .transfers)
                .accessibilityHidden(true, isEnabled: utility.selection != .transfers)
                .overlay(alignment: .topLeading) {
                    TerminalUtilityView(state: utility)
                        .frame(maxWidth: .infinity)
                        .frame(height: TerminalUtilityState.terminalHeight, alignment: .topLeading)
                        .opacity(utility.selection == .terminal ? 1 : 0)
                        .allowsHitTesting(utility.selection == .terminal)
                        .accessibilityHidden(true, isEnabled: utility.selection != .terminal)
                }
                .frame(height: utility.selectedUtilityHeight, alignment: .top)
        }
        .padding(.horizontal, 5)
        .confirmationDialog(L10n.string("terminal.closeTitle"), isPresented: $utility.showsCloseConfirmation) {
            Button(L10n.string("terminal.close"), role: .destructive) { utility.closeSession() }
            Button(L10n.string("dialog.cancel"), role: .cancel) {}
        } message: { Text(L10n.string("terminal.closeWarning")) }
    }
}

private struct ViewerWindowLauncherModifier: ViewModifier {
    let model: AppModel
    @Environment(\.openWindow) private var openWindow

    func body(content: Content) -> some View {
        content.onChange(of: model.viewers.map(\.id)) { previous, current in
            for id in current where !previous.contains(id) {
                openWindow(id: "viewer", value: id)
            }
        }
    }
}

private extension AppModel {
    var isErrorAlertPresented: Bool {
        get { errorMessage != nil }
        set { if !newValue { presentError(nil) } }
    }

    var isMirrorRecoveryPresented: Bool {
        get { mirrorRecoveryJournal != nil }
        set { if !newValue { deferMirrorRecovery() } }
    }
}

struct PaneSplitLayout: Equatable {
    static let defaultRatio: Double = 0.5
    static let storageKey = "paneSplitRatio"
    static let minPaneWidth: CGFloat = 280
    static let dividerWidth: CGFloat = 10

    let leftWidth: CGFloat
    let rightWidth: CGFloat
    let dividerWidth: CGFloat
    let effectiveRatio: Double

    static func resolve(
        totalWidth: CGFloat,
        ratio: Double,
        minPaneWidth: CGFloat = Self.minPaneWidth,
        dividerWidth: CGFloat = Self.dividerWidth
    ) -> PaneSplitLayout {
        let safeDivider = max(0, min(dividerWidth, totalWidth))
        let available = max(0, totalWidth - safeDivider)
        guard available > 0 else {
            return PaneSplitLayout(leftWidth: 0, rightWidth: 0, dividerWidth: safeDivider, effectiveRatio: defaultRatio)
        }
        let finiteRatio = ratio.isFinite ? ratio : defaultRatio
        let clampedInput = min(max(finiteRatio, 0), 1)
        let effectiveMin = min(max(0, minPaneWidth), available / 2)
        let rawLeft = available * clampedInput
        let clampedLeft = min(max(rawLeft, effectiveMin), available - effectiveMin)
        let finalLeft = min(max(clampedLeft.rounded(), effectiveMin), available - effectiveMin)
        let finalRight = max(0, available - finalLeft)
        return PaneSplitLayout(
            leftWidth: finalLeft,
            rightWidth: finalRight,
            dividerWidth: safeDivider,
            effectiveRatio: Double(finalLeft / available)
        )
    }

    static func ratio(
        forLeftWidth leftWidth: CGFloat,
        totalWidth: CGFloat,
        minPaneWidth: CGFloat = Self.minPaneWidth,
        dividerWidth: CGFloat = Self.dividerWidth
    ) -> Double {
        let safeDivider = max(0, min(dividerWidth, totalWidth))
        let available = max(0, totalWidth - safeDivider)
        guard available > 0 else { return defaultRatio }
        let finiteLeft = leftWidth.isFinite ? leftWidth : available * defaultRatio
        let effectiveMin = min(max(0, minPaneWidth), available / 2)
        let clampedLeft = min(max(finiteLeft, effectiveMin), available - effectiveMin)
        return Double(clampedLeft / available)
    }
}

/// Ratio-driven horizontal split for the two file panes.
/// SwiftUI `HSplitView` can snap or reset pane widths on mouse release and
/// periodic subview invalidations; explicit width frames keep the split stable.
struct DualPaneSplitView<Left: View, Right: View>: View {
    private static var coordinateSpaceName: String { "DualPaneSplitView" }

    @Environment(\.layoutDirection) private var contentDirection
    @Binding var ratio: Double
    let minPaneWidth: CGFloat
    let dividerWidth: CGFloat
    @ViewBuilder let left: () -> Left
    @ViewBuilder let right: () -> Right

    @GestureState private var dragOffset: CGFloat?
    @State private var dragStartLeftWidth: CGFloat?

    init(
        ratio: Binding<Double>,
        minPaneWidth: CGFloat = PaneSplitLayout.minPaneWidth,
        dividerWidth: CGFloat = PaneSplitLayout.dividerWidth,
        @ViewBuilder left: @escaping () -> Left,
        @ViewBuilder right: @escaping () -> Right
    ) {
        self._ratio = ratio
        self.minPaneWidth = minPaneWidth
        self.dividerWidth = dividerWidth
        self.left = left
        self.right = right
    }

    var body: some View {
        GeometryReader { geometry in
            let activeRatio = displayedRatio(totalWidth: geometry.size.width)
            let metrics = PaneSplitLayout.resolve(
                totalWidth: geometry.size.width,
                ratio: activeRatio,
                minPaneWidth: minPaneWidth,
                dividerWidth: dividerWidth
            )
            HStack(spacing: 0) {
                left()
                    .environment(\.layoutDirection, contentDirection)
                    .frame(width: metrics.leftWidth, height: geometry.size.height)
                    .clipped()
                PaneSplitDivider(
                    width: metrics.dividerWidth,
                    isDragging: dragOffset != nil,
                    onReset: {
                        dragStartLeftWidth = nil
                        ratio = PaneSplitLayout.defaultRatio
                    }
                )
                .gesture(
                    DragGesture(minimumDistance: 1, coordinateSpace: .named(Self.coordinateSpaceName))
                        .updating($dragOffset) { value, state, _ in
                            state = value.translation.width
                        }
                        .onChanged { _ in
                            if dragStartLeftWidth == nil {
                                dragStartLeftWidth = metrics.leftWidth
                            }
                        }
                        .onEnded { value in
                            let startLeft = dragStartLeftWidth ?? metrics.leftWidth
                            ratio = PaneSplitLayout.ratio(
                                forLeftWidth: startLeft + value.translation.width,
                                totalWidth: geometry.size.width,
                                minPaneWidth: minPaneWidth,
                                dividerWidth: dividerWidth
                            )
                            dragStartLeftWidth = nil
                        }
                )
                // clipped() does not limit hit testing, so pane content that is too
                // wide could otherwise cover the divider and take its drags.
                .zIndex(1)
                right()
                    .environment(\.layoutDirection, contentDirection)
                    .frame(width: metrics.rightWidth, height: geometry.size.height)
                    .clipped()
            }
        }
        .coordinateSpace(name: Self.coordinateSpaceName)
        // Panel names and divider translation refer to physical sides.
        .environment(\.layoutDirection, .leftToRight)
        .onChange(of: dragOffset == nil) { _, ended in
            if ended { dragStartLeftWidth = nil }
        }
    }

    private func displayedRatio(totalWidth: CGFloat) -> Double {
        if let dragOffset, let dragStartLeftWidth {
            return PaneSplitLayout.ratio(
                forLeftWidth: dragStartLeftWidth + dragOffset,
                totalWidth: totalWidth,
                minPaneWidth: minPaneWidth,
                dividerWidth: dividerWidth
            )
        }
        return ratio
    }
}

private struct PaneSplitDivider: View {
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @State private var isHovering = false
    let width: CGFloat
    let isDragging: Bool
    let onReset: () -> Void

    var body: some View {
        ZStack {
            Rectangle()
                .fill(Color.clear)
            Capsule(style: .continuous)
                .fill(indicatorColor)
                .frame(width: isActive ? 3 : 1, height: isActive ? 36 : 24)
        }
        .frame(width: width)
        .frame(maxHeight: .infinity)
        .contentShape(Rectangle())
        .pointerStyle(.columnResize)
        .onHover { isHovering = $0 }
        .onTapGesture(count: 2, perform: onReset)
        .accessibilityIdentifier("paneSplitDivider")
    }

    private var isActive: Bool { isHovering || isDragging }

    private var indicatorColor: Color {
        if isDragging {
            return Color.accentColor.opacity(colorScheme == .dark ? 0.85 : 0.78)
        }
        if isHovering {
            return Color.primary.opacity(colorScheme == .dark ? 0.42 : 0.32)
        }
        return GlassPalette.hairline(for: colorScheme, contrast: contrast)
    }
}
