import AppKit

/// Folders and files opened from outside the app: a Dock drop, Finder's Open With or `open -a` (#205).
struct ExternalOpenRequest {
    let urls: [URL]
    /// A request from the launch opens in a new tab, so that the restored tabs stay as they were.
    let opensNewTab: Bool
}

/// What one opened URL shows in a panel.
enum ExternalOpenTarget: Sendable, Equatable {
    case folder(URL)
    /// The parent folder, with this item selected.
    case item(in: URL, name: String)
    case failure(String)

    /// Reads only the opened path itself. A missing path is an error; an unreadable folder is
    /// left to the panel, which offers to choose it and so grant access.
    nonisolated static func resolve(_ url: URL) -> ExternalOpenTarget {
        let item = url.standardizedFileURL
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: item.path, isDirectory: &isDirectory) else {
            return .failure(L10n.string("externalOpen.missing", item.path))
        }
        if isDirectory.boolValue { return .folder(URL(fileURLWithPath: item.path, isDirectory: true)) }
        return .item(in: item.deletingLastPathComponent(), name: item.lastPathComponent)
    }
}

extension AppModel {
    /// Rules: only `file://` URLs open; nothing is passed to another app. The first one opens in
    /// the active tab of the active panel and each further one in a new tab there, which ends up
    /// active. An archive or remote tab is never navigated away: the folder opens in a new local
    /// tab. While a sheet, alert or modal window is open the request waits and is applied, with
    /// any error message, after it closes.
    func requestExternalOpen(_ urls: [URL], opensNewTab: Bool = false, modalWindowOpen: Bool = false) {
        guard !urls.isEmpty else { return }
        pendingExternalOpens.append(ExternalOpenRequest(urls: urls, opensNewTab: opensNewTab))
        resumeExternalOpen(modalWindowOpen: modalWindowOpen)
    }

    /// Starts the next waiting request if nothing modal is open. Returns true while a request is
    /// still waiting or being opened, so that the caller tries again later.
    @discardableResult
    func resumeExternalOpen(modalWindowOpen: Bool = false) -> Bool {
        guard externalOpenTask == nil else { return true }
        guard !pendingExternalOpens.isEmpty else { return false }
        guard !isExternalOpenHeldBySheet, !modalWindowOpen else { return true }
        let request = pendingExternalOpens.removeFirst()
        externalOpenTask = Task { [weak self] in
            await self?.performExternalOpen(request)
            guard let self else { return }
            externalOpenTask = nil
            resumeExternalOpen(modalWindowOpen: isAppModalWindowOpen())
        }
        return true
    }

    /// Every sheet of the main window, including Compare Folders, the mirror recovery question and
    /// the list of replaced originals, which `hasBlockingModalPresentation` leaves out.
    var isExternalOpenHeldBySheet: Bool {
        hasBlockingModalPresentation || folderComparisonPresentation != nil || mirrorRecoveryJournal != nil
            || replacedOriginalsPresentation != nil
    }

    private func performExternalOpen(_ request: ExternalOpenRequest) async {
        let fileURLs = request.urls.filter(\.isFileURL)
        var targets: [ExternalOpenTarget] = []
        for url in fileURLs {
            do {
                targets.append(try await BoundedFileSystemWork.metadata(for: url).run(timeout: 2) {
                    ExternalOpenTarget.resolve(url)
                })
            } catch {
                targets.append(.failure(L10n.string("externalOpen.unavailable", url.standardizedFileURL.path)))
            }
        }
        // A sheet may have opened meanwhile: wait for it again rather than show anything over it.
        guard !isExternalOpenHeldBySheet else {
            pendingExternalOpens.insert(request, at: 0)
            return
        }
        var failures: [String] = []
        if fileURLs.isEmpty { failures.append(L10n.string("externalOpen.unsupported")) }
        var opened = 0
        for target in targets {
            switch target {
            case .folder(let directory):
                openExternalTarget(directory, selecting: nil, inNewTab: request.opensNewTab || opened > 0)
                opened += 1
            case .item(let directory, let name):
                openExternalTarget(directory, selecting: name, inNewTab: request.opensNewTab || opened > 0)
                opened += 1
            case .failure(let message):
                failures.append(message)
            }
        }
        if !failures.isEmpty { presentError(failures.joined(separator: "\n")) }
    }

    private func openExternalTarget(_ directory: URL, selecting name: String?, inNewTab: Bool) {
        let current = active
        if !inNewTab, !current.isRemoteReadOnly, !current.isBrowsingArchive, current.directory.isFileURL {
            current.openFromOutside(directory, selecting: name)
            activate(activePanel)
            return
        }
        current.hideQuickSearchOverlay()
        // Leaving a tab stops its folder sizes, as in createTab (#206).
        current.cancelFolderSizeCalculation()
        let tab = PanelModel(directory: directory, sortOrder: current.sortOrder, showHiddenLocalFiles: showHiddenLocalFiles)
        if let name { tab.selectWhenLoaded(named: name) }
        if activePanel == .left { leftTabs.append(tab); leftActiveTabID = tab.id }
        else { rightTabs.append(tab); rightActiveTabID = tab.id }
        observeTabSession(tab)
        tab.requestTableFocus()
        persistPanelSession()
    }
}

/// Share… in the File menu and the item context menu (#205).
extension AppModel {
    /// The selected items of a local panel, from its loaded listing only (#187).
    func shareableURLs(in panel: PanelModel) -> [URL] {
        guard !isExternalOpenHeldBySheet, !panel.isBrowsingArchive, !panel.isFTPRemote, !panel.isSFTPRemote else { return [] }
        let capability = FileExportCapability.resolve(isRemoteReadOnly: panel.isRemoteReadOnly,
                                                      isMountedSMB: panel.smbLocation != nil,
                                                      isBrowsingArchive: panel.isBrowsingArchive)
        let entries = panel.selectedEntries
        let urls = entries.compactMap(capability.fileURL(for:))
        return urls.count == entries.count ? urls : []
    }

    func canShareSelection(in panel: PanelModel) -> Bool { !shareableURLs(in: panel).isEmpty }

    func shareSelection(in panel: PanelModel, panelID: PanelID) {
        let urls = shareableURLs(in: panel)
        guard !urls.isEmpty else { return }
        sharePresenter(urls, panelID)
    }
}

/// Shows the system Share menu beside the panel's file list.
@MainActor
enum SharePicker {
    static func present(_ urls: [URL], panelID: PanelID) {
        // After the menu has closed and the panel has taken focus.
        DispatchQueue.main.async {
            guard let window = NSApp.windows.first(where: { $0.identifier?.rawValue == "main" && $0.isVisible }),
                  let content = window.contentView else { return }
            let lists = listViews(in: content).sorted {
                $0.convert($0.bounds, to: nil).minX < $1.convert($1.bounds, to: nil).minX
            }
            let anchor = (panelID == .left ? lists.first : lists.last) ?? content
            NSSharingServicePicker(items: urls).show(relativeTo: anchorRect(in: anchor), of: anchor, preferredEdge: .maxX)
        }
    }

    private static func listViews(in view: NSView) -> [NSView] {
        if view.isHiddenOrHasHiddenAncestor { return [] }
        if view is FileTableView.ContextFileTableView || view is FileIconGridView.CollectionView { return [view] }
        return view.subviews.flatMap(listViews(in:))
    }

    /// The first selected row or item when it is visible, otherwise the visible list.
    private static func anchorRect(in view: NSView) -> NSRect {
        let visible = view.visibleRect
        var selected = NSRect.zero
        if let table = view as? NSTableView, let row = table.selectedRowIndexes.first {
            selected = table.rect(ofRow: row)
        } else if let collection = view as? NSCollectionView, let path = collection.selectionIndexPaths.first {
            selected = collection.layoutAttributesForItem(at: path)?.frame ?? .zero
        }
        let rect = selected.intersection(visible)
        return rect.isEmpty ? visible : rect
    }
}
