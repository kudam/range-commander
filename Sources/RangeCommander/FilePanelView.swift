import AppKit
import SwiftUI
import UniformTypeIdentifiers

private struct CapacityTaskID: Equatable {
    let directory: URL
    let isRemote: Bool
}

@MainActor
final class SharedCapacityStore: ObservableObject {
    static let shared = SharedCapacityStore()
    @Published private(set) var values: [String: String] = [:]

    func update(_ text: String, for volume: String) { values[volume] = text }
}

struct FilePanelView: View {
    /// The archive format and compression filter line, with the libarchive words that mean
    /// "no compression" translated (#245). Other libarchive names stay as reported.
    static func archiveMetadataText(format: String, filter: String?, locale: Locale = .current) -> String {
        let uncompressed = "(" + L10n.string("archive.panel.uncompressed", locale: locale) + ")"
        let format = format.replacingOccurrences(of: "(uncompressed)", with: uncompressed)
        let filter = filter.flatMap { $0 == "none" ? nil : $0 } ?? L10n.string("archive.panel.noFilter", locale: locale)
        return L10n.string("archive.panel.metadata", locale: locale, format, filter)
    }

    @Bindable var panel: PanelModel
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.colorSchemeContrast) private var contrast
    @Environment(\.accessibilityDifferentiateWithoutColor) private var differentiateWithoutColor
    @State private var isEditingPath = false
    @State private var pathDraft = ""
    @State private var pathFocusRequest = 0
    @State private var activeTabBounds: CGRect = .zero
    @State private var capacityVolume: String?
    @ObservedObject private var capacityStore = SharedCapacityStore.shared
    let appModel: AppModel
    let volumeStore: LocalVolumeStore
    let showsVolumeBar: Bool
    let panelID: PanelID
    let tabs: [PanelModel]
    let isActive: Bool
    let onActivate: () -> Void
    let onOpen: (FileEntry) -> Void
    let onRequestAccess: () -> Void
    let onDetachRemote: () -> Void
    let onSelectTab: (PanelModel) -> Void
    let onNewTab: () -> Void
    let onCloseTab: (PanelModel) -> Void
    let onPreviousTab: () -> Void
    let onNextTab: () -> Void
    let onQuickLook: () -> Void
    let isFTPDownloadBusy: (PanelModel) -> Bool

    private var statusText: String {
        guard let notice = panel.remoteSkippedNotice ?? panel.archiveNamesNotice else { return panelStatusText }
        return panelStatusText + " · " + notice
    }

    private var panelStatusText: String {
        if let loadError = panel.loadError { return loadError }
        if let progress = panel.nestedExtractionProgress {
            return L10n.string("archive.nested.extractingStatus", progress.name)
        }
        if let browser = panel.archiveBrowser {
            if browser.isLoading { return L10n.string("status.loading") }
            if let error = browser.errorMessage { return error }
            return archiveStatusText
        }
        if panel.isLoading { return L10n.string("status.loading") }
        if let loadError = panel.loadError { return loadError }
        if !panel.quickSearchQuery.isEmpty {
            return L10n.string(
                "status.filteredPanelItems",
                L10n.string(panelID == .left ? "panel.left" : "panel.right"),
                panel.visibleEntries.count,
                panel.entries.count
            )
        }
        return L10n.string("status.items", panel.visibleEntries.count)
    }

    private var selectionSummaryText: String {
        let summary = panel.selectionSummary
        if summary.visibleCount == 0 && summary.hiddenCount == 0 { return "" }
        let total = panel.isBrowsingArchive ? panel.visibleArchiveItemCount : panel.visibleEntries.count
        return summary.text(totalCount: total, showsHidden: panel.isLiveFilterActive)
    }

    private var footerText: String {
        [selectionSummaryText, capacityVolume.flatMap { capacityStore.values[$0] } ?? ""].filter { !$0.isEmpty }.joined(separator: " · ")
    }

    private func refreshCapacity() async {
        capacityVolume = nil
        guard !panel.isFTPRemote, !panel.isSFTPRemote else { return }
        let directory = panel.directory
        while !Task.isCancelled {
            let result = try? await BoundedFileSystemWork.metadata(for: directory).run(key: directory.path) {
                let path = directory.standardizedFileURL.path
                let mounts = try MountedVolumeTable.read()
                guard let mount = mounts.filter({ path == $0.url.path || path.isPath(below: $0.url.path) })
                    .max(by: { $0.url.path.count < $1.url.path.count }) else { throw FileSystemWorkError.unavailable }
                let freshDirectory = URL(fileURLWithPath: directory.path, isDirectory: true)
                let values = try freshDirectory.resourceValues(forKeys: [.volumeAvailableCapacityKey, .volumeTotalCapacityKey])
                guard let free = values.volumeAvailableCapacity, let total = values.volumeTotalCapacity else { throw FileSystemWorkError.unavailable }
                let format = { (value: Int) in FileEntry.formattedSize(Int64(value)) }
                return (mount.url.path, L10n.string("selectionSummary.capacity", format(free), format(total)))
            }
            guard !Task.isCancelled, panel.directory == directory else { return }
            if let (volume, text) = result {
                capacityStore.update(text, for: volume)
                capacityVolume = volume
            } else {
                capacityVolume = nil
            }
            do { try await Task.sleep(for: .seconds(3)) }
            catch { return }
        }
    }

    private var archiveStatusText: String {
        if !panel.quickSearchQuery.isEmpty {
            return L10n.string("status.filteredPanelItems",
                L10n.string(panelID == .left ? "panel.left" : "panel.right"),
                panel.visibleArchiveItemCount, panel.archiveBrowser?.visibleItems.count ?? 0)
        }
        return L10n.string("status.items", panel.visibleArchiveItemCount)
    }

    private var statusColor: Color {
        if panel.archiveBrowser?.errorMessage != nil { return .red }
        return panel.loadError == nil ? .secondary : .red
    }

    private var archiveStatus: (label: String, help: String)? {
        if let browser = panel.archiveBrowser {
            let displayFormat: String
            let name = browser.archiveURL.lastPathComponent.lowercased()
            if name.hasSuffix(".zip") { displayFormat = "ZIP" }
            else if name.hasSuffix(".7z") { displayFormat = "7z" }
            else if name.hasSuffix(".tar.xz") || name.hasSuffix(".txz") { displayFormat = "TAR (xz)" }
            else if name.hasSuffix(".tar.gz") || name.hasSuffix(".tgz") { displayFormat = "TAR (gzip)" }
            else if name.hasSuffix(".tar.bz2") || name.hasSuffix(".tbz2") { displayFormat = "TAR (bzip2)" }
            else { displayFormat = "TAR" }
            return (
                L10n.string("archive.panel.status", L10n.string("archive.panel.format", displayFormat), L10n.string("status.readOnly")),
                Self.archiveMetadataText(format: browser.detectedFormat ?? displayFormat, filter: browser.detectedFilter)
                    + "\n" + L10n.string("archive.panel.unavailable")
            )
        }
        return nil
    }

    private struct Breadcrumb: Identifiable {
        let title: String
        let path: String
        let id: String
        var archiveComponents: [String]? = nil
    }

    private var breadcrumbs: [Breadcrumb] {
        if !panel.archiveBreadcrumbs.isEmpty {
            return panel.archiveBreadcrumbs.map { crumb in
                switch crumb.address {
                case .directory(let url):
                    return Breadcrumb(title: crumb.title, path: url.path, id: "filesystem-" + url.path)
                case .archive(_, let components):
                    return Breadcrumb(title: crumb.title, path: crumb.address.path, id: "archive-" + crumb.address.path,
                                      archiveComponents: components)
                }
            }
        }
        let localRoot = PanelPathRoot.local(for: panel.directory.path)
        let rootPath = panel.breadcrumbRootPath ?? localRoot.path
        let root = Breadcrumb(title: panel.isRemoteReadOnly ? (panel.remoteLabel ?? L10n.string("remote.location")) : localRoot.title, path: rootPath, id: "filesystem-root")
        let normalizedRoot = rootPath == "/" ? "/" : rootPath.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let normalizedCurrent = panel.pathText.trimmingCharacters(in: CharacterSet(charactersIn: "/"))
        let serverPath = panel.isFTPRemote || panel.isSFTPRemote
        let relativePath: String
        if normalizedRoot == "/" || normalizedRoot.isEmpty {
            relativePath = normalizedCurrent
        } else if normalizedCurrent == normalizedRoot {
            relativePath = ""
        } else if serverPath {
            let prefix = (normalizedRoot + "/").unicodeScalars
            let current = normalizedCurrent.unicodeScalars
            relativePath = current.starts(with: prefix) ? String(current.dropFirst(prefix.count)) : normalizedCurrent
        } else if let below = normalizedCurrent.pathBelow(normalizedRoot) {
            relativePath = below
        } else {
            relativePath = normalizedCurrent
        }
        var path = rootPath == "/" ? "" : rootPath
        let components = serverPath
            ? RemotePath.components(relativePath)
            : relativePath.split(separator: "/").map(String.init)
        let children = components.map { component -> Breadcrumb in
            path = path == "/" || path.isEmpty ? "/" + component : path + "/" + component
            return Breadcrumb(title: component, path: path, id: "filesystem-\(path)")
        }
        return [root] + children
    }

    var body: some View {
        VStack(spacing: 5) {
            if showsVolumeBar {
                LocalVolumeBar(panel: panel, appModel: appModel, store: volumeStore,
                               onActivate: onActivate, onDetachRemote: onDetachRemote)
            }

            VStack(spacing: 0) {
            PanelTabStrip(
                panelID: panelID,
                tabs: tabs,
                activeTab: panel,
                isActivePane: isActive,
                isFTPDownloadBusy: isFTPDownloadBusy,
                onSelect: onSelectTab,
                onNew: onNewTab,
                onClose: onCloseTab,
                onPrevious: onPreviousTab,
                onNext: onNextTab,
                acceptsDrops: appModel.acceptsFileDrop(on:),
                onExternalDrop: appModel.submitExternalFileDrop
            )
            .onPreferenceChange(ActiveTabBoundsPreferenceKey.self) { bounds in
                activeTabBounds = bounds
            }

            VStack(spacing: 0) {
                breadcrumbRow
                if let browser = panel.archiveBrowser, panel.archiveNavigationAddress != nil {
                    let activeArchive = browser.archiveURL
                    HStack {
                        Text(activeArchive.lastPathComponent).lineLimit(1).truncationMode(.middle)
                        Spacer()
                        Button(L10n.string("action.testArchive")) {
                            onActivate()
                            appModel.testArchivesFromPanel([activeArchive], source: panelID)
                        }
                        .disabled(appModel.hasBlockingModalPresentation || !appModel.guardMutationAvailable()
                                  || panel.isExtractingNestedArchive || browser.isLoading)
                        .help(appModel.archiveTestUnavailableReason(in: panel) ?? L10n.string("archive.test.help"))
                        Button(L10n.string("archive.extract.all")) {
                            onActivate()
                            appModel.extractArchiveFromPanel(activeArchive, source: panelID, chooseDestination: true, otherPanel: true)
                        }
                        .disabled(panel.isExtractingNestedArchive || browser.isLoading)
                        .help(L10n.string("archive.extract.all.help"))
                        Button(L10n.string("archive.close")) { panel.leaveArchive() }
                    }
                    .padding(.horizontal, 8).padding(.vertical, 4)
                }

            if panel.isQuickSearchPresented {
                HStack(spacing: 6) {
                    Image(systemName: "magnifyingglass")
                        .foregroundStyle(.secondary)
                    QuickSearchField(
                        text: $panel.quickSearchQuery,
                        placeholder: L10n.string("quickSearch.placeholder"),
                        focusRequest: panel.quickSearchFocusRequest,
                        selectsTextOnFocus: panel.quickSearchFocusSelectsText,
                        onPrevious: { panel.moveQuickSearchPreview(by: -1) },
                        onNext: { panel.moveQuickSearchPreview(by: 1) },
                        onConfirm: {
                            onActivate()
                            appModel.openSelection()
                        },
                        onCancel: panel.cancelQuickSearch
                    )
                    .frame(maxWidth: .infinity)
                    .frame(height: 22)
                    .accessibilityLabel(L10n.string("quickSearch.action"))
                    .help(L10n.string("quickSearch.help"))

                    if !panel.quickSearchQuery.isEmpty && (panel.isBrowsingArchive ? panel.visibleArchiveItemCount == 0 : panel.visibleEntries.isEmpty) {
                        Text(L10n.string("quickSearch.noMatches"))
                            .font(.caption)
                            .foregroundStyle(.secondary)
                            .lineLimit(1)
                        Button(L10n.string("quickSearch.clear")) { panel.quickSearchQuery = "" }
                            .buttonStyle(.borderless)
                    }

                    Button(action: panel.closeQuickSearch) {
                        Image(systemName: "xmark.circle.fill")
                    }
                    .buttonStyle(.borderless)
                    .help(L10n.string("quickSearch.close"))
                    .accessibilityLabel(L10n.string("quickSearch.close"))
                }
                .padding(.horizontal, 7)
                .padding(.vertical, 4)
                .background(.ultraThinMaterial, in: RoundedRectangle(cornerRadius: 8, style: .continuous))
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
            }

            ZStack {
                if let browser = panel.archiveBrowser {
                    ArchivePanelContents(
                        model: browser,
                        selection: $panel.archiveSelection,
                        filterQuery: panel.quickSearchQuery,
                        quickSearchPreviewID: panel.isLiveFilterActive ? panel.quickSearchPreviewID : nil,
                        onFocusChange: panel.focusQuickSearchEntry,
                        isActive: isActive,
                        parentRowSelected: panel.parentRowSelected,
                        sortOrder: panel.archiveSortOrder,
                        onActivate: onActivate,
                        onGoParent: panel.goParent,
                        onParentSelection: panel.setParentRowSelected,
                        onSort: { key, ascending in panel.setArchiveSortOrder(for: key, ascending: ascending) },
                        onOpenSelection: { appModel.openArchiveSelection(in: panelID) },
                        onPreviewSelection: { appModel.previewArchiveSelection(in: panelID) },
                        onExtractSelection: { onActivate(); appModel.extractSelectedArchiveEntries() },
                        extractionUnavailableReason: appModel.archiveExtractionUnavailableReason,
                        dropEndpoint: FileTableDropEndpoint(panelID: panelID, tabID: panel.id,
                                                            directory: panel.directory, capability: .unavailable),
                        acceptsDrops: appModel.acceptsFileDrop(on:),
                        onExternalDropRejected: { appModel.presentError($0) },
                        panelAccessibilityLabel: panelAccessibilityLabel,
                        revealSelectionRequest: panel.revealSelectionRequest,
                        tableFocusRequest: panel.tableFocusRequest,
                        // The archive's list replaces the folder's list that had the keys (#253).
                        onListingAppear: {
                            if !panel.isQuickSearchPresented && !isEditingPath {
                                panel.requestTableFocus(yieldingToOtherInput: true)
                            }
                        },
                        nestedExtractionProgress: panel.nestedExtractionProgress,
                        onCancelNestedExtraction: { _ = panel.cancelNestedExtraction() }
                    )
                } else {
                    entriesTable
                    if panel.entries.isEmpty && !panel.canGoParent {
                        emptyState.contextMenu { blankAreaMenu }
                    }
                }
            }

            VStack(alignment: .leading, spacing: 2) {
                HStack {
                    Text(statusText)
                        .foregroundStyle(statusColor)
                    Spacer()
                    if panel.needsTrashFullDiskAccess {
                        Button(L10n.string("navigation.openFullDiskAccess")) {
                            if let url = URL(string: "x-apple.systempreferences:com.apple.settings.PrivacySecurity.extension?Privacy_AllFiles") {
                                NSWorkspace.shared.open(url)
                            }
                        }
                    }
                    if let archiveStatus {
                        Label(archiveStatus.label, systemImage: "lock.doc")
                            .foregroundStyle(.secondary)
                            .help(archiveStatus.help)
                    } else if panel.isFTPRemote {
                        Label(L10n.string("status.ftpCapabilities.short"), systemImage: "network")
                            .foregroundStyle(.secondary)
                            .help(L10n.string("status.ftpCapabilities"))
                    } else if panel.isSFTPRemote {
                        Label(L10n.string("status.sftpCapabilities.short"), systemImage: "network")
                            .foregroundStyle(.secondary)
                            .help(L10n.string("remote.mutation.noUndo"))
                    } else if panel.isRemoteReadOnly {
                        Label(L10n.string("status.readOnly"), systemImage: "lock")
                            .foregroundStyle(.secondary)
                            .help(L10n.string("status.smbReadOnly"))
                    }
                }
                let footer = footerText
                Text(footer)
                    .foregroundStyle(.secondary)
                    .lineLimit(2)
                    .fixedSize(horizontal: false, vertical: true)
                    .help(footer + "\n" + L10n.string("selectionSummary.help"))
                    .task(id: CapacityTaskID(directory: panel.directory, isRemote: panel.isFTPRemote || panel.isSFTPRemote)) { await refreshCapacity() }
            }
            .font(.system(size: 12))
            .padding(.horizontal, 8)
            .padding(.vertical, 3)
            .frame(minHeight: 42)
            .contentShape(Rectangle())
            .onTapGesture { onActivate() }
            }
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(
                GlassPalette.pane(for: colorScheme),
                in: PaneSurfaceShape()
            )
            .overlay {
                let outline = GlassPalette.paneOutline(isActive: isActive, for: colorScheme, contrast: contrast,
                                                       differentiateWithoutColor: differentiateWithoutColor)
                PaneOutline(activeTabLeadingEdge: activeTabBounds.minX, activeTabTrailingEdge: activeTabBounds.maxX)
                    .stroke(outline.color, lineWidth: outline.lineWidth)
                    .allowsHitTesting(false)
            }
            .clipShape(PaneSurfaceShape())
            .contentShape(Rectangle())
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .onAppear { panel.startObservingDirectory() }
        .onDisappear { panel.stopObservingDirectory() }
        .onChange(of: panel.directory) { _, _ in panel.updateDirectoryObservation() }
        .onChange(of: panel.isBrowsingArchive) { _, browsing in
            panel.updateDirectoryObservation()
            // The folder's new list replaces the archive's list that had the keys (#253).
            if !browsing && isActive && !panel.usesIconGrid && !panel.isQuickSearchPresented && !isEditingPath {
                panel.requestTableFocus(yieldingToOtherInput: true)
            }
        }
        .onChange(of: panel.isRemoteReadOnly) { _, _ in panel.updateDirectoryObservation() }
        .onChange(of: isActive) { _, active in
            if !active && isEditingPath { cancelPathEditing() }
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            panel.refreshAutomatically()
        }
        .onChange(of: panel.pathEditSignal) { previous, current in
            if current.panelID != previous.panelID {
                isEditingPath = false
            } else if current.requestsEditing(after: previous) {
                beginPathEditing()
            }
        }
    }

    private var breadcrumbRow: some View {
        HStack(spacing: 6) {
            if isEditingPath {
                PathTextField(
                    text: $pathDraft,
                    placeholder: L10n.string("field.path"),
                    focusRequest: pathFocusRequest,
                    allowsCompletion: !panel.isFTPRemote && !panel.isSFTPRemote && !panel.isBrowsingArchive,
                    showHidden: panel.showHiddenLocalFiles,
                    onFocusChange: { appModel.pathFieldFocusChanged($0, in: panelID) },
                    onSubmit: {
                        submitPathDraft()
                        isEditingPath = false
                        panel.requestTableFocus()
                    },
                    onCancel: {
                        cancelPathEditing()
                        // Escape gives the keys back to this panel's list (#253). Closing the
                        // field because the other panel became active must not take them back.
                        panel.requestTableFocus()
                    }
                )
                .fixedSize(horizontal: false, vertical: true)
                .padding(.horizontal, 5)
                .frame(maxWidth: .infinity)
                .frame(height: 20)
                .background(.regularMaterial, in: RoundedRectangle(cornerRadius: 4))
                .overlay(RoundedRectangle(cornerRadius: 4).strokeBorder(Color.accentColor, lineWidth: 1))
                .help(archivePathHelp)
            } else {
                breadcrumbTrail
                Spacer(minLength: 4)
                PanelQuickAccessMenu(
                    model: appModel, panel: panel, panelID: panelID, isActive: isActive
                )
                if !panel.isBrowsingArchive {
                    Button {
                        appModel.activate(panelID, requestFocus: false)
                        beginPathEditing()
                    } label: {
                        Image(systemName: "pencil")
                            .font(.system(size: 12))
                            .frame(width: 24, height: 21)
                    }
                    .buttonStyle(.plain)
                    .foregroundStyle(.secondary)
                    .accessibilityLabel(L10n.string("navigation.editPath"))
                    .help(L10n.string("navigation.editPath"))
                }
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, 8)
        .frame(height: 21)
        .background(Color.accentColor.opacity(isActive ? (colorScheme == .dark ? 0.20 : 0.10) : 0))
        .contentShape(Rectangle())
        .contextMenu {
            Button(L10n.string("breadcrumb.copyFullCurrentPath")) {
                copyToPasteboard(currentPathForCopy)
            }
        }
        .help(currentPathForCopy)
        .onTapGesture {
            onActivate()
        }
    }

    private var breadcrumbTrail: some View {
        let shortestHiddenCount = max(0, breadcrumbs.count - 2)
        return ViewThatFits(in: .horizontal) {
            ForEach(0...shortestHiddenCount, id: \.self) { hiddenCount in
                // The shortest trail must be able to truncate. Otherwise a long folder
                // name makes the whole pane wider than its side of the split.
                breadcrumbTrail(hiddenCount: hiddenCount)
                    .fixedSize(horizontal: hiddenCount < shortestHiddenCount, vertical: false)
            }
        }
        .help(currentPathForCopy)
        .contextMenu {
            Button(L10n.string("breadcrumb.copyFullCurrentPath")) {
                copyToPasteboard(currentPathForCopy)
            }
        }
    }

    /// The chevron between path components only decorates; VoiceOver would read the symbol
    /// as "Forward" (#246).
    private var breadcrumbSeparator: some View {
        Image(systemName: "chevron.forward")
            .font(.system(size: 8, weight: .medium))
            .foregroundStyle(.tertiary)
            .accessibilityHidden(true)
    }

    private func breadcrumbTrail(hiddenCount: Int) -> some View {
        let crumbs = breadcrumbs
        return HStack(spacing: 4) {
            ForEach(Array(crumbs.enumerated()), id: \.element.id) { index, crumb in
                if index == 0 || index > hiddenCount {
                    if index > 0 {
                        breadcrumbSeparator
                    }
                    breadcrumbButton(crumb, index: index, count: crumbs.count)
                } else if index == 1 {
                    breadcrumbSeparator
                    Menu("…") {
                        ForEach(Array(crumbs[1...hiddenCount])) { hidden in
                            Button(hidden.title) { navigate(to: hidden) }
                        }
                        Divider()
                        Button(L10n.string("breadcrumb.copyFullCurrentPath")) {
                            copyToPasteboard(currentPathForCopy)
                        }
                    }
                    .menuStyle(.borderlessButton)
                    .fixedSize()
                    .help(currentPathForCopy)
                    .contextMenu {
                        Button(L10n.string("breadcrumb.copyFullCurrentPath")) {
                            copyToPasteboard(currentPathForCopy)
                        }
                    }
                }
            }
        }
    }

    private func navigate(to crumb: Breadcrumb) {
        onActivate()
        if let components = crumb.archiveComponents { panel.navigateArchiveBreadcrumb(to: components) }
        else { panel.navigate(toPath: crumb.path) }
    }

    private func breadcrumbButton(_ crumb: Breadcrumb, index: Int, count: Int) -> some View {
        Button { navigate(to: crumb) } label: {
            HStack(spacing: 4) {
                if index == 0 {
                    Image(systemName: "internaldrive").foregroundStyle(Color.secondary)
                }
                Text(crumb.title)
            }
            .font(.system(size: 12.25, weight: index == count - 1 ? .medium : .regular))
            .foregroundStyle(index == count - 1 ? Color.primary : Color.secondary)
            .lineLimit(1)
        }
        .buttonStyle(.plain)
        .help(crumb.path.isEmpty ? crumb.title : crumb.path)
        .accessibilityLabel(crumb.title)
        .contextMenu {
            Button(L10n.string("breadcrumb.copyPathHere")) { copyToPasteboard(pathThrough: crumb) }
            Button(L10n.string("breadcrumb.copyFullCurrentPath")) { copyToPasteboard(currentPathForCopy) }
        }
    }

    private var currentPathForCopy: String { panel.currentNavigationAddress.path }

    private func copyToPasteboard(pathThrough breadcrumb: Breadcrumb) {
        copyToPasteboard(breadcrumb.path)
    }

    private func copyToPasteboard(_ path: String) {
        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        pasteboard.setString(path, forType: .string)
    }

    private func beginPathEditing() {
        pathDraft = currentPathForCopy
        isEditingPath = true
        pathFocusRequest &+= 1
    }

    private func submitPathDraft() {
        if case .archive(let archive, _) = panel.currentNavigationAddress,
           pathDraft == archive.path || pathDraft.isPath(below: archive.path) {
            let suffix = pathDraft.pathBelow(archive.path) ?? ""
            panel.navigateArchiveBreadcrumb(to: suffix.unicodeScalars.split(separator: "/").map(String.init))
        } else {
            panel.pathText = pathDraft
            panel.navigateFromPath()
        }
    }

    private func cancelPathEditing() {
        isEditingPath = false
    }

    private var archivePathBinding: Binding<String> {
        Self.pathEditorBinding(for: panel)
    }

    /// Local edits must read back the draft, not the last committed address.
    /// Archive addresses remain read-only; breadcrumbs provide navigation.
    static func pathEditorBinding(for panel: PanelModel) -> Binding<String> {
        Binding(
            get: { panel.isBrowsingArchive ? panel.currentNavigationAddress.path : panel.pathText },
            set: { panel.pathText = $0 }
        )
    }

    private var archivePathHelp: String { panel.currentNavigationAddress.path }

    private var panelAccessibilityLabel: String {
        PanelAccessibility.label(panelID: panelID, location: panel.accessibilityLocationName, isActive: isActive)
    }

    private var entriesTable: some View {
        let configuration = FileTableView(
            entries: panel.visibleEntries,
            panelID: panelID,
            selection: $panel.selection,
            showsParentRow: panel.canGoParent,
            parentRowSelected: panel.parentRowSelected,
            quickSearchPreviewID: panel.isLiveFilterActive ? panel.quickSearchPreviewID : nil,
            quickSearchQuery: panel.quickSearchQuery,
            isActive: isActive,
            exportCapability: exportCapability,
            dropEndpoint: FileTableDropEndpoint(
                panelID: panelID,
                tabID: panel.id,
                directory: panel.directory,
                capability: exportCapability
            ),
            acceptsDrops: appModel.acceptsFileDrop(on:),
            onInternalDrop: appModel.submitInternalFileDrop,
            onExternalDrop: appModel.submitExternalFileDrop,
            onExternalDropRejected: { appModel.presentError($0) },
            colorScheme: colorScheme,
            onActivate: onActivate,
            onGoParent: panel.goParent,
            onParentSelection: panel.setParentRowSelected,
            onOpen: onOpen,
            sortOrder: panel.sortOrder,
            onSort: { key, ascending in
                panel.setSortOrder(for: key, ascending: ascending)
            },
            onFocusChange: panel.focusQuickSearchEntry,
            focusResetRequest: panel.locationFocusResetRequest,
            tableFocusRequest: panel.tableFocusRequest,
            revealSelectionRequest: panel.revealSelectionRequest,
            onCopy: { appModel.copySelectionToClipboard(in: panelID) },
            onPaste: { appModel.pasteClipboard(in: panelID) },
            finderTagRevision: panel.finderTagRevision,
            onExtendedMetadataChange: panel.setShowsExtendedFileMetadata,
            panelAccessibilityLabel: panelAccessibilityLabel,
            folderSizes: panel.folderSizes
        )
        return Group {
            if panel.usesIconGrid {
                FileIconGridView(configuration: configuration)
            } else {
                configuration
            }
        }
        .contextMenu {
            if panel.selectedEntries.isEmpty {
                blankAreaMenu
            } else {
                itemMenu
            }
        }
    }

    @ViewBuilder
    private var blankAreaMenu: some View {
        Button(L10n.string("action.newFolder")) { onActivate(); appModel.openNewFolderSheet() }
            .disabled(!appModel.canCreateDirectoryInActivePanel)
        Button(L10n.string("action.newFile")) {
            onActivate()
            appModel.openNewFileSheet(in: panel, panelID: panelID)
        }
        .disabled(!appModel.canCreateNewFile(in: panel))
        Divider()
        // With nothing selected, every visible folder (#206).
        Button(L10n.string("folderSizes.action")) { onActivate(); appModel.calculateFolderSizes(in: panel, capability: exportCapability) }
            .disabled(!appModel.canCalculateFolderSizes(in: panel, capability: exportCapability))
        Divider()
        Button(L10n.string("clipboard.pasteFiles")) { appModel.pasteClipboard(in: panelID) }
            .disabled(!appModel.acceptsFileDrop(on: panelID) || !appModel.hasFileClipboardContents
                      || panel.isRemoteReadOnly || panel.isBrowsingArchive
                      || !appModel.canAcceptFileOperationInput || appModel.isFileOperationQueuePaused)
        Button(L10n.string("clipboard.moveHere")) { appModel.pasteClipboard(in: panelID, moveHere: true) }
            .disabled(!appModel.acceptsFileDrop(on: panelID) || !appModel.hasFileClipboardContents
                      || panel.isRemoteReadOnly || panel.isBrowsingArchive
                      || !appModel.canAcceptFileOperationInput || appModel.isFileOperationQueuePaused)
    }

    @ViewBuilder
    private var itemMenu: some View {
        Button(L10n.string("action.open")) {
            onActivate()
            if let entry = panel.selectedEntries.first { onOpen(entry) }
        }.disabled(panel.selectedEntries.count != 1)
        Button(L10n.string("action.edit")) { onActivate(); appModel.performFileCommand(.edit) }
            .disabled(appModel.hasBlockingModalPresentation || appModel.editUnavailableReason(in: panel) != nil)
            .help(appModel.editUnavailableReason(in: panel) ?? L10n.string("action.edit"))
        if panel.isRemoteReadOnly || panel.smbLocation != nil { Text(L10n.string("edit.disabled.remote")) }
        Button(L10n.string("checksum.action")) { onActivate(); appModel.startChecksum(in: panel) }
            .disabled(appModel.checksumUnavailableReason(in: panel) != nil)
            .help(appModel.checksumUnavailableReason(in: panel) ?? L10n.string("checksum.title"))
        if let reason = appModel.checksumUnavailableReason(in: panel) { Text(reason) }
        Button(L10n.string("itemInformation.action")) {
            onActivate()
            appModel.showItemInformation(in: panel, panelID: panelID, capability: exportCapability)
        }
        .disabled(!appModel.canShowItemInformation(in: panel, capability: exportCapability))
        Button(action: onQuickLook) {
            Label(L10n.string("quickLook.action"), systemImage: "eye")
        }
        .disabled(!appModel.canQuickLookSelection(in: panelID))
        if let fileURL = FileContextMenuEligibility.openWithURL(for: panel.selectedEntries, capability: exportCapability) {
            Menu(L10n.string("context.openWith")) {
                ForEach(NSWorkspace.shared.urlsForApplications(toOpen: fileURL).sorted { $0.lastPathComponent.localizedStandardCompare($1.lastPathComponent) == .orderedAscending }, id: \.absoluteString) { applicationURL in
                    Button(FileManager.default.displayName(atPath: applicationURL.path)) {
                        openWith(applicationURL, fileURL: fileURL)
                    }
                }
                Divider()
                Button(L10n.string("context.openWithOther")) {
                    chooseOpenWithApplication(for: fileURL, sourcePanelID: panelID, sourceTabID: panel.id)
                }
            }
        }
        if appModel.canOpenSelectionAsArchive(in: panel) {
            Button(L10n.string("archive.openAsArchive")) { onActivate(); appModel.openSelectionAsArchive() }
                .disabled(appModel.hasBlockingModalPresentation)
        }
        let archives = FileContextMenuEligibility.extractableArchiveURLs(
            for: panel.selectedEntries, isRemoteReadOnly: panel.isRemoteReadOnly, isBrowsingArchive: panel.isBrowsingArchive)
        if !archives.isEmpty {
            Button(L10n.string("archive.extract.here")) {
                onActivate()
                appModel.extractArchivesFromPanel(archives, source: panelID, chooseDestination: false, otherPanel: false)
            }
            Button(L10n.string("archive.extract.other")) {
                onActivate()
                appModel.extractArchivesFromPanel(archives, source: panelID, chooseDestination: false, otherPanel: true)
            }
            Button(L10n.string("action.testArchive")) {
                onActivate()
                appModel.testArchivesFromPanel(archives, source: panelID)
            }
            .disabled(appModel.hasBlockingModalPresentation || !appModel.guardMutationAvailable())
            .help(appModel.archiveTestUnavailableReason(in: panel) ?? L10n.string("archive.test.help"))
        }
        if !panel.isBrowsingArchive, !panel.isRemoteReadOnly, !panel.isFTPRemote, !panel.isSFTPRemote,
           !MountedVolumeTable.isPossiblyNetwork(panel.directory) {
            Menu(L10n.string("tags.title")) {
                Menu(L10n.string("tags.add")) {
                    ForEach(FinderTagColor.allCases, id: \.rawValue) { color in
                        Button { appModel.editFinderTags(in: panel, color: color, adding: true) } label: {
                            Label(color.title, systemImage: "circle.fill").foregroundStyle(Color(nsColor: color.nsColor))
                        }
                    }
                }
                Menu(L10n.string("tags.remove")) {
                    ForEach(FinderTagColor.allCases, id: \.rawValue) { color in
                        Button(color.title) { appModel.editFinderTags(in: panel, color: color, adding: false) }
                    }
                }
            }
            .disabled(!appModel.canEditFinderTags(in: panel))
        }
        let finderURLs = FileContextMenuEligibility.filesystemURLs(for: panel.selectedEntries, capability: exportCapability)
        if !finderURLs.isEmpty {
            Button(L10n.string("context.showInFinder")) {
                NSWorkspace.shared.activateFileViewerSelecting(finderURLs)
            }
        }
        Button(L10n.string("share.action")) { onActivate(); appModel.shareSelection(in: panel, panelID: panelID) }
            .disabled(!appModel.canShareSelection(in: panel))
        Divider()
        Button(L10n.string("context.copyToOtherPane")) { onActivate(); appModel.performFileCommand(.copy) }
            .disabled(panel.selectedEntries.isEmpty || !appModel.canAcceptFileOperationInput || !appModel.canTransferSelection)
        Button(L10n.string("context.moveToOtherPane")) { onActivate(); appModel.performFileCommand(.move) }
            .disabled(panel.selectedEntries.isEmpty || !appModel.canAcceptFileOperationInput || !appModel.canMoveSelection)
        Button(L10n.string("action.rename")) { onActivate(); appModel.openSingleRenameSheet() }
            .disabled(!appModel.canRenameActiveSelection)
        Button(L10n.string(panel.isFTPRemote || panel.isSFTPRemote ? "ftp.delete.confirmAction" : "action.moveToTrash"), role: .destructive) { onActivate(); appModel.requestTrash() }
            .disabled(!appModel.canDeleteActiveSelection)
        Divider()
        Button(L10n.string("clipboard.copyFiles")) {
            appModel.copySelectionToClipboard(in: panelID)
        }.disabled(panel.selectedEntries.isEmpty || panel.isRemoteReadOnly || panel.isBrowsingArchive)
        Menu(L10n.string("context.more")) {
            Button(L10n.string("folderSize.action")) { onActivate(); appModel.startFolderSize(in: panel, capability: exportCapability) }
                .disabled(!appModel.canStartFolderSize(in: panel, capability: exportCapability))
            Button(L10n.string("folderSizes.action")) { onActivate(); appModel.calculateFolderSizes(in: panel, capability: exportCapability) }
                .disabled(!appModel.canCalculateFolderSizes(in: panel, capability: exportCapability))
            Button(L10n.string("copyAs.action")) { onActivate(); appModel.performMenuCommand(.copyAs) }
                .disabled(panel.selectedEntries.isEmpty || !appModel.canAcceptFileOperationInput)
            Button(L10n.string("duplicate.action")) { onActivate(); appModel.duplicateSelection(in: panel) }
                .disabled(!appModel.canDuplicateSelection(in: panel))
            Button(L10n.string("symbolicLink.action")) { onActivate(); appModel.performMenuCommand(.symbolicLink) }
                .disabled(appModel.hasBlockingModalPresentation
                          || appModel.symbolicLinkUnavailableReason(in: panel, panelID: panelID) != nil)
                .help(appModel.symbolicLinkUnavailableReason(in: panel, panelID: panelID) ?? L10n.string("symbolicLink.help"))
            Button(L10n.string("delete.permanent.action"), role: .destructive) { onActivate(); appModel.requestPermanentDelete() }
                .disabled(!appModel.canPermanentlyDeleteActiveSelection)
            Button(L10n.string("context.copyPath")) { appModel.copySelectedPaths(in: panel) }
                .disabled(!appModel.canCopySelectedPaths(in: panel))
        }
    }

    private func chooseOpenWithApplication(for fileURL: URL, sourcePanelID: PanelID, sourceTabID: UUID) {
        let chooser = NSOpenPanel()
        chooser.title = L10n.string("context.openWithOther")
        chooser.prompt = L10n.string("context.openWith")
        chooser.allowedContentTypes = [.application]
        chooser.canChooseFiles = true
        chooser.canChooseDirectories = false
        chooser.allowsMultipleSelection = false
        chooser.treatsFilePackagesAsDirectories = false
        guard chooser.runModal() == .OK, let applicationURL = chooser.url,
              appModel.tabs(for: sourcePanelID).contains(where: { $0.id == sourceTabID }) else { return }
        openWith(applicationURL, fileURL: fileURL)
    }

    private func openWith(_ applicationURL: URL, fileURL: URL) {
        guard fileURL.isFileURL, FileManager.default.isReadableFile(atPath: fileURL.path) else { return }
        NSWorkspace.shared.open([fileURL], withApplicationAt: applicationURL, configuration: NSWorkspace.OpenConfiguration()) { _, error in
            if let error { DispatchQueue.main.async { appModel.presentError(error.localizedDescription) } }
        }
    }

    private var exportCapability: FileExportCapability {
        FileExportCapability.resolve(
            isRemoteReadOnly: panel.isRemoteReadOnly,
            isMountedSMB: panel.smbLocation != nil,
            isBrowsingArchive: panel.isBrowsingArchive
        )
    }

    @ViewBuilder
    private var emptyState: some View {
        VStack(spacing: 8) {
            if panel.isLoading {
                ProgressView()
                Text(L10n.string("empty.loading"))
                    .font(.headline)
            } else {
                Image(systemName: panel.loadError == nil ? "folder" : "exclamationmark.triangle")
                    .font(.system(size: 28))
                    .foregroundStyle(panel.loadError == nil ? Color.secondary : Color.red)
                Text(panel.loadError == nil ? L10n.string("empty.folder") : L10n.string("empty.unavailable"))
                    .font(.headline)
                if let loadError = panel.loadError {
                    Text(loadError)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .multilineTextAlignment(.center)
                        .lineLimit(3)
                    if !panel.needsTrashFullDiskAccess {
                        Button(L10n.string("action.chooseFolder"), action: onRequestAccess)
                            .buttonStyle(.borderedProminent)
                    }
                }
            }
        }
        .padding(24)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }
}
