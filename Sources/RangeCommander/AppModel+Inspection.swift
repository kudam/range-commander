import Foundation
import CoreFoundation
import AppKit
import Combine
import Darwin
import SwiftUI
import UniformTypeIdentifiers

enum ItemInformationStatus: Equatable {
    case loading
    case loaded(ItemInformation)
    case failed
}

struct ItemInformationPresentation: Identifiable, Equatable {
    let id: UUID
    let sourcePanelID: PanelID
    let sourceTabID: UUID
    let url: URL
    var status: ItemInformationStatus
}

extension AppModel {
    func canChangePermissions(in panel: PanelModel) -> Bool {
        canEditFinderTags(in: panel) && !hasBlockingModalPresentation
    }

    func showPermissions(in panel: PanelModel) {
        guard canChangePermissions(in: panel) else { return }
        permissionEditorPresentation = makePermissionEditor(urls: panel.selectedEntries.map(\.url))
    }

    func makePermissionEditor(urls: [URL]) -> PermissionEditorModel? {
        guard guardMutationAvailable(), !urls.isEmpty,
              urls.allSatisfy({ $0.isFileURL && !MountedVolumeTable.isPossiblyNetwork($0) }) else { return nil }
        return PermissionEditorModel(urls: urls, acquire: { [weak self] editor in
            guard let self, self.guardMutationAvailable() else { return false }
            self.isChangingPermissions = true
            self.activePermissionEditor = editor
            return true
        }, finish: { [weak self] result, recursive in
            guard let self else { return }
            if !recursive && !result.undoChanges.isEmpty {
                let changes = result.undoChanges
                self.history.record(L10n.string("permissions.title"), paths: changes.map { $0.target.url }, total: changes.count) { progress in
                    for change in changes.reversed() {
                        try progress.apply(change.target.url) { try PermissionService().restore(change) }
                    }
                }
            }
            self.activePermissionEditor = nil
            self.isChangingPermissions = false
            self.refresh()
            if !result.failures.isEmpty {
                self.recordQuitFailure(result.failures.prefix(5).map { "\($0.url.path): \($0.message)" }.joined(separator: "\n"))
            }
            self.startNextQueuedFileOperation()
        })
    }

    func checksumUnavailableReason(in panel: PanelModel) -> String? {
        if hasBlockingModalPresentation { return L10n.string("checksum.unavailable.modal") }
        if panel.isBrowsingArchive { return L10n.string("checksum.unavailable.archive") }
        if panel.isRemoteReadOnly || panel.smbLocation != nil || MountedVolumeTable.isPossiblyNetwork(panel.directory) {
            return L10n.string("checksum.unavailable.remote")
        }
        // #187: from the listing only. #207: one or more files that were regular files when listed.
        let entries = panel.selectedEntries
        guard !entries.isEmpty else { return L10n.string("checksum.unavailable.selection") }
        guard entries.allSatisfy({ if case .knownRegularFile = $0.selectionSize { true } else { false } }) else {
            return L10n.string("checksum.unavailable.file")
        }
        guard entries.count <= ChecksumListLimits.maximumLineCount else {
            return L10n.string("checksum.unavailable.count", ChecksumListLimits.maximumLineCount)
        }
        return nil
    }

    func startChecksum(in panel: PanelModel) {
        guard checksumUnavailableReason(in: panel) == nil else { return }
        checksumPresentation = FileChecksumPresentation(urls: panel.selectedEntries.map(\.url))
    }

    /// Menu enablement from the listing only: one folder that was not a link when it was listed.
    /// `startFolderSize` checks the folder itself.
    func canStartFolderSize(in panel: PanelModel, capability: FileExportCapability) -> Bool {
        guard capability != .unavailable, !panel.isBrowsingArchive,
              panel.selectedEntries.count == 1,
              let selected = panel.selectedEntries.first,
              selected.isDirectory, selected.selectionSize == .folder,
              selected.url.isFileURL else { return false }
        return true
    }

    func startFolderSize(in panel: PanelModel, capability: FileExportCapability) {
        guard canStartFolderSize(in: panel, capability: capability),
              let selected = panel.selectedEntries.first else { return }
        guard FolderSizeService.isRealDirectory(selected.url) else {
            presentError(L10n.string("folderSize.unavailable", selected.name))
            return
        }
        folderSizeTask?.cancel()

        let presentation = FolderSizePresentation(
            sourcePanelID: panel.id == leftPanel.id ? .left : .right,
            sourceTabID: panel.id,
            directory: selected.url
        )
        folderSizePresentation = presentation
        let presentationID = presentation.id
        let root = selected.url
        let service = FolderSizeService()
        let worker = Task.detached(priority: .utility) { [weak self] in
            service.scan(
                root: root,
                isCancelled: { Task.isCancelled },
                onProgress: { progress in
                    Task { @MainActor [weak self] in
                        self?.updateFolderSizeProgress(progress, presentationID: presentationID)
                    }
                }
            )
        }
        folderSizeTask = worker
        Task { @MainActor [weak self] in
            let result = await worker.value
            guard let self, var current = self.folderSizePresentation,
                  current.id == presentationID, current.status == .scanning else { return }
            current.progress = result.progress
            switch result {
            case .completed: current.status = .completed
            case .partial: current.status = .partial
            case .cancelled: current.status = .cancelled
            }
            self.folderSizePresentation = current
            self.folderSizeTask = nil
        }
    }

    func cancelFolderSize() {
        guard var presentation = folderSizePresentation, presentation.status == .scanning else { return }
        folderSizeTask?.cancel()
        presentation.status = .cancelled
        folderSizePresentation = presentation
        folderSizeTask = nil
    }

    func dismissFolderSize() {
        folderSizeTask?.cancel()
        folderSizeTask = nil
        folderSizePresentation = nil
    }

    /// #206: the selected folders, or every visible folder when nothing is selected. Read from the
    /// listing only (#187): a folder that was a link when it was listed is never a target, and the
    /// scan itself checks each folder with lstat off the main actor.
    func folderSizeTargets(in panel: PanelModel) -> [FileEntry] {
        let candidates = panel.selectedEntries.isEmpty ? panel.visibleEntries : panel.selectedEntries
        return candidates.filter { $0.isDirectory && $0.selectionSize == .folder && $0.url.isFileURL }
    }

    /// The same places as Calculate Folder Size…: local folders and mounted SMB shares, never an
    /// archive, FTP or SFTP.
    func canCalculateFolderSizes(in panel: PanelModel, capability: FileExportCapability) -> Bool {
        guard !hasBlockingModalPresentation, capability != .unavailable, !panel.isBrowsingArchive,
              !panel.isFTPRemote, !panel.isSFTPRemote, !panel.isLoading else { return false }
        let candidates = panel.selectedEntries.isEmpty ? panel.visibleEntries : panel.selectedEntries
        return candidates.contains { $0.isDirectory && $0.selectionSize == .folder && $0.url.isFileURL }
    }

    func calculateFolderSizes(in panel: PanelModel, capability: FileExportCapability) {
        guard canCalculateFolderSizes(in: panel, capability: capability) else { return }
        panel.calculateFolderSizes(of: folderSizeTargets(in: panel))
    }

    /// Folders whose size calculation is queued or has not ended, in every tab.
    var folderSizeColumnRoots: [URL] {
        (leftTabs + rightTabs).flatMap { $0.folderSizeScanner.scannedRoots }
    }

    func cancelAllFolderSizeCalculations() {
        for tab in leftTabs + rightTabs { tab.cancelFolderSizeCalculation() }
    }

    func canEditFinderTags(in panel: PanelModel) -> Bool {
        !isMutationBusy && !panel.isLoading && !panel.isBrowsingArchive && !panel.isRemoteReadOnly
            && !panel.isFTPRemote && !panel.isSFTPRemote && !panel.selectedEntries.isEmpty
            && panel.selectedEntries.allSatisfy { $0.url.isFileURL && !MountedVolumeTable.isPossiblyNetwork($0.url) }
    }

    func editFinderTags(in panel: PanelModel, color: FinderTagColor, adding: Bool) {
        guard canEditFinderTags(in: panel) else { return }
        let urls = panel.selectedEntries.map(\.url)
        // This operation is exclusive. Do not resolve selected symlinks in the
        // path-footprint preflight; the worker opens local components no-follow.
        guard guardMutationAvailable() else { return }
        // Use Finder's current standard label name (including user customisation).
        let labels = NSWorkspace.shared.fileLabels
        let name = labels.indices.contains(color.rawValue) ? labels[color.rawValue] : color.name
        isEditingFinderTags = true
        finderTagsTask = Task { [self] in
            defer {
                isEditingFinderTags = false
                finderTagsTask = nil
                for tab in leftTabs + rightTabs { tab.invalidateFinderTags() }
            }
            do {
                let failures = try await BoundedFileSystemWork.localMetadata.run(timeout: 8, waitForCompletion: true) {
                    let service = FinderTagService()
                    var failures: [String] = []
                    for url in urls {
                        do { try service.update(at: url, color: color, name: name, adding: adding) }
                        catch { failures.append("\(url.lastPathComponent): \(error.localizedDescription)") }
                    }
                    return failures
                }
                if !failures.isEmpty {
                    recordQuitFailure(failures.joined(separator: "\n"))
                    presentError(failures.joined(separator: "\n"))
                }
            } catch {
                recordQuitFailure(error.localizedDescription)
                presentError(error.localizedDescription)
            }
        }
    }

    func canShowItemInformation(in panel: PanelModel, capability: FileExportCapability) -> Bool {
        guard capability != .unavailable, !panel.isBrowsingArchive,
              FileContextMenuEligibility.informationURL(for: panel.selectedEntries, capability: capability) != nil else { return false }
        return true
    }

    func showItemInformation(in panel: PanelModel, panelID: PanelID, capability: FileExportCapability) {
        guard canShowItemInformation(in: panel, capability: capability),
              let url = FileContextMenuEligibility.informationURL(for: panel.selectedEntries, capability: capability) else { return }
        itemInformationTask?.cancel()
        let presentation = ItemInformationPresentation(id: UUID(), sourcePanelID: panelID,
                                                       sourceTabID: panel.id, url: url.standardizedFileURL,
                                                       status: .loading)
        itemInformationPresentation = presentation
        let presentationID = presentation.id
        let reader = ItemInformationReader()
        let worker = Task.detached(priority: .utility) { () -> ItemInformation? in
            do {
                return try await BoundedFileSystemWork.metadata(for: presentation.url).run(timeout: 2) {
                    try reader.read(at: presentation.url)
                }
            }
            catch { return nil }
        }
        itemInformationTask = worker
        Task { @MainActor [weak self] in
            let information = await worker.value
            guard let self, var current = self.itemInformationPresentation,
                  current.id == presentationID else { return }
            current.status = information.map(ItemInformationStatus.loaded) ?? .failed
            self.itemInformationPresentation = current
            self.itemInformationTask = nil
        }
    }

    func dismissItemInformation() {
        itemInformationTask?.cancel()
        itemInformationTask = nil
        itemInformationPresentation = nil
    }

    private func updateFolderSizeProgress(_ progress: FolderSizeProgress, presentationID: UUID) {
        guard var presentation = folderSizePresentation,
              presentation.id == presentationID, presentation.status == .scanning else { return }
        presentation.progress = progress
        folderSizePresentation = presentation
    }
}
