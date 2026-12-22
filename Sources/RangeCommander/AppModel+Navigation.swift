import Foundation
import CoreFoundation
import AppKit
import Darwin
import SwiftUI
import UniformTypeIdentifiers

extension AppModel {
    var leftPanel: PanelModel { activePanel(for: .left) }
    var rightPanel: PanelModel { activePanel(for: .right) }
    var active: PanelModel { activePanel(for: activePanel) }
    var inactive: PanelModel { activePanel(for: activePanel == .left ? .right : .left) }
    func isFTPDownloadBusy(for panel: PanelModel) -> Bool { ftpDownloadSourceTabID == panel.id && isFTPDownloadBusy }

    func tabs(for id: PanelID) -> [PanelModel] { id == .left ? leftTabs : rightTabs }

    func panelID(containing tabID: UUID) -> PanelID? {
        if leftTabs.contains(where: { $0.id == tabID }) { return .left }
        if rightTabs.contains(where: { $0.id == tabID }) { return .right }
        return nil
    }

    func activePanel(for id: PanelID) -> PanelModel {
        let tabs = self.tabs(for: id)
        let activeID = id == .left ? leftActiveTabID : rightActiveTabID
        return tabs.first(where: { $0.id == activeID }) ?? tabs[0]
    }

    func isActive(_ tab: PanelModel, in panelID: PanelID) -> Bool {
        activePanel(for: panelID).id == tab.id
    }

    func activateTab(_ tab: PanelModel, in panelID: PanelID) {
        guard tabs(for: panelID).contains(where: { $0.id == tab.id }) else { return }
        let previous = activePanel(for: panelID)
        if previous.id != tab.id {
            previous.hideQuickSearchOverlay()
            // Leaving a tab stops its folder sizes (#206); what was found stays, marked.
            previous.cancelFolderSizeCalculation()
        }
        if panelID == .left { leftActiveTabID = tab.id } else { rightActiveTabID = tab.id }
        activePanel = panelID
        if !tab.isQuickSearchPresented { tab.requestTableFocus() }
        persistPanelSession()
    }

    func createTab(in panelID: PanelID) {
        let current = activePanel(for: panelID)
        current.hideQuickSearchOverlay()
        current.cancelFolderSizeCalculation()
        let directory = current.isRemoteReadOnly ? FolderPermissionStore.userHomeDirectory : current.directory
        let tab = PanelModel(directory: directory, sortOrder: current.sortOrder, showHiddenLocalFiles: showHiddenLocalFiles)
        if panelID == .left { leftTabs.append(tab); leftActiveTabID = tab.id }
        else { rightTabs.append(tab); rightActiveTabID = tab.id }
        observeTabSession(tab)
        activePanel = panelID
        tab.requestTableFocus()
        persistPanelSession()
    }

    func setShowHiddenLocalFiles(_ showHidden: Bool) {
        guard showHiddenLocalFiles != showHidden else { return }
        showHiddenLocalFiles = showHidden
        sessionDefaults.set(showHidden, forKey: Self.showHiddenLocalFilesKey)
        for tab in leftTabs + rightTabs {
            tab.setShowHiddenLocalFiles(showHidden)
        }
    }

    /// Closing the last tab keeps the standard macOS window-close behavior.
    func closeActiveTabOrWindow(in window: NSWindow?) {
        guard window?.identifier?.rawValue == "main", !hasBlockingModalPresentation else { return }
        if tabs(for: activePanel).count > 1 {
            _ = closeTab(active, in: activePanel)
        } else {
            window?.performClose(nil)
        }
    }

    @discardableResult
    func closeTab(_ tab: PanelModel, in panelID: PanelID) -> Bool {
        let currentTabs = tabs(for: panelID)
        guard let index = currentTabs.firstIndex(where: { $0.id == tab.id }) else { return false }
        if (tab.isFTPRemote || tab.isSFTPRemote) && (ftpDownloadSourceTabID == tab.id || remoteTabHasTransfers(tab.id)) { return false }
        activePanel = panelID
        if smbTargetTabID == tab.id {
            let pendingSession = pendingSMBSession
            smbConnectTask?.cancel()
            smbConnectTask = nil
            smbConnectionGeneration += 1
            pendingSMBSession = nil
            smbTargetTabID = nil
            smbTargetPanelID = nil
            smbIsConnecting = false
            if let pendingSession { Task { await smbService.disconnect(pendingSession) } }
        }
        if currentTabs.count == 1 {
            let homeTab = PanelModel(
                directory: FolderPermissionStore.userHomeDirectory,
                showHiddenLocalFiles: showHiddenLocalFiles
            )
            replaceTabs([homeTab], activeID: homeTab.id, in: panelID)
            observeTabSession(homeTab)
        } else {
            var nextTabs = currentTabs
            nextTabs.remove(at: index)
            let wasActive = isActive(tab, in: panelID)
            let nextActiveID: UUID
            if wasActive {
                nextActiveID = nextTabs[min(index, nextTabs.count - 1)].id
            } else {
                nextActiveID = panelID == .left ? leftActiveTabID : rightActiveTabID
            }
            replaceTabs(nextTabs, activeID: nextActiveID, in: panelID)
        }
        tab.closeQuickSearch()
        tab.cancelLoading()
        tab.discardFolderSizes()
        tab.closeArchivesForTabClose()
        for viewer in viewers where viewer.archiveSourceTabID == tab.id {
            viewer.invalidateSource(message: L10n.string("viewer.error.archiveClosed"))
        }
        tab.onSessionStateChange = nil
        if tab.isFTPRemote, let session = tab.ftpSessionHandle, let service = tab.ftpServiceHandle {
            tab.detachRemote()
            Task { await service.disconnect(session) }
        } else if tab.isSFTPRemote, let service = tab.sftpServiceHandle {
            // Ends the session and its keep-alive (#216).
            tab.detachRemote()
            Task { await service.disconnect() }
        } else if tab.isRemoteReadOnly {
            tab.detachRemote()
        }
        if !active.isQuickSearchPresented { active.requestTableFocus(yieldingToOtherInput: true) }
        persistPanelSession()
        return true
    }

    func cycleTab(in panelID: PanelID, by offset: Int) {
        let values = tabs(for: panelID)
        guard values.count > 1, let index = values.firstIndex(where: { isActive($0, in: panelID) }) else { return }
        let nextIndex = (index + offset % values.count + values.count) % values.count
        activateTab(values[nextIndex], in: panelID)
    }

    func canMoveActiveTab(in panelID: PanelID, by offset: Int) -> Bool {
        let values = tabs(for: panelID)
        guard abs(offset) == 1, let index = values.firstIndex(where: { isActive($0, in: panelID) }) else { return false }
        return values.indices.contains(index + offset)
    }

    func moveActiveTab(in panelID: PanelID, by offset: Int) {
        guard canMoveActiveTab(in: panelID, by: offset) else { return }
        var values = tabs(for: panelID)
        let activeID = activePanel(for: panelID).id
        guard let index = values.firstIndex(where: { $0.id == activeID }) else { return }
        values.swapAt(index, index + offset)
        replaceTabs(values, activeID: activeID, in: panelID)
        persistPanelSession()
    }

    private func replaceTabs(_ tabs: [PanelModel], activeID: UUID, in panelID: PanelID) {
        let previous = self.tabs(for: panelID)
        let nextIDs = Set(tabs.map(\.id))
        for removed in previous where !nextIDs.contains(removed.id) {
            removed.closeArchivesForTabClose()
        }
        if panelID == .left { leftTabs = tabs; leftActiveTabID = activeID }
        else { rightTabs = tabs; rightActiveTabID = activeID }
    }

    func observeTabSession(_ panel: PanelModel) {
        panel.onSessionStateChange = { [weak self] in self?.persistPanelSession() }
        panel.isPanelActive = { [weak self, weak panel] in
            guard let panel else { return false }
            return self?.active === panel
        }
    }

    func savedActiveIndex(in tabs: [PanelModel], activeID: UUID) -> Int {
        let localTabs = tabs.filter { !$0.isRemoteReadOnly }
        return localTabs.firstIndex(where: { $0.id == activeID }) ?? 0
    }
    func panel(_ id: PanelID) -> PanelModel {
        activePanel(for: id)
    }

    func activate(_ id: PanelID, requestFocus: Bool = true) {
        if activePanel != id { active.hideQuickSearchOverlay() }
        activePanel = id
        if requestFocus && !active.isQuickSearchPresented {
            active.requestTableFocus()
        }
        persistPanelSession()
    }

    func pathFieldFocusChanged(_ focused: Bool, in id: PanelID) {
        if focused { activate(id, requestFocus: false) }
    }

    func addFavorite(for panelID: PanelID) {
        let target = panel(panelID)
        guard !target.isRemoteReadOnly else { return }
        favoriteFolders.add(target.directory)
    }

    func removeFavorite(_ favorite: FavoriteFolder) {
        favoriteFolders.remove(favorite)
    }

    func openFavorite(_ favorite: FavoriteFolder, in panelID: PanelID) {
        let target = panel(panelID)
        guard !target.isRemoteReadOnly else { return }
        activate(panelID)
        let message = L10n.string("favorites.openFailed", favorite.path)
        target.navigate(to: favorite.url, favoriteFailureMessage: message)
    }
    func open(_ entry: FileEntry) {
        let safeURL: URL
        do {
            safeURL = try active.validatedRemoteURL(entry.url)
        } catch {
            presentError(error.localizedDescription)
            return
        }
        if entry.isDirectory {
            activate(activePanel)
            active.navigate(to: safeURL)
            return
        }
        // Only an explicit Return enters an FTP or SFTP link to a folder (#190).
        if entry.isSymbolicLink, active.isFTPRemote || active.isSFTPRemote {
            activate(activePanel)
            active.enterRemoteLink(at: safeURL, named: entry.name)
            return
        }
        // A remote file is never run or handed to another application: the viewer shows it (#198).
        if active.isFTPRemote || active.isSFTPRemote {
            viewRemoteFile(entry)
            return
        }

        guard !active.isRemoteReadOnly else {
            presentError(L10n.string("error.remoteViewUnsupported"))
            return
        }
        // Only the extension decides: no archive probe on the main actor, and
        // ZIP-based documents open in their default application (#180).
        if ArchiveIndex.isBrowsableExtension(safeURL) {
            active.enterArchive(at: safeURL)
            return
        }
        activate(activePanel)
        guard openWithDefaultApplication(safeURL) else {
            presentError(L10n.string("error.openItem", entry.name))
            return
        }
    }
    /// "Open as Archive": one local file, outside an archive and remote panels.
    func canOpenSelectionAsArchive(in panel: PanelModel) -> Bool {
        guard !panel.isBrowsingArchive, !panel.isRemoteReadOnly, panel.selectedEntries.count == 1,
              let entry = panel.selectedEntries.first else { return false }
        return !entry.isDirectory && entry.url.isFileURL
    }

    /// Enters the selected file as an archive whatever its extension; the
    /// archive browser detects the format off the main actor and reports an
    /// unrecognized file through its usual error.
    func openSelectionAsArchive() {
        guard canOpenSelectionAsArchive(in: active), let entry = active.selectedEntries.first else { return }
        active.enterArchive(at: entry.url)
    }

    func openSelection() {
        if active.isLiveFilterActive && active.visibleSelectedItemCount == 0 { return }
        if active.parentRowSelected {
            active.goParent()
            return
        }
        if active.isBrowsingArchive { openArchiveSelection(in: activePanel); return }
        guard let selected = active.selectedEntries.first else { return }
        open(selected)
    }

    /// From the listing only (#187). On FTP/FTPS/SFTP one file is edited through a private copy
    /// (#219); a link there is refused, because uploading would replace it with a file.
    func editUnavailableReason(in panel: PanelModel) -> String? {
        if panel.isBrowsingArchive { return L10n.string("edit.disabled.archive") }
        let isServer = panel.isFTPRemote || panel.isSFTPRemote
        if (panel.isRemoteReadOnly && !isServer) || panel.smbLocation != nil { return L10n.string("edit.disabled.remote") }
        if isServer {
            guard panel.selectedEntries.count == 1, let entry = panel.selectedEntries.first,
                  !entry.isDirectory else { return L10n.string("edit.disabled.remoteSelection") }
            return entry.isSymbolicLink ? L10n.string("edit.disabled.remoteLink") : nil
        }
        guard panel.selectedEntries.count == 1, let entry = panel.selectedEntries.first,
              !entry.isDirectory, entry.url.isFileURL else { return L10n.string("edit.disabled.selection") }
        return nil
    }

    func editSelection() {
        guard editUnavailableReason(in: active) == nil, let entry = active.selectedEntries.first else { return }
        if active.isFTPRemote || active.isSFTPRemote {
            editRemoteFile(entry)
            return
        }
        let application = EditorApplicationChoice.application(
            configuredEditorPath: UserDefaults.standard.string(forKey: "editorApplicationPath") ?? "",
            contentType: try? entry.url.resourceValues(forKeys: [.contentTypeKey]).contentType,
            defaultTextEditor: { NSWorkspace.shared.urlForApplication(toOpen: .plainText) },
            defaultApplication: { NSWorkspace.shared.urlForApplication(toOpen: entry.url) }
        )
        guard let application else { presentError(L10n.string("error.openItem", entry.name)); return }
        NSWorkspace.shared.open([entry.url], withApplicationAt: application, configuration: NSWorkspace.OpenConfiguration()) { [weak self] _, error in
            if let error { DispatchQueue.main.async { self?.presentError(error.localizedDescription) } }
        }
    }

    func previewSelection() {
        if active.isBrowsingArchive { previewArchiveSelection(in: activePanel); return }
        // F3 belongs to the native Range Commander viewer. The legacy
        // PreviewService remains isolated for compatibility tests, but Quick
        // Look is never part of the application F3 flow.
        guard let selected = active.selectedEntries.first else { return }
        guard !active.isRemoteReadOnly || active.isFTPRemote || active.isSFTPRemote else {
            presentError(L10n.string("error.remoteViewUnsupported"))
            return
        }
        do {
            _ = try active.validatedRemoteURL(selected.url)
        } catch {
            presentError(error.localizedDescription)
            return
        }
        if active.isFTPRemote || active.isSFTPRemote {
            viewRemoteFile(selected)
            return
        }
        let viewer = ContentViewerModel(entry: selected)
        viewers.append(viewer)
        viewer.startLoading()
    }

    /// Largest remote file that the viewer downloads without asking first (#198).
    static let remoteViewerSizeLimit: Int64 = 100 * 1024 * 1024

    /// Opens one FTP or SFTP file in the built-in viewer from a private download (#198). A
    /// selected link to a file is looked up and read as in #190; nothing is written to the server.
    func viewRemoteFile(_ entry: FileEntry) {
        guard !isQuitting, let service = remoteService(for: active) else { return }
        guard !entry.isDirectory else {
            presentError(L10n.string("viewer.remote.folder", entry.name))
            return
        }
        do { try RemotePath.validateName(entry.name) } catch {
            presentError(error.localizedDescription)
            return
        }
        let path = entry.url.path
        guard entry.isSymbolicLink else {
            let size: Int64? = if case .knownRegularFile(let size) = entry.selectionSize { size } else { nil }
            openRemoteViewer(entry, size: size, service: service, path: path, followsLink: false)
            return
        }
        let link = RemoteEntry(name: entry.name, isDirectory: false, size: nil, modified: entry.modified,
                               isRegularFile: false, isSymbolicLink: true)
        Task { @MainActor [weak self] in
            do {
                let target = try await service.linkedFile(path, link: link)
                self?.openRemoteViewer(entry, size: target.size, service: service, path: path, followsLink: true)
            } catch {
                self?.presentError(error.localizedDescription)
            }
        }
    }

    /// Above the limit the user decides first. An unknown size (FTP links) does not ask:
    /// the window shows the bytes received and Cancel stops the download.
    private func openRemoteViewer(_ entry: FileEntry, size: Int64?, service: any RemoteTransferService,
                                  path: String, followsLink: Bool) {
        guard !isQuitting else { return }
        if let size, size > Self.remoteViewerSizeLimit {
            let alert = NSAlert()
            alert.alertStyle = .warning
            alert.messageText = L10n.string("viewer.remote.largeTitle", entry.name)
            alert.informativeText = L10n.string(
                "viewer.remote.largeMessage",
                FileEntry.formattedSize(size),
                FileEntry.formattedSize(Self.remoteViewerSizeLimit)
            )
            alert.addButton(withTitle: L10n.string("viewer.remote.download"))
            alert.addButton(withTitle: L10n.string("dialog.cancel"))
            guard Self.presentPrompt(alert) == .alertFirstButtonReturn else { return }
        }
        let viewerEntry = FileEntry(remoteURL: entry.url, name: entry.name, isDirectory: false, size: size, modified: entry.modified)
        let loader = RemoteContentViewerLoader(service: service, path: path, followsLink: followsLink,
                                               file: RemoteViewerFile(root: remoteViewerDirectory))
        let viewer = ContentViewerModel(entry: viewerEntry, loader: loader, downloadTotal: size)
        viewers.append(viewer)
        viewer.startLoading()
    }

    func closeViewer(id: UUID) {
        let viewer = viewers.first(where: { $0.id == id })
        viewer?.cancelLoading()
        viewer?.discardTemporaryFile()
        viewers.removeAll { $0.id == id }
    }

    /// Quitting removes the downloads of every open remote viewer (#198), also one still running.
    func discardRemoteViewerFiles() {
        for viewer in viewers {
            viewer.cancelLoading()
            viewer.discardTemporaryFile(includingPartialDownloads: true)
        }
    }

    /// Quitting removes every private nested-archive copy (#224), also one still extracting.
    func discardNestedArchiveFiles() {
        for tab in leftTabs + rightTabs {
            tab.discardNestedArchiveCopiesForQuit()
        }
        let copies = activeNestedArchiveCopies.values.flatMap { $0 }
        activeNestedArchiveLeases.removeAll()
        activeNestedArchiveCopies.removeAll()
        for copy in copies {
            copy.discardForQuit()
        }
    }

    /// Menu enablement from the listing only; `quickLookSelection` checks the files themselves.
    func canQuickLookSelection(in panelID: PanelID) -> Bool {
        let panel = activePanel(for: panelID)
        return !hasBlockingModalPresentation
            && QuickLookSelection.containsListedRegularLocalFile(
                in: panel.entries,
                selection: panel.selection,
                isRemote: panel.isRemoteReadOnly
            )
    }

    func quickLookSelection(in panelID: PanelID) {
        guard !hasBlockingModalPresentation else { return }
        let panel = activePanel(for: panelID)
        let files = QuickLookSelection.regularLocalFiles(
            in: panel.entries,
            selection: panel.selection,
            isRemote: panel.isRemoteReadOnly
        )
        guard !files.isEmpty else {
            // The listing showed a file, but none is a regular local file any more.
            if canQuickLookSelection(in: panelID) {
                presentError(PreviewServiceError.noPreviewableSelection.errorDescription)
            }
            return
        }
        previewService.show(items: files, from: panelID)
        presentError(previewService.lastError?.errorDescription)
    }

    @discardableResult
    func handleQuickLookShortcut(in panelID: PanelID) -> Bool {
        guard canQuickLookSelection(in: panelID) else { return false }
        quickLookSelection(in: panelID)
        return true
    }

    func goParent() {
        active.goParent()
    }

    func goHome() {
        guard !active.isRemoteReadOnly else { return }
        active.navigate(to: FolderPermissionStore.userHomeDirectory)
    }

    /// Names the panel that really shows an archive, not "both" when only one does (#245).
    private var otherPanelArchiveReason: String? {
        switch (leftPanel.isBrowsingArchive, rightPanel.isBrowsingArchive) {
        case (true, true): L10n.string("navigation.otherPanel.archive")
        case (true, false): L10n.string("navigation.otherPanel.archiveLeft")
        case (false, true): L10n.string("navigation.otherPanel.archiveRight")
        case (false, false): nil
        }
    }

    var openFolderInOtherPanelUnavailableReason: String? {
        if active.isRemoteReadOnly || inactive.isRemoteReadOnly {
            return L10n.string("navigation.otherPanel.remote")
        }
        if let archiveReason = otherPanelArchiveReason { return archiveReason }
        if active.isLoading || inactive.isLoading {
            return L10n.string("navigation.otherPanel.loading")
        }
        if active.loadError != nil || !active.directory.isFileURL || !inactive.directory.isFileURL {
            return L10n.string("navigation.otherPanel.unavailable")
        }
        return nil
    }

    var canOpenFolderInOtherPanel: Bool {
        !hasBlockingModalPresentation && openFolderInOtherPanelUnavailableReason == nil
    }

    func openFolderInOtherPanel() {
        guard canOpenFolderInOtherPanel else { return }
        // Navigate the existing target tab without activating it: file operations
        // must continue to use the original source and the updated destination.
        inactive.navigate(to: active.directory)
    }

    var swapPanelsUnavailableReason: String? {
        if active.isRemoteReadOnly || inactive.isRemoteReadOnly {
            return L10n.string("navigation.otherPanel.remote")
        }
        if let archiveReason = otherPanelArchiveReason { return archiveReason }
        if active.isLoading || inactive.isLoading {
            return L10n.string("navigation.otherPanel.loading")
        }
        if !active.canExchangeLocalNavigation || !inactive.canExchangeLocalNavigation {
            return L10n.string("navigation.swap.unavailable")
        }
        return nil
    }

    var canSwapPanels: Bool {
        !hasBlockingModalPresentation && swapPanelsUnavailableReason == nil
    }

    func swapPanels() {
        guard canSwapPanels else { return }
        guard PanelModel.exchangeLocalNavigation(leftPanel, rightPanel) else {
            presentError(L10n.string("navigation.swap.unavailable"))
            return
        }
        persistPanelSession()
    }

    func requestAccess(for panel: PanelModel) async {
        let isMountedSMB = panel.smbLocation != nil
        guard !panel.isRemoteReadOnly || isMountedSMB else {
            presentError(L10n.string("error.remoteWriteDenied"))
            return
        }
        let target = panel.permissionTarget ?? panel.directory
        let result = await requestFolderAccess(
            target,
            isMountedSMB ? L10n.string("permission.smbMessage") : nil,
            isMountedSMB
        )
        guard panelID(containing: panel.id) != nil, (panel.permissionTarget ?? panel.directory) == target,
              !Task.isCancelled else { return }
        guard result.isGranted else {
            presentError(result.message)
            return
        }
        panel.navigate(to: target)
    }

    func refresh() {
        for panel in leftTabs + rightTabs { panel.refreshListing() }
    }
    func openQuickSearch() {
        active.openQuickSearch()
    }

    var canSelectByMask: Bool {
        !hasBlockingModalPresentation && active.selectionUnavailableReason == nil
    }

    var canInvertSelection: Bool {
        !hasBlockingModalPresentation && active.selectionUnavailableReason == nil
    }

    func invertSelection() {
        guard !hasBlockingModalPresentation, NSApp.modalWindow == nil else { return }
        if !active.invertVisibleSelection() {
            presentError(active.selectionUnavailableReason)
        }
    }

    func selectByMask() {
        guard !hasBlockingModalPresentation, NSApp.modalWindow == nil else { return }
        let panel = active
        guard panel.selectionUnavailableReason == nil else {
            presentError(panel.selectionUnavailableReason)
            return
        }
        let alert = NSAlert()
        alert.messageText = L10n.string("selectionMask.action")
        alert.informativeText = L10n.string("selectionMask.scope",
            L10n.string(activePanel == .left ? "panel.left" : "panel.right"), panel.quickSearchMatches.count)
            + "\n\n" + L10n.string("selectionMask.syntax")
        alert.addButton(withTitle: L10n.string("selectionMask.replace"))
        alert.addButton(withTitle: L10n.string("selectionMask.add"))
        alert.addButton(withTitle: L10n.string("selectionMask.remove"))
        alert.addButton(withTitle: L10n.string("dialog.cancel")).keyEquivalent = "\u{1b}"
        let field = NSTextField(string: "*")
        field.frame = NSRect(x: 0, y: 26, width: 400, height: 24)
        field.placeholderString = L10n.string("selectionMask.placeholder")
        field.setAccessibilityLabel(L10n.string("selectionMask.field"))
        let count = NSTextField(labelWithString: "")
        count.frame = NSRect(x: 0, y: 0, width: 400, height: 20)
        let accessory = NSView(frame: NSRect(x: 0, y: 0, width: 400, height: 50))
        accessory.addSubview(field)
        accessory.addSubview(count)
        let updateCount = { count.stringValue = L10n.string("selectionMask.count", panel.maskMatchCount(field.stringValue)) }
        updateCount()
        let observer = NotificationCenter.default.addObserver(forName: NSControl.textDidChangeNotification, object: field, queue: .main) { _ in
            updateCount()
        }
        defer { NotificationCenter.default.removeObserver(observer) }
        alert.accessoryView = accessory
        alert.window.initialFirstResponder = field
        let mode: SelectionMaskMode
        switch Self.presentPrompt(alert) {
        case .alertFirstButtonReturn: mode = .replace
        case .alertSecondButtonReturn: mode = .add
        case .alertThirdButtonReturn: mode = .remove
        default: return
        }
        if !panel.applySelectionMask(field.stringValue, mode: mode) {
            presentError(panel.selectionUnavailableReason ?? L10n.string("selectionMask.empty"))
        }
    }
}

/// #202: the menu commands that can be given a key. The menu, its key and the main window's
/// key handler use the same availability and the same action. Availability reads only the
/// panels' loaded state, never the disk (#187).
extension AppModel {
    private var activeExportCapability: FileExportCapability {
        .resolve(isRemoteReadOnly: active.isRemoteReadOnly, isMountedSMB: active.smbLocation != nil,
                 isBrowsingArchive: active.isBrowsingArchive)
    }

    func canPerformMenuCommand(_ command: AppShortcuts.Command) -> Bool {
        switch command {
        case .back: return active.canGoBack
        case .forward: return active.canGoForward
        case .home: return !active.isRemoteReadOnly
        case .parentFolder: return !hasBlockingModalPresentation && active.canGoParent
        case .swapPanels: return canSwapPanels
        case .openInOtherPanel: return canOpenFolderInOtherPanel
        case .selectByMask: return canSelectByMask
        case .invertSelection: return canInvertSelection
        case .itemInfo: return canShowItemInformation(in: active, capability: activeExportCapability)
        case .showHiddenFiles: return true
        case .copyPath: return canCopySelectedPaths(in: active)
        case .duplicate: return canDuplicateSelection(in: active)
        case .copyAs: return canInvokeCopyAs
        case .newFile: return !hasBlockingModalPresentation && canCreateNewFile(in: active)
        case .compareContents: return canStartFileContentComparison
        case .compareBytes: return canStartFileByteComparison
        case .comparePanels: return canStartFolderComparison
        case .checksum: return checksumUnavailableReason(in: active) == nil
        case .folderSize: return canStartFolderSize(in: active, capability: activeExportCapability)
        case .folderSizes: return canCalculateFolderSizes(in: active, capability: activeExportCapability)
        case .symbolicLink:
            return !hasBlockingModalPresentation && symbolicLinkUnavailableReason(in: active, panelID: activePanel) == nil
        case .testArchive:
            return archiveTestUnavailableReason(in: active) == nil
        case .quickView:
            return !hasBlockingModalPresentation
        case .showTrash:
            return !hasBlockingModalPresentation
        default: return false
        }
    }

    func performMenuCommand(_ command: AppShortcuts.Command) {
        guard canPerformMenuCommand(command) else { return }
        if command.usesOtherPanel { endQuickViewForOtherPanelTarget() }
        switch command {
        case .back: active.goBack()
        case .forward: active.goForward()
        case .home: goHome()
        case .parentFolder: goParent()
        case .swapPanels: swapPanels()
        case .openInOtherPanel: openFolderInOtherPanel()
        case .selectByMask: selectByMask()
        case .invertSelection: invertSelection()
        case .itemInfo: showItemInformation(in: active, panelID: activePanel, capability: activeExportCapability)
        case .showHiddenFiles: setShowHiddenLocalFiles(!showHiddenLocalFiles)
        case .copyPath: copySelectedPaths(in: active)
        case .duplicate: duplicateSelection(in: active)
        case .copyAs: copyAsSelection()
        case .newFile: openNewFileSheet(in: active, panelID: activePanel)
        case .compareContents: startFileContentComparison()
        case .compareBytes: startFileByteComparison()
        case .comparePanels: startFolderComparison()
        case .checksum: startChecksum(in: active)
        case .folderSize: startFolderSize(in: active, capability: activeExportCapability)
        case .folderSizes: calculateFolderSizes(in: active, capability: activeExportCapability)
        case .symbolicLink: openSymbolicLinkSheet(in: active, panelID: activePanel)
        case .testArchive: testArchiveSelection(in: active, panelID: activePanel)
        case .quickView: toggleQuickView()
        case .showTrash: showTrashInFinder()
        default: break
        }
    }

    /// Asks the system to show the user's Trash in Finder without listing, reading, or modifying it (#228).
    func showTrashInFinder() {
        guard !hasBlockingModalPresentation else { return }
        guard let trashURL = try? trashLocationProvider(), trashOpener(trashURL) else {
            presentError(L10n.string("navigation.showTrash.failed"))
            return
        }
    }

    /// Copy Path in the Edit menu (⌥⌘C) and in the file context menu.
    func canCopySelectedPaths(in panel: PanelModel) -> Bool {
        !hasBlockingModalPresentation && !panel.isBrowsingArchive && !panel.selectedEntries.isEmpty
    }

    /// The selected items' paths, one per line.
    func copySelectedPaths(in panel: PanelModel) {
        guard canCopySelectedPaths(in: panel) else { return }
        fileClipboardPasteboard.clearContents()
        fileClipboardPasteboard.setString(panel.selectedEntries.map(\.url.path).joined(separator: "\n"), forType: .string)
    }
}

/// Which application F4 opens a local file with.
enum EditorApplicationChoice {
    /// The configured editor applies only to text, otherwise the system's default text editor.
    /// Any other file, including one of an unknown type, opens with its own default application.
    /// Only the resolver that the decision needs is called.
    static func application(configuredEditorPath: String, contentType: UTType?,
                            defaultTextEditor: () -> URL?, defaultApplication: () -> URL?) -> URL? {
        guard contentType?.conforms(to: .text) == true else { return defaultApplication() }
        return configuredEditorPath.isEmpty ? defaultTextEditor() : URL(fileURLWithPath: configuredEditorPath)
    }
}
