import SwiftUI

struct FunctionKeyBar: View {
    let model: AppModel
    @ObservedObject private var shortcuts = AppShortcuts.shared

    var body: some View {
        HStack(spacing: 6) {
            ForEach(AppShortcuts.Command.functionBarCommands, id: \.self) { command in
                Button {
                    guard shortcuts.canInvoke(command) else { return }
                    model.performFileCommand(command)
                } label: {
                    HStack(spacing: 5) {
                        Text(shortcuts.displayLabel(command))
                            .monospaced()
                        Text(L10n.string(model.functionBarTitleKey(command)))
                    }
                    .frame(maxWidth: .infinity)
                    .lineLimit(1)
                }
                // The model is read first, so its availability is always observed (#247).
                .disabled(!model.canPerformFileCommand(command) || !shortcuts.canInvoke(command))
                .help(model.functionBarHelp(command))
                .accessibilityIdentifier("functionKeyBar." + command.rawValue)
            }
        }
        .font(.system(size: 12))
        .buttonStyle(FunctionKeyButtonStyle())
        .controlSize(.small)
        .fixedSize(horizontal: false, vertical: true)
        .accessibilityElement(children: .contain)
        .accessibilityLabel(L10n.string("settings.showFunctionKeyBar"))
    }
}

extension AppShortcuts.Command {
    static let functionBarCommands: [Self] = [.rename, .viewer, .edit, .copy, .move, .newFolder, .trash]

    var menuTitleKeys: [String] {
        switch self {
        case .copy: [titleKey, "toolbar.extract"]
        case .trash: [titleKey, "ftp.delete.confirmAction"]
        // The menu item is titled by the transfer's state.
        case .pauseTransfer: [titleKey, "transfers.menu.pause", "transfers.menu.resume"]
        default: [titleKey]
        }
    }

    var functionBarTitleKey: String {
        switch self {
        case .rename: "toolbar.rename"
        case .copy: "toolbar.copy"
        case .move: "toolbar.move"
        case .newFolder: "toolbar.newFolder"
        case .trash: "toolbar.trash"
        default: titleKey
        }
    }
}

extension AppShortcuts {
    func displayLabel(_ command: Command) -> String {
        shortcut(command)?.description ?? L10n.string("help.shortcut.unassigned")
    }
}

extension AppModel {
    func functionBarTitleKey(_ command: AppShortcuts.Command) -> String {
        if command == .copy && active.isBrowsingArchive { return "toolbar.extract" }
        if command == .trash && (active.isFTPRemote || active.isSFTPRemote) { return "ftp.delete.confirmAction" }
        return command.functionBarTitleKey
    }

    /// The help of a function-key bar button: why it is disabled, or what it does in this panel.
    func functionBarHelp(_ command: AppShortcuts.Command) -> String {
        if let reason = fileCommandDisabledReason(command) { return reason }
        return L10n.string(command == .copy && active.isBrowsingArchive ? "archive.selected.help" : command.titleKey)
    }

    func fileCommandMenuTitleKey(_ command: AppShortcuts.Command) -> String {
        let contextualTitle = functionBarTitleKey(command)
        return contextualTitle == command.functionBarTitleKey ? command.titleKey : contextualTitle
    }

    func fileCommandDisabledReason(_ command: AppShortcuts.Command) -> String? {
        guard [.edit, .copy, .move, .trash].contains(command), !canPerformFileCommand(command) else { return nil }
        if command == .edit { return editUnavailableReason(in: active) }
        if hasBlockingModalPresentation { return L10n.string("command.disabled.unavailable") }
        if command == .copy && active.isBrowsingArchive { return archiveExtractionUnavailableReason ?? L10n.string("command.disabled.unavailable") }
        if (command == .copy || command == .move) && inactive.isBrowsingArchive { return L10n.string("command.disabled.archiveTarget") }
        let isServer = { (panel: PanelModel) in panel.isFTPRemote || panel.isSFTPRemote }
        if (command == .copy || command == .move) && isServer(active) && isServer(inactive) {
            return L10n.string(command == .move ? "remote.move.serverToServer" : "remote.transfer.serverToServer")
        }
        // A server panel is a writable destination for a transfer (#218).
        if (command == .copy || command == .move) && inactive.isRemoteReadOnly && !isServer(inactive) {
            return L10n.string("command.disabled.readOnlyTarget")
        }
        if (command == .move || command == .trash) && active.isBrowsingArchive { return L10n.string("archive.panel.unavailable") }
        if (command == .move || command == .trash) && active.isRemoteReadOnly && !canMutateFTPActivePanel { return L10n.string("command.disabled.readOnlySource") }
        if active.selectedEntries.isEmpty { return L10n.string("command.disabled.selection") }
        return L10n.string("command.disabled.unavailable")
    }

    /// Shared by the menu, function-key bar and keyboard router.
    func canPerformFileCommand(_ command: AppShortcuts.Command) -> Bool {
        guard !hasBlockingModalPresentation else { return false }
        switch command {
        case .rename: return canRenameActiveSelection
        case .viewer: return active.isBrowsingArchive ? active.archiveSelection.count == 1 : !active.selectedEntries.isEmpty
        case .edit: return editUnavailableReason(in: active) == nil
        case .copy: return canInvokeCopySelection
        case .move: return !active.selectedEntries.isEmpty && canMoveSelection && canAcceptFileOperationInput
        case .newFolder: return canCreateDirectoryInActivePanel
        case .trash: return canDeleteActiveSelection
        default: return false
        }
    }

    func performFileCommand(_ command: AppShortcuts.Command) {
        guard canPerformFileCommand(command) else { return }
        if command.usesOtherPanel { endQuickViewForOtherPanelTarget() }
        switch command {
        case .rename: openSingleRenameSheet()
        case .viewer: previewSelection()
        case .edit: editSelection()
        case .copy: copySelectionFromShortcut()
        case .move: moveSelection()
        case .newFolder: openNewFolderSheet()
        case .trash: requestTrash()
        default: break
        }
    }
}

struct FunctionKeyButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.colorScheme) private var colorScheme

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .foregroundStyle(Self.labelColor(isEnabled: isEnabled, colorScheme: colorScheme))
            .padding(.vertical, 4)
            .background(Color.primary.opacity(Self.backgroundOpacity(isEnabled: isEnabled, isPressed: configuration.isPressed)),
                        in: RoundedRectangle(cornerRadius: 5))
    }

    /// A disabled button uses the system disabled-control text colour, which follows
    /// the appearance but not the window's key state.
    static func labelColor(isEnabled: Bool, colorScheme: ColorScheme) -> Color {
        guard isEnabled else { return Color(nsColor: .disabledControlTextColor) }
        return colorScheme == .dark ? Color.white.opacity(1) : Color.black.opacity(0.9)
    }

    /// A disabled button gets a fainter background and no press feedback.
    static func backgroundOpacity(isEnabled: Bool, isPressed: Bool) -> Double {
        guard isEnabled else { return 0.05 }
        return isPressed ? 0.18 : 0.09
    }
}
