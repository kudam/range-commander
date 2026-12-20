import AppKit
import SwiftUI
import KeyboardShortcuts

@main
struct RangeCommanderApp: App {
    @NSApplicationDelegateAdaptor(AppQuitDelegate.self) private var appDelegate
    #if DEBUG || SFTP_DEBUG_ACCEPTANCE
    @State private var model = SFTPDebugAcceptance.makeModelIfRequested() ?? AppModel()
    #else
    @State private var model = AppModel()
    #endif
    @StateObject private var updater = AppUpdater()
    @AppStorage("appearanceMode") private var appearanceMode = AppearanceMode.system.rawValue
    @Environment(\.openWindow) private var openWindow

    private var colorScheme: ColorScheme? {
        AppearanceMode(rawValue: appearanceMode)?.colorScheme
    }

    /// Runs after AppKit has handled the refused request to quit.
    private func showMainWindowIfClosed() {
        DispatchQueue.main.async {
            let isOpen = NSApp.windows.contains {
                $0.identifier?.rawValue == "main" && ($0.isVisible || $0.isMiniaturized)
            }
            if !isOpen && !NSApp.isHidden { openWindow(id: "main") }
        }
    }

    /// Keep AppKit panels and alerts in the same mode as the SwiftUI content.
    private func synchronizeNativeAppearance() {
        switch AppearanceMode(rawValue: appearanceMode) ?? .system {
        case .system: NSApp.appearance = nil
        case .light: NSApp.appearance = NSAppearance(named: .aqua)
        case .dark: NSApp.appearance = NSAppearance(named: .darkAqua)
        }
    }

    var body: some Scene {
        Window(L10n.string("window.title"), id: "main") {
            MainView()
                .environment(model)
                .frame(minWidth: 980, minHeight: 620)
                .preferredColorScheme(colorScheme)
                .onAppear {
                    appDelegate.model = model
                    appDelegate.showMainWindow = showMainWindowIfClosed
                    synchronizeNativeAppearance()
                    DispatchQueue.main.async { AppShortcuts.shared.bindMenuItems() }
                    NSApp.activate(ignoringOtherApps: true)
                }
                .onChange(of: appearanceMode) { _, _ in
                    synchronizeNativeAppearance()
                }
        }
        .defaultSize(width: 1200, height: 760)
        .windowToolbarStyle(.unifiedCompact)
        .commands {
            RangeCommanderCommands(model: model, updater: updater)
        }

        WindowGroup(id: "viewer", for: UUID.self) { $viewerID in
            if let viewer = model.viewers.first(where: { $0.id == viewerID }) {
                ContentViewerView(model: viewer)
                    .navigationTitle(viewer.entry.name)
                    .preferredColorScheme(colorScheme)
                    .onDisappear { model.closeViewer(id: viewer.id) }
            }
        }
        .defaultSize(width: 880, height: 620)
        .defaultLaunchBehavior(.suppressed)
        .restorationBehavior(.disabled)
        // Folders opened from outside go to the app delegate, never to a new viewer window (#205).
        .handlesExternalEvents(matching: [])

        Settings {
            TabView {
                GeneralSettingsView(updater: updater).tabItem { Label(L10n.string("settings.general.title"), systemImage: "gearshape") }
                ShortcutSettingsView().tabItem { Label(L10n.string("settings.shortcuts.title"), systemImage: "keyboard") }
            }
            .frame(width: 570, height: 650)
            .environment(model)
        }

        Window(L10n.string("help.window.title"), id: "help") {
            AppHelpView()
        }
        .commands {
            // Hide only Help's static entry; keep the native list of open windows.
            CommandGroup(replacing: .singleWindowList) {}
        }
    }
}

private struct RangeCommanderCommands: Commands {
    let model: AppModel
    @ObservedObject var updater: AppUpdater
    @ObservedObject private var shortcuts = AppShortcuts.shared
    @AppStorage("showFunctionKeyBar") private var showFunctionKeyBar = true

    var body: some Commands {
        CommandGroup(after: .appInfo) {
            Button(L10n.string("updates.checkForUpdates")) {
                updater.checkForUpdates()
            }
            .disabled(!updater.canCheckForUpdates)
        }
        CommandGroup(replacing: .newItem) {}
        HelpWindowCommand()
        CommandMenu(L10n.string("menu.tabs")) {
            Button(L10n.string("tabs.new")) { guard shortcuts.canInvoke(.newTab) else { return }; model.createTab(in: model.activePanel) }
                .keyboardShortcut(shortcuts.menuShortcut(.newTab))
                .disabled(!shortcuts.canInvoke(.newTab))
                .disabled(model.hasBlockingModalPresentation)
            Button(L10n.string("tabs.closeActive")) { guard shortcuts.canInvoke(.closeTab) else { return }; model.closeActiveTabOrWindow(in: NSApp.keyWindow) }
                .keyboardShortcut(shortcuts.canInvoke(.closeTab) ? shortcuts.menuShortcut(.closeTab) : nil)
                .disabled(!shortcuts.canInvoke(.closeTab))
                .disabled(model.hasBlockingModalPresentation)
            Divider()
            Button(L10n.string("tabs.previous")) { guard shortcuts.canInvoke(.previousTab) else { return }; model.cycleTab(in: model.activePanel, by: -1) }
                .keyboardShortcut(shortcuts.menuShortcut(.previousTab))
                .disabled(!shortcuts.canInvoke(.previousTab))
                .disabled(model.hasBlockingModalPresentation)
            Button(L10n.string("tabs.next")) { guard shortcuts.canInvoke(.nextTab) else { return }; model.cycleTab(in: model.activePanel, by: 1) }
                .keyboardShortcut(shortcuts.menuShortcut(.nextTab))
                .disabled(!shortcuts.canInvoke(.nextTab))
                .disabled(model.hasBlockingModalPresentation)
            Divider()
            Button(L10n.string("tabs.moveLeft")) { model.moveActiveTab(in: model.activePanel, by: -1) }
                .disabled(model.hasBlockingModalPresentation || !model.canMoveActiveTab(in: model.activePanel, by: -1))
            Button(L10n.string("tabs.moveRight")) { model.moveActiveTab(in: model.activePanel, by: 1) }
                .disabled(model.hasBlockingModalPresentation || !model.canMoveActiveTab(in: model.activePanel, by: 1))
        }
        // Keep AppKit's native Cut/Copy/Paste/Select All responder-chain items.
        // SwiftUI Button callbacks cannot receive actions in an NSAlert modal loop.
        CommandGroup(after: .pasteboard) {
            Button(L10n.string("clipboard.moveHere")) {
                guard NSApp.keyWindow?.firstResponder is FileTableView.ContextFileTableView
                    || NSApp.keyWindow?.firstResponder is FileIconGridView.CollectionView else { return }
                model.pasteClipboard(moveHere: true)
            }
            .keyboardShortcut("v", modifiers: [.command, .option])
            MenuCommandButton(model: model, command: .copyPath)
            Divider()
            MenuCommandButton(model: model, command: .selectByMask,
                              help: model.active.selectionUnavailableReason ?? L10n.string("selectionMask.help"))
            MenuCommandButton(model: model, command: .invertSelection,
                              help: model.active.selectionUnavailableReason ?? L10n.string("selectionInvert.help"))
        }
        // This window has no Save group; anchor file actions to its existing New group.
        CommandGroup(after: .newItem) {
            FileCommandMenuButton(model: model, command: .newFolder)
            MenuCommandButton(model: model, command: .newFile)
            Divider()
            Button(L10n.string("action.open")) { model.openSelection() }
                .keyboardShortcut(.return, modifiers: [])
                .disabled(!shortcuts.canInvoke(.viewer) || model.hasBlockingModalPresentation
                    || (!model.active.parentRowSelected && model.active.visibleSelectedItemCount == 0))
            Button(L10n.string("archive.openAsArchive")) { model.openSelectionAsArchive() }
                .disabled(model.hasBlockingModalPresentation || !model.canOpenSelectionAsArchive(in: model.active))
            FileCommandMenuButton(model: model, command: .edit)
            FileCommandMenuButton(model: model, command: .viewer)
            Divider()
            FileCommandMenuButton(model: model, command: .copy)
            MenuCommandButton(model: model, command: .copyAs)
            MenuCommandButton(model: model, command: .duplicate)
            MenuCommandButton(model: model, command: .symbolicLink,
                              help: model.symbolicLinkUnavailableReason(in: model.active, panelID: model.activePanel)
                                  ?? L10n.string("symbolicLink.help"))
            FileCommandMenuButton(model: model, command: .move)
            FileCommandMenuButton(model: model, command: .rename)
            FileCommandMenuButton(model: model, command: .trash)
            Divider()
            Button(L10n.string("permissions.action")) { model.showPermissions(in: model.active) }
                .disabled(!model.canChangePermissions(in: model.active))
            MenuCommandButton(model: model, command: .itemInfo)
            Button(L10n.string("share.action")) { model.shareSelection(in: model.active, panelID: model.activePanel) }
                .disabled(!model.canShareSelection(in: model.active))
            Divider()
            MenuCommandButton(model: model, command: .folderSize)
            MenuCommandButton(model: model, command: .folderSizes)
            Divider()
            MenuCommandButton(model: model, command: .checksum,
                              help: model.checksumUnavailableReason(in: model.active) ?? L10n.string("checksum.title"))
        }
        CommandMenu(L10n.string("menu.go")) {
            MenuCommandButton(model: model, command: .back)
            MenuCommandButton(model: model, command: .forward)
            MenuCommandButton(model: model, command: .home)
            MenuCommandButton(model: model, command: .parentFolder)
            MenuCommandButton(model: model, command: .showTrash)
            Divider()
            MenuCommandButton(model: model, command: .swapPanels,
                              help: model.swapPanelsUnavailableReason ?? L10n.string("navigation.swap.help"))
            if let reason = model.swapPanelsUnavailableReason {
                Text(reason)
            }
            MenuCommandButton(model: model, command: .openInOtherPanel,
                              help: model.openFolderInOtherPanelUnavailableReason ?? L10n.string("navigation.otherPanel.help"))
            if let reason = model.openFolderInOtherPanelUnavailableReason {
                Text(reason)
            }
            Divider()
            Button(L10n.string("settings.shortcuts.editPath")) { guard shortcuts.canInvoke(.editPath) else { return }; model.active.requestPathEditing() }
                .keyboardShortcut(shortcuts.menuShortcut(.editPath))
                .disabled(!shortcuts.canInvoke(.editPath))
                .disabled(model.active.isBrowsingArchive || model.hasBlockingModalPresentation)
            Divider()
            FavoriteFoldersMenu(model: model)
            ConnectionsMenu(model: model)
            PlacesAndVolumesMenuItems(model: model, store: model.volumeStore)
        }
        CommandGroup(after: .toolbar) {
            Button(L10n.string("view.list")) { guard shortcuts.canInvoke(.viewList) else { return }; model.active.setViewMode(.list) }
                .keyboardShortcut(shortcuts.menuShortcut(.viewList))
                .disabled(!shortcuts.canInvoke(.viewList) || model.hasBlockingModalPresentation)
            Button(L10n.string("view.icons")) { guard shortcuts.canInvoke(.viewIcons) else { return }; model.active.setViewMode(.icons) }
                .keyboardShortcut(shortcuts.menuShortcut(.viewIcons))
                .disabled(!shortcuts.canInvoke(.viewIcons) || model.hasBlockingModalPresentation)
            Divider()
            Toggle(L10n.string("quickView.action"), isOn: Binding(
                get: { model.quickViewPanelID != nil },
                set: { _ in shortcuts.runMenuCommand(.quickView, model: model) }
            ))
            .keyboardShortcut(shortcuts.menuShortcut(.quickView))
            .disabled(model.hasBlockingModalPresentation || !model.canPerformMenuCommand(.quickView))
            .help(L10n.string("quickView.help"))
            Toggle(L10n.string("files.showHiddenLocalFiles"), isOn: Binding(
                get: { model.showHiddenLocalFiles },
                set: { _ in shortcuts.runMenuCommand(.showHiddenFiles, model: model) }
            ))
            .keyboardShortcut(shortcuts.menuShortcut(.showHiddenFiles))
            .disabled(model.hasBlockingModalPresentation || !model.canPerformMenuCommand(.showHiddenFiles))
            .help(L10n.string("files.showHiddenLocalFiles.help"))
            Toggle(L10n.string("settings.showFunctionKeyBar"), isOn: $showFunctionKeyBar)
            Button(L10n.string("terminal.toggle")) { NotificationCenter.default.post(name: .toggleTerminal, object: nil) }
                .keyboardShortcut(shortcuts.menuShortcut(.toggleTerminal))
                .disabled(!shortcuts.canInvoke(.toggleTerminal))
            Button(L10n.string("action.refreshPanels")) { guard shortcuts.canInvoke(.refresh) else { return }; model.refresh() }
                .keyboardShortcut(shortcuts.menuShortcut(.refresh))
                .disabled(!shortcuts.canInvoke(.refresh))
                .disabled(model.hasBlockingModalPresentation)
        }
        // Older SDKs allow at most 10 direct items in a commands builder.
        Group {
            UndoCommand(model: model, history: model.history)
            CommandMenu(L10n.string("menu.archive")) {
                ArchiveMenuItems(panel: model.active, model: model, usesMenuShortcut: true)
            }
            CommandMenu(L10n.string("transfers.title")) {
                TransferMenuItems(model: model)
            }
        }
        CommandMenu(L10n.string("menu.tools")) {
            MenuCommandButton(model: model, command: .compareContents,
                              help: model.fileContentComparisonUnavailableReason ?? L10n.string("contentComparison.help"))
            MenuCommandButton(model: model, command: .compareBytes,
                              help: model.fileContentComparisonUnavailableReason ?? L10n.string("byteComparison.help"))
            MenuCommandButton(model: model, command: .comparePanels,
                              help: model.folderComparisonUnavailableReason ?? L10n.string("comparison.metadataDisclaimer"))
            Divider()
            Button(L10n.string("quickLook.action")) {
                guard shortcuts.canInvoke(.quickLook) else { return }; model.quickLookSelection(in: model.activePanel)
            }
            .keyboardShortcut(shortcuts.menuShortcut(.quickLook))
                .disabled(!shortcuts.canInvoke(.quickLook))
            .disabled(!model.canQuickLookSelection(in: model.activePanel))
            Divider()
            Button(L10n.string("action.search")) { guard shortcuts.canInvoke(.search) else { return }; model.openSearchSheet() }
                .keyboardShortcut(shortcuts.menuShortcut(.search))
                .disabled(!shortcuts.canInvoke(.search))
            Button(L10n.string("quickSearch.action")) { model.openQuickSearch() }
            Button(L10n.string("action.batchRename")) { guard shortcuts.canInvoke(.batchRename) else { return }; model.openBatchRenameSheet() }
                .keyboardShortcut(shortcuts.menuShortcut(.batchRename))
                .disabled(!shortcuts.canInvoke(.batchRename))
                .disabled(model.active.selectedEntries.isEmpty || !model.canMutateActivePanel)
        }
    }
}

/// A menu item for a command run by `AppModel.performMenuCommand`: the same action and
/// availability as its key in the main window.
struct MenuCommandButton: View {
    let model: AppModel
    let command: AppShortcuts.Command
    var help: String?
    @ObservedObject private var shortcuts = AppShortcuts.shared

    var body: some View {
        Button(L10n.string(command.titleKey)) { shortcuts.runMenuCommand(command, model: model) }
        .keyboardShortcut(shortcuts.menuShortcut(command))
        // Focus decides only for the command's key (see `menuInvocation`); a menu choice keeps
        // the availability these items had before they could be given a key.
        .disabled(model.hasBlockingModalPresentation || !model.canPerformMenuCommand(command))
        .help(help ?? L10n.string(command.titleKey))
    }
}

private struct FileCommandMenuButton: View {
    let model: AppModel
    let command: AppShortcuts.Command
    @ObservedObject private var shortcuts = AppShortcuts.shared

    var body: some View {
        Button(L10n.string(model.fileCommandMenuTitleKey(command))) {
            guard shortcuts.canInvoke(command) else { return }
            model.performFileCommand(command)
        }
        .keyboardShortcut(shortcuts.menuShortcut(command))
        .disabled(!shortcuts.canInvoke(command) || !model.canPerformFileCommand(command))
        .help(model.fileCommandDisabledReason(command) ?? L10n.string(command.titleKey))
    }
}

private struct UndoCommand: Commands {
    let model: AppModel
    @ObservedObject var history: OperationHistory
    @ObservedObject private var shortcuts = AppShortcuts.shared

    var body: some Commands {
        CommandGroup(replacing: .undoRedo) {
            Button(history.canUndo ? L10n.string("action.undo", history.nextDescription) : L10n.string("action.undo.empty")) {
                guard shortcuts.canInvoke(.undo) else { return }
                model.undo()
            }
            .keyboardShortcut(shortcuts.menuShortcut(.undo))
            .disabled(!shortcuts.canInvoke(.undo) || !history.canUndo || model.isMutationBusy)
        }
    }
}

private struct HelpWindowCommand: Commands {
    @Environment(\.openWindow) private var openWindow

    var body: some Commands {
        CommandGroup(replacing: .help) {
            Button(L10n.string("help.menu.open")) { openWindow(id: "help") }
        }
    }
}

struct AppHelpView: View {
    @AppStorage("appearanceMode") private var appearanceMode = AppearanceMode.system.rawValue
    @ObservedObject private var shortcuts = AppShortcuts.shared

    static let sections = ["panels", "tabs", "layout", "find", "operations", "viewer", "metadata", "terminal", "archivesConnections"]

    /// Only the archives body takes an argument: the Create Archive Format field titles (#244).
    static func body(for section: String, locale: Locale = .current) -> String {
        let key = "help." + section + ".body"
        guard section == "archivesConnections" else { return L10n.string(key, locale: locale) }
        return L10n.string(key, locale: locale, ArchiveCreationNaming.formatListDescription(locale: locale))
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 22) {
                VStack(alignment: .leading, spacing: 8) {
                    Text(L10n.string("help.window.title"))
                        .font(.largeTitle.bold())
                    Text(L10n.string("help.intro"))
                        .font(.title3)
                        .foregroundStyle(.secondary)
                }

                HelpShortcutReference(shortcuts: shortcuts)
                ForEach(Self.sections, id: \.self) { section in
                    HelpSection(title: L10n.string("help." + section + ".title"),
                                text: Self.body(for: section))
                }
            }
            .padding(28)
            .frame(maxWidth: 740, alignment: .leading)
            .frame(maxWidth: .infinity, alignment: .topLeading)
        }
        .frame(minWidth: 620, minHeight: 560)
        .preferredColorScheme(AppearanceMode(rawValue: appearanceMode)?.colorScheme)
    }
}

private struct HelpSection: View {
    let title: String
    let text: String

    var body: some View {
        VStack(alignment: .leading, spacing: 7) {
            Text(title).font(.headline)
            Text(text)
                .foregroundStyle(.secondary)
                .fixedSize(horizontal: false, vertical: true)
                .textSelection(.enabled)
        }
        .frame(maxWidth: .infinity, alignment: .leading)
    }
}

private struct HelpShortcutReference: View {
    @ObservedObject var shortcuts: AppShortcuts

    var body: some View {
        VStack(alignment: .leading, spacing: 8) {
            Text(L10n.string("help.shortcuts.title")).font(.headline)
            Text(L10n.string("help.shortcuts.body")).foregroundStyle(.secondary)
            Grid(alignment: .leading, horizontalSpacing: 28, verticalSpacing: 6) {
                ForEach(AppShortcuts.Command.allCases, id: \.self) { command in
                    GridRow {
                        Text(L10n.string(command.titleKey))
                        Text(shortcuts.shortcut(command)?.description ?? L10n.string("help.shortcut.unassigned"))
                            .monospaced()
                    }
                }
            }
            .textSelection(.enabled)
        }
    }
}

private enum AppearanceMode: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: String { rawValue }

    var colorScheme: ColorScheme? {
        switch self {
        case .system: nil
        case .light: .light
        case .dark: .dark
        }
    }

    var title: String {
        L10n.string("settings.appearance.\(rawValue)")
    }
}

private struct GeneralSettingsView: View {
    @ObservedObject var updater: AppUpdater
    @AppStorage("appearanceMode") private var appearanceMode = AppearanceMode.system.rawValue
    @AppStorage("compactFileRows") private var compactFileRows = false
    @AppStorage("singleRowPlacesAndVolumes") private var singleRowPlacesAndVolumes = false
    @AppStorage("sharedPlacesAndVolumes") private var sharedPlacesAndVolumes = true
    @AppStorage("confirmCopyAndMove") private var confirmCopyAndMove = true
    @AppStorage("showFunctionKeyBar") private var showFunctionKeyBar = true
    @AppStorage("editorApplicationPath") private var editorApplicationPath = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            Text(L10n.string("settings.general.title"))
                .font(.title2.bold())

            Form {
                Section(L10n.string("settings.appearance")) {
                    Picker(L10n.string("settings.appearance"), selection: $appearanceMode) {
                        ForEach(AppearanceMode.allCases) { mode in
                            Text(mode.title).tag(mode.rawValue)
                        }
                    }
                    .pickerStyle(.segmented)
                    .labelsHidden()
                }

                Section(L10n.string("settings.panels")) {
                    Toggle(L10n.string("settings.showFunctionKeyBar"), isOn: $showFunctionKeyBar)
                    Toggle(L10n.string("settings.singleRowPlacesAndVolumes"), isOn: $singleRowPlacesAndVolumes)
                    Picker(L10n.string("settings.placesAndVolumesBar"), selection: $sharedPlacesAndVolumes) {
                        Text(L10n.string("settings.placesAndVolumesBar.shared")).tag(true)
                        Text(L10n.string("settings.placesAndVolumesBar.perPanel")).tag(false)
                    }
                    Toggle(L10n.string("settings.compactFileRows"), isOn: $compactFileRows)

                }
                Section(L10n.string("settings.fileOperations")) {
                    Toggle(L10n.string("settings.confirmCopyAndMove"), isOn: $confirmCopyAndMove)
                        .help(L10n.string("settings.confirmCopyAndMove.help"))
                }
                Section(L10n.string("settings.editor")) {
                    HStack {
                        Text(editorApplicationPath.isEmpty ? L10n.string("settings.editor.default") : FileManager.default.displayName(atPath: editorApplicationPath))
                        Spacer()
                        Button(L10n.string("settings.editor.choose")) {
                            let panel = NSOpenPanel()
                            panel.allowedContentTypes = [.application]
                            panel.allowsMultipleSelection = false
                            if panel.runModal() == .OK, let url = panel.url { editorApplicationPath = url.path }
                        }
                        Button(L10n.string("settings.editor.reset")) { editorApplicationPath = "" }
                            .disabled(editorApplicationPath.isEmpty)
                    }
                }
                Section(L10n.string("settings.updates")) {
                    Toggle(
                        L10n.string("settings.updates.automaticallyCheck"),
                        isOn: $updater.automaticallyChecksForUpdates
                    )
                    .disabled(!updater.isConfigured)
                    HStack {
                        if !updater.isConfigured {
                            Text(L10n.string("settings.updates.unavailable"))
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                        Spacer()
                        Button(L10n.string("settings.updates.checkNow")) {
                            updater.checkForUpdates()
                        }
                        .disabled(!updater.canCheckForUpdates)
                    }
                }
            }
            .formStyle(.grouped)

        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .preferredColorScheme(AppearanceMode(rawValue: appearanceMode)?.colorScheme)
    }
}

private struct ShortcutSettingsView: View {
    @ObservedObject private var shortcuts = AppShortcuts.shared
    @State private var search = ""

    private let groups = ShortcutSettingsGroups.all

    var body: some View {
        // Every command, also those hidden by the search, decides whether Restore All is useful.
        let customized = Set(AppShortcuts.Command.allCases.filter { shortcuts.isCustomized($0) })
        ScrollView {
            VStack(alignment: .leading, spacing: 10) {
                Text(L10n.string("settings.shortcuts.title")).font(.headline)
                Text(L10n.string("settings.shortcuts.scope")).font(.caption).foregroundStyle(.secondary)
                TextField(L10n.string("settings.shortcuts.search"), text: $search)
                    .textFieldStyle(.roundedBorder)
                Grid(alignment: .leading, horizontalSpacing: 20, verticalSpacing: 8) {
                    ForEach(groups, id: \.key) { group in
                        let commands = group.commands.filter {
                            search.isEmpty || L10n.string($0.titleKey).localizedStandardContains(search)
                        }
                        if !commands.isEmpty {
                            GridRow {
                                Text(L10n.string("settings.shortcuts.group." + group.key))
                                    .font(.headline)
                                    .padding(.top, 8)
                                    .gridCellColumns(3)
                            }
                            ForEach(commands, id: \.self) { command in
                                GridRow {
                                    Text(L10n.string(command.titleKey))
                                    KeyboardShortcuts.Recorder(for: command.name) { _ in
                                        shortcuts.bindMenuItems()
                                        shortcuts.objectWillChange.send()
                                    }
                                    .shortcutValidation { shortcuts.validate($0, for: command) }
                                    .accessibilityLabel(Text(L10n.string(command.titleKey)))
                                    .keyboardShortcutsConflictPolicy(.init(menuItem: command == .closeTab ? .allow : .block, systemShortcut: .block))
                                    restoreDefaultButton(command, isCustomized: customized.contains(command))
                                }
                            }
                        }
                    }
                }
                Button(L10n.string("settings.shortcuts.reset")) { shortcuts.confirmAndRestoreDefaults() }
                    .disabled(customized.isEmpty)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(20)
        }
    }

    /// The recorder can only clear a shortcut, so a changed command gets its own small
    /// button that restores just its default. It stays disabled while another command uses
    /// that default, and keeps its place in the grid while hidden.
    private func restoreDefaultButton(_ command: AppShortcuts.Command, isCustomized: Bool) -> some View {
        let title = L10n.string("settings.shortcuts.restoreDefault", L10n.string(command.titleKey))
        let conflict = isCustomized ? shortcuts.restoreDefaultConflict(command) : nil
        return Button {
            shortcuts.restoreDefault(command)
        } label: {
            Image(systemName: "arrow.uturn.backward")
        }
        .buttonStyle(.borderless)
        .disabled(!isCustomized || conflict != nil)
        .opacity(isCustomized ? 1 : 0)
        .help(conflict ?? title)
        .accessibilityLabel(Text(title))
        .accessibilityHint(Text(conflict ?? ""))
        .accessibilityHidden(!isCustomized)
    }
}

/// Keyboard access to the Transfers strip's Pause/Resume and Cancel buttons, with the same
/// availability and the same actions.
private struct TransferMenuItems: View {
    let model: AppModel
    @ObservedObject private var shortcuts = AppShortcuts.shared

    var body: some View {
        Button(L10n.string(model.transferPauseMenuTitleKey)) {
            guard shortcuts.canInvoke(.pauseTransfer), model.transferPausePhase != nil else { return }
            model.toggleTransferPause()
        }
        .keyboardShortcut(shortcuts.menuShortcut(.pauseTransfer))
        .disabled(!shortcuts.canInvoke(.pauseTransfer) || model.hasBlockingModalPresentation || model.transferPausePhase == nil)
        .help(L10n.string("transfers.pauseHelp"))
        Button(L10n.string("transfers.menu.cancel")) {
            guard shortcuts.canInvoke(.cancelTransfer) else { return }
            model.cancelCurrentTransfer()
        }
        .keyboardShortcut(shortcuts.menuShortcut(.cancelTransfer))
        .disabled(!shortcuts.canInvoke(.cancelTransfer) || model.hasBlockingModalPresentation || model.currentTransferCancelTarget == nil)
        .help(L10n.string("transfers.menu.cancel.help"))
    }
}

/// The Places and disks bar's entries in the Go menu. Only the store's loaded snapshot is
/// read, so opening the menu never waits for a volume.
private struct PlacesAndVolumesMenuItems: View {
    let model: AppModel
    let store: LocalVolumeStore

    var body: some View {
        let content = PlacesAndVolumesMenuContent(store: store, ejectingVolumeIDs: model.ejectingVolumeIDs)
        if !content.places.isEmpty {
            Section(L10n.string("menu.go.places")) { entries(content.places) }
        }
        if !content.volumes.isEmpty {
            Section(L10n.string("menu.go.volumes")) {
                entries(content.volumes)
                if !content.ejectable.isEmpty {
                    Menu(L10n.string("menu.go.eject")) {
                        ForEach(content.ejectable) { entry in
                            // The bar's Eject button: the same checks and refusals.
                            Button(entry.title) { model.ejectVolume(entry.volume) }
                                .disabled(!entry.isEnabled || model.hasBlockingModalPresentation)
                        }
                    }
                }
            }
        }
    }

    private func entries(_ entries: [PlacesAndVolumesMenuContent.Entry]) -> some View {
        ForEach(entries) { entry in
            Button(entry.title) { model.openVolumeFromMenu(entry.volume) }
                .disabled(!entry.isEnabled || model.hasBlockingModalPresentation)
                .help(entry.volume.helpText)
        }
    }
}

/// Settings → Keyboard Shortcuts lists every command once, in these groups.
enum ShortcutSettingsGroups {
    static let all: [(key: String, commands: [AppShortcuts.Command])] = [
        ("navigation", [.back, .forward, .home, .parentFolder, .showTrash, .editPath, .refresh, .swapPanels, .openInOtherPanel]),
        ("tabs", [.newTab, .closeTab, .previousTab, .nextTab]),
        ("selection", [.selectByMask, .invertSelection, .copyPath]),
        ("files", [.undo, .copy, .move, .rename, .newFolder, .newFile, .duplicate, .copyAs, .symbolicLink, .trash]),
        ("transfers", [.pauseTransfer, .cancelTransfer]),
        ("tools", [.viewer, .edit, .quickLook, .itemInfo, .search, .batchRename,
                   .compareContents, .compareBytes, .comparePanels, .checksum, .testArchive, .folderSize, .folderSizes]),
        ("view", [.viewList, .viewIcons, .quickView, .showHiddenFiles, .toggleTerminal])
    ]
}

/// Connection entry points share the existing managers; FTP and FTPS use the same form.
struct ConnectionsMenu: View {
    let model: AppModel

    var body: some View {
        Menu(L10n.string("menu.connections")) {
            Button(L10n.string("remote.openFTPManager")) { model.openFTPManager() }
            Button(L10n.string("sftp.openManager")) { model.openSFTPManager() }
            Button(L10n.string("action.connectSMB")) { model.openSMBConnectionSheet() }
            ForEach(model.recentSMBServers, id: \.self) { server in
                Button(server) {
                    model.openSMBConnectionSheet()
                    model.connectSMB(address: server)
                }
            }
        }
    }
}

struct FavoriteFoldersMenu: View {
    let model: AppModel
    @ObservedObject private var favorites: FavoriteFolders

    init(model: AppModel) {
        self.model = model
        self.favorites = model.favoriteFolders
    }

    var body: some View {
        Menu(L10n.string("favorites.title")) {
            Button(L10n.string("favorites.addCurrent")) { model.addFavorite(for: model.activePanel) }
                .disabled(model.active.isRemoteReadOnly || model.active.isBrowsingArchive)
            Divider()
            if favorites.folders.isEmpty {
                Text(L10n.string("favorites.empty"))
            } else {
                ForEach(favorites.folders) { favorite in
                    Button("\(favorite.name) — \(favorite.path)") {
                        model.openFavorite(favorite, in: model.activePanel)
                    }
                    .disabled(model.active.isRemoteReadOnly || model.active.isBrowsingArchive)
                    Button(L10n.string("favorites.remove", favorite.name), role: .destructive) {
                        model.removeFavorite(favorite)
                    }
                }
            }
        }
    }
}

/// Recorder/storage come from the library; commands remain local to our main window.
/// No global event handler is registered, so shortcuts cannot consume other apps' keys.
@MainActor
final class AppShortcuts: ObservableObject {
    static let shared = AppShortcuts()
    private var keyWindowObserver: NSObjectProtocol?
    /// The window whose focus decides `canInvoke`. Tests give it an offscreen window; the app
    /// always uses the key window.
    var keyWindow: () -> NSWindow? = { NSApp.keyWindow }
    /// Watches the main window's first responder, so views that ask `canInvoke` are updated when
    /// the keys leave or enter a text field or the terminal (#247). The window is held weakly.
    private var firstResponderObservation: NSKeyValueObservation?
    private weak var observedMainWindow: NSWindow?
    private var publishedFocusContext: FocusContext?

    /// What `canInvoke` reads from the key window.
    private struct FocusContext: Equatable {
        var mainWindowIsKey: Bool
        var textInputFocused: Bool
        var terminalFocused: Bool
        var modalPresented: Bool
    }

    private init() {
        keyWindowObserver = NotificationCenter.default.addObserver(
            forName: NSWindow.didBecomeKeyNotification, object: nil, queue: .main
        ) { [weak self] notification in
            let window = notification.object as? NSWindow
            DispatchQueue.main.async {
                self?.observeFirstResponder(of: window)
                self?.publishedFocusContext = self?.focusContext()
                self?.objectWillChange.send()
                self?.bindMenuItems()
            }
        }
    }

    private func observeFirstResponder(of window: NSWindow?) {
        guard let window, window.identifier?.rawValue == "main", window !== observedMainWindow else { return }
        observedMainWindow = window
        firstResponderObservation = window.observe(\.firstResponder) { [weak self] _, _ in
            // Publish after the responder change, never during a view update.
            DispatchQueue.main.async { self?.publishIfFocusContextChanged() }
        }
    }

    private func publishIfFocusContextChanged() {
        let context = focusContext()
        guard context != publishedFocusContext else { return }
        publishedFocusContext = context
        objectWillChange.send()
    }

    private func focusContext() -> FocusContext {
        Self.focusContext(in: keyWindow())
    }

    static func otherInputHasFocus(in window: NSWindow) -> Bool {
        let context = focusContext(in: window)
        if context.modalPresented || window.attachedSheet != nil || context.terminalFocused { return true }
        guard context.textInputFocused, let view = window.firstResponder as? NSView,
              view.window === window else { return false }
        // A dismissed password prompt can leave its field editor behind.
        if let editor = view as? NSTextView, editor.isFieldEditor {
            guard let delegate = editor.delegate else { return false }
            if let field = delegate as? NSView { return field.window === window }
        }
        return true
    }

    private static func focusContext(in window: NSWindow?) -> FocusContext {
        let responder = window?.firstResponder
        return FocusContext(mainWindowIsKey: window?.identifier?.rawValue == "main",
                            textInputFocused: responder is NSTextField || responder is NSTextView,
                            terminalFocused: TerminalUtilityState.ownsResponder(responder),
                            modalPresented: NSApp.modalWindow != nil || window?.sheetParent != nil)
    }

    enum Command: String, CaseIterable {
        case refresh, newTab, closeTab, previousTab, nextTab, editPath, toggleTerminal, viewList, viewIcons
        case undo, search, batchRename, quickLook, rename, viewer, edit, copy, move, newFolder, trash
        case pauseTransfer, cancelTransfer
        // #202: Finder keys where they are free; the rest can be assigned.
        case back, forward, home, parentFolder, swapPanels, openInOtherPanel
        case selectByMask, invertSelection, itemInfo, showHiddenFiles, copyPath
        case duplicate, copyAs, newFile, compareContents, compareBytes, comparePanels, checksum, folderSize
        // #206: no default key.
        case folderSizes
        // #208: no default key.
        case symbolicLink
        // #221: no default key.
        case testArchive
        // #227: Control-Q (Total Commander).
        case quickView
        // #228: no default key (Shift-Command-Delete is Finder's Empty Trash).
        case showTrash

        /// Defaults added after the first release. They never take a key the user has
        /// already given to another command.
        private static let laterDefaults: Set<Self> = [
            .rename, .toggleTerminal, .edit, .viewList, .viewIcons, .pauseTransfer, .cancelTransfer,
            .back, .forward, .home, .parentFolder, .itemInfo, .showHiddenFiles, .copyPath, .quickView
        ]

        /// Nil: the command has no key until the user assigns one.
        @MainActor var defaultShortcut: KeyboardShortcuts.Shortcut? {
            let key: KeyboardShortcuts.Key
            let modifiers: NSEvent.ModifierFlags
            switch self {
            case .viewList: key = .one; modifiers = .command
            case .viewIcons: key = .two; modifiers = .command
            case .toggleTerminal: key = .t; modifiers = [.command, .option]
            case .refresh: key = .r; modifiers = .command
            case .newTab: key = .t; modifiers = .command
            case .closeTab: key = .w; modifiers = .command
            case .previousTab: key = .leftBracket; modifiers = [.command, .shift]
            case .nextTab: key = .rightBracket; modifiers = [.command, .shift]
            case .editPath: key = .l; modifiers = .command
            case .undo: key = .z; modifiers = .command
            case .search: key = .f; modifiers = .command
            case .batchRename: key = .b; modifiers = .command
            case .quickLook: key = .y; modifiers = .command
            case .rename: key = .f2; modifiers = []
            case .viewer: key = .f3; modifiers = []
            case .edit: key = .f4; modifiers = []
            case .copy: key = .f5; modifiers = []
            case .move: key = .f6; modifiers = []
            case .newFolder: key = .f7; modifiers = []
            case .trash: key = .f8; modifiers = []
            case .pauseTransfer: key = .p; modifiers = [.command, .option]
            // The macOS convention for stopping a running operation.
            case .cancelTransfer: key = .period; modifiers = .command
            case .back: key = .leftBracket; modifiers = .command
            case .forward: key = .rightBracket; modifiers = .command
            case .home: key = .h; modifiers = [.command, .shift]
            case .parentFolder: key = .upArrow; modifiers = .command
            case .itemInfo: key = .i; modifiers = .command
            case .showHiddenFiles: key = .period; modifiers = [.command, .shift]
            case .copyPath: key = .c; modifiers = [.command, .option]
            case .quickView: key = .q; modifiers = .control
            case .swapPanels, .openInOtherPanel, .selectByMask, .invertSelection, .duplicate, .copyAs, .newFile,
                 .compareContents, .compareBytes, .comparePanels, .checksum, .folderSize, .folderSizes, .symbolicLink, .testArchive, .showTrash:
                return nil
            }
            let literal: String?
            switch self {
            case .undo: literal = "z"
            case .quickLook: literal = "y"
            default: literal = nil
            }
            // Preserve conventional menu letters on QWERTZ; physical Y is Z there.
            if let literal {
                for candidate in letterKeys {
                    let shortcut = KeyboardShortcuts.Shortcut(candidate, modifiers: modifiers)
                    if shortcut.nsMenuItemKeyEquivalent?.lowercased() == literal { return shortcut }
                }
            }
            return .init(key, modifiers: modifiers)
        }
        @MainActor var name: KeyboardShortcuts.Name {
            let initial = defaultShortcut
            // Newly introduced defaults must not shadow an existing custom binding.
            let alreadyAssigned = initial != nil && Self.laterDefaults.contains(self) && Self.allCases.contains { command in
                command != self && KeyboardShortcuts.getShortcut(for: .init("rc-" + command.rawValue)) == initial
            }
            return .init("rc-" + rawValue, initial: alreadyAssigned ? nil : initial)
        }
        var titleKey: String {
            switch self {
            case .viewList: return "view.list"
            case .viewIcons: return "view.icons"
            case .toggleTerminal: return "terminal.toggle"
            case .refresh: return "action.refreshPanels"
            case .newTab: return "tabs.new"
            case .closeTab: return "tabs.closeActive"
            case .previousTab: return "tabs.previous"
            case .nextTab: return "tabs.next"
            case .editPath: return "settings.shortcuts.editPath"
            case .undo: return "settings.shortcuts.undo"
            case .search: return "action.search"
            case .batchRename: return "action.batchRename"
            case .quickLook: return "quickLook.action"
            case .rename: return "action.rename"
            case .viewer: return "action.viewer"
            case .edit: return "action.edit"
            case .copy: return "action.copyToOtherPanel"
            case .move: return "action.moveToOtherPanel"
            case .newFolder: return "action.newFolder"
            case .trash: return "action.moveToTrash"
            case .pauseTransfer: return "transfers.menu.pauseOrResume"
            case .cancelTransfer: return "transfers.menu.cancel"
            case .back: return "navigation.back"
            case .forward: return "navigation.forward"
            case .home: return "navigation.home"
            case .parentFolder: return "navigation.parent"
            case .swapPanels: return "navigation.swap.action"
            case .openInOtherPanel: return "navigation.otherPanel.action"
            case .selectByMask: return "selectionMask.action"
            case .invertSelection: return "selectionInvert.action"
            case .itemInfo: return "itemInformation.action"
            case .showHiddenFiles: return "files.showHiddenLocalFiles"
            case .copyPath: return "clipboard.copyPath"
            case .duplicate: return "duplicate.action"
            case .copyAs: return "copyAs.action"
            case .newFile: return "action.newFile"
            case .compareContents: return "contentComparison.action"
            case .compareBytes: return "byteComparison.action"
            case .comparePanels: return "comparison.action"
            case .checksum: return "checksum.action"
            case .folderSize: return "folderSize.action"
            case .folderSizes: return "folderSizes.action"
            case .symbolicLink: return "symbolicLink.action"
            case .testArchive: return "action.testArchive"
            case .quickView: return "quickView.action"
            case .showTrash: return "navigation.showTrash"
            }
        }
        /// Commands that target or display the inactive panel, so Quick View must end first (#227).
        var usesOtherPanel: Bool {
            switch self {
            case .copy, .move, .copyAs, .compareContents, .compareBytes, .comparePanels,
                 .swapPanels, .openInOtherPanel, .symbolicLink:
                true
            default:
                false
            }
        }
        var worksDuringTextEntry: Bool {
            switch self {
            case .newTab, .closeTab, .previousTab, .nextTab, .editPath, .refresh, .toggleTerminal: return true
            default: return false
            }
        }
        private var letterKeys: [KeyboardShortcuts.Key] {
            [.a, .b, .c, .d, .e, .f, .g, .h, .i, .j, .k, .l, .m, .n, .o, .p, .q, .r, .s, .t, .u, .v, .w, .x, .y, .z]
        }
    }

    func shortcut(_ command: Command) -> KeyboardShortcuts.Shortcut? {
        KeyboardShortcuts.getShortcut(for: command.name)
    }

    func menuShortcut(_ command: Command) -> KeyboardShortcut? {
        guard let shortcut = shortcut(command) else { return nil }
        return shortcut.toSwiftUI
    }

    func command(for event: NSEvent) -> Command? {
        guard let shortcut = KeyboardShortcuts.Shortcut(event: event) else { return nil }
        return Command.allCases.first { self.shortcut($0) == shortcut }
    }

    func validate(_ shortcut: KeyboardShortcuts.Shortcut, for command: Command, menu: NSMenu? = nil) -> KeyboardShortcuts.ValidationResult {
        guard let menuShortcut = shortcut.toSwiftUI else {
            return .disallow(reason: L10n.string("settings.shortcuts.commandRequired"))
        }
        let key = String(menuShortcut.key.character).lowercased()
        let functionCodes: Set<Int> = [122, 120, 99, 118, 96, 97, 98, 100, 101, 109, 103, 111]
        let functionKey = functionCodes.contains(shortcut.carbonKeyCode)
        let numberKey = [18, 19, 20, 21, 23, 22, 26, 28, 25, 29].contains(shortcut.carbonKeyCode)
        let reservedTextKeys = ["a", "c", "v", "x", "z"].contains(key)
        // A command may always record its own default again (⌘Z for Undo, ⌘↑ for Enclosing Folder).
        let ownDefault = shortcut == command.defaultShortcut
        guard ownDefault || (functionKey || shortcut.modifiers.contains(.command))
                && !reservedTextKeys
                && (functionKey || numberKey || key.count == 1 && (key.first!.isLetter || key == "[" || key == "]" || key == "."))
                && !(shortcut.carbonKeyCode == 2 && shortcut.modifiers == .command),
              !Self.fixedShortcuts.contains(shortcut) else {
            return .disallow(reason: L10n.string("settings.shortcuts.commandRequired"))
        }
        if Command.allCases.contains(where: { $0 != command && self.shortcut($0) == shortcut }) {
            return .disallow(reason: L10n.string("settings.shortcuts.conflict"))
        }
        // Close Tab shares the conventional key with the native Close Window item
        // in auxiliary windows. Exempt that action, while retaining every other conflict.
        if command == .closeTab, let menu = menu ?? NSApp?.mainMenu {
            func conflicts(in menu: NSMenu) -> Bool {
                menu.items.contains { item in
                    if let submenu = item.submenu, conflicts(in: submenu) { return true }
                    return item.keyEquivalent.lowercased() == shortcut.nsMenuItemKeyEquivalent?.lowercased()
                        && item.keyEquivalentModifierMask == shortcut.modifiers
                        && item.action != #selector(NSWindow.performClose(_:))
                        && item.title != L10n.string("tabs.closeActive")
                }
            }
            if conflicts(in: menu) { return .disallow(reason: L10n.string("settings.shortcuts.conflict")) }
        }
        return .allow
    }

    /// Second keys handled by the main window itself (⌘↓ opens like Return, ⌘⌫ moves to the
    /// Trash like F8). No command can be given them.
    static let fixedShortcuts: Set<KeyboardShortcuts.Shortcut> = [
        .init(.downArrow, modifiers: .command), .init(.delete, modifiers: .command)
    ]

    /// File commands never take undo or editing keys from an active text responder.
    static func contextAllows(_ command: Command, textInputFocused: Bool, terminalFocused: Bool, modalPresented: Bool) -> Bool {
        !modalPresented && (!terminalFocused || command == .toggleTerminal) && (!textInputFocused || command.worksDuringTextEntry)
    }

    enum MenuInvocation: Equatable { case perform, returnKeyToResponder, ignore }

    /// What a menu item of a `performMenuCommand` command does. Its own key obeys the main
    /// window's focus rules: a text field, the terminal or a sheet keeps the key (⌘↑, ⌘I).
    /// A choice with the mouse, by menu navigation or VoiceOver runs the command unless a
    /// modal window or sheet is open.
    static func menuInvocation(isOwnKeyEquivalent: Bool, canInvoke: Bool, modalPresented: Bool) -> MenuInvocation {
        if isOwnKeyEquivalent { return canInvoke ? .perform : .returnKeyToResponder }
        return modalPresented ? .ignore : .perform
    }

    func runMenuCommand(_ command: Command, model: AppModel) {
        let event = NSApp.currentEvent
        let isOwnKey = event?.type == .keyDown && event.flatMap { self.command(for: $0) } == command
        let modal = model.hasBlockingModalPresentation || NSApp.modalWindow != nil || NSApp.keyWindow?.sheetParent != nil
        switch Self.menuInvocation(isOwnKeyEquivalent: isOwnKey, canInvoke: canInvoke(command), modalPresented: modal) {
        case .perform: model.performMenuCommand(command)
        case .returnKeyToResponder:
            // The menu took the key only because its item stays enabled; give it back to the
            // focused responder, as if the menu had not had it.
            if let event, let responder = NSApp.keyWindow?.firstResponder { responder.keyDown(with: event) }
        case .ignore: break
        }
    }

    /// SwiftUI can defer command key-equivalent updates. Bind actual AppKit menu
    /// items through the library so recorder changes immediately update the menu.
    func bindMenuItems() {
        guard let menu = NSApp.mainMenu else { return }
        bindMenuItems(in: menu, mainWindowFocused: NSApp.keyWindow?.identifier?.rawValue == "main")
    }

    func bindMenuItems(in menu: NSMenu, mainWindowFocused: Bool = true) {
        // Places and disks in the Go menu carry user-chosen names, which may equal a command's title.
        let userNamedSections = Set(["menu.go.places", "menu.go.volumes"].map { L10n.string($0) })
        func visit(_ menu: NSMenu) {
            var inUserNamedSection = false
            for item in menu.items {
                if item.isSectionHeader || item.isSeparatorItem {
                    inUserNamedSection = item.isSectionHeader && userNamedSections.contains(item.title)
                    continue
                }
                // Only the main window routes Close through the customizable tab command.
                // Auxiliary windows keep the standard macOS Close Window shortcut.
                if item.action == #selector(NSWindow.performClose(_:)) {
                    item.keyEquivalent = mainWindowFocused ? "" : "w"
                    item.keyEquivalentModifierMask = .command
                }
                let command = inUserNamedSection ? nil : Command.allCases.first {
                    // Remote Trash is titled Delete too; never bind its key to text editing.
                    if item.action == #selector(NSText.delete(_:)) { return false }
                    if $0 == .undo {
                        return item.title == L10n.string("action.undo.empty")
                            || item.title.hasPrefix(L10n.string("action.undo", ""))
                    }
                    return $0.menuTitleKeys.contains { item.title == L10n.string($0) }
                }
                if let command {
                    if command == .closeTab && !mainWindowFocused {
                        item.setShortcut(nil)
                    } else {
                        item.setShortcut(for: command.name)
                    }
                }
                if let submenu = item.submenu { visit(submenu) }
            }
        }
        visit(menu)
    }

    func canInvoke(_ command: Command) -> Bool {
        let context = focusContext()
        guard context.mainWindowIsKey else { return false }
        return Self.contextAllows(command,
            textInputFocused: context.textInputFocused,
            terminalFocused: context.terminalFocused,
            modalPresented: context.modalPresented)
    }

    func restoreDefaults() {
        KeyboardShortcuts.reset(Command.allCases.map(defaultName))
        bindMenuItems()
        objectWillChange.send()
    }

    /// The command's library name with its own default as the initial shortcut. `name` may
    /// drop a later default that another command uses, so resets never go through it.
    @MainActor private func defaultName(_ command: Command) -> KeyboardShortcuts.Name {
        .init("rc-" + command.rawValue, initial: command.defaultShortcut)
    }

    /// True when the command's shortcut differs from its default, including a cleared one.
    @MainActor func isCustomized(_ command: Command) -> Bool {
        shortcut(command) != command.defaultShortcut
    }

    @MainActor var hasCustomShortcuts: Bool {
        Command.allCases.contains { isCustomized($0) }
    }

    /// Why the command cannot get its default back on its own: another command now uses it,
    /// and two commands never share a key.
    @MainActor func restoreDefaultConflict(_ command: Command) -> String? {
        guard let initial = command.defaultShortcut,
              case .disallow(let reason) = validate(initial, for: command) else { return nil }
        return reason
    }

    @MainActor func canRestoreDefault(_ command: Command) -> Bool {
        isCustomized(command) && restoreDefaultConflict(command) == nil
    }

    /// Gives one command its default back and leaves every other assignment alone.
    @MainActor func restoreDefault(_ command: Command) {
        guard canRestoreDefault(command) else { return }
        KeyboardShortcuts.reset([defaultName(command)])
        bindMenuItems()
        objectWillChange.send()
    }

    /// Restores every command's default only after the user confirms. Cancel is the first
    /// button, so Return, Enter and Escape keep the custom shortcuts.
    @MainActor @discardableResult
    func confirmAndRestoreDefaults() -> Bool {
        let alert = NSAlert()
        alert.alertStyle = .warning
        alert.messageText = L10n.string("settings.shortcuts.resetAll.title")
        alert.informativeText = L10n.string("settings.shortcuts.resetAll.message")
        // NSAlert gives a Cancel button Escape; Return must cancel too, never restore.
        alert.addButton(withTitle: L10n.string("dialog.cancel")).keyEquivalent = "\r"
        let restore = alert.addButton(withTitle: L10n.string("settings.shortcuts.resetAll.action"))
        restore.hasDestructiveAction = true
        restore.keyEquivalent = ""
        guard AppModel.presentPrompt(alert) == .alertSecondButtonReturn else { return false }
        restoreDefaults()
        return true
    }
}

extension Notification.Name {
    static let toggleTerminal = Notification.Name("RangeCommander.toggleTerminal")
}
