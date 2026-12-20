import Foundation
import CoreFoundation
import AppKit
import Combine
import Darwin
import SwiftUI
import UniformTypeIdentifiers

extension AppModel {
    var hasFileClipboardContents: Bool {
        FileClipboard.isFileURLClipboard(fileClipboardPasteboard)
    }

    /// Compatibility projection for the original copy/move progress model.
    func copySelectionToClipboard() {
        copySelectionToClipboard(in: activePanel)
    }

    func copySelectionToClipboard(in panelID: PanelID) {
        guard !hasBlockingModalPresentation, NSApp.modalWindow == nil else { return }
        let sourcePanel = panel(panelID)
        guard !sourcePanel.isRemoteReadOnly, !sourcePanel.isBrowsingArchive else {
            presentError(L10n.string("clipboard.error.localOnly"))
            return
        }
        do {
            let selectedURLs = try sourcePanel.validatedSelectedURLs()
            guard !selectedURLs.isEmpty else { throw FileManagerError.noSelection }
            try FileClipboard.copy(selectedURLs, to: fileClipboardPasteboard)
        } catch {
            presentError(error.localizedDescription)
        }
    }

    func pasteClipboard(moveHere: Bool = false) {
        pasteClipboard(in: activePanel, moveHere: moveHere)
    }

    func pasteClipboard(in panelID: PanelID, moveHere: Bool = false) {
        guard acceptsFileDrop(on: panelID),
              !hasBlockingModalPresentation, NSApp?.modalWindow == nil,
              canAcceptFileOperationInput, !isFileOperationQueuePaused else { return }
        let targetPanel = panel(panelID)
        let targetCapability: FileExportCapability = targetPanel.isRemoteReadOnly || targetPanel.isBrowsingArchive
            ? .unavailable : .localFilesystem
        let endpoint = FileTableDropEndpoint(panelID: panelID, tabID: targetPanel.id,
                                             directory: targetPanel.directory, capability: targetCapability)
        do {
            let request = try FileClipboard.request(from: fileClipboardPasteboard, target: endpoint,
                                                    operation: moveHere ? .move : .copy)
            guard submitClipboardFileOperation(request) else {
                throw FileClipboardError.staleContents
            }
        } catch {
            presentError(error.localizedDescription)
        }
    }

    @discardableResult
    func submitClipboardFileOperation(_ request: ClipboardFileOperationRequest) -> Bool {
        guard !hasBlockingModalPresentation,
              request.sourceURLs.count == request.sourceIdentities.count,
              request.targetIdentity.matches(at: request.targetDirectory),
              FileDropPlanner.hasNoSymlinkComponents(request.targetDirectory, includingLeaf: true),
              // A link is the item itself: `identity` is its own, and only its folder must have no link.
              zip(request.sourceURLs, request.sourceIdentities).allSatisfy({ url, identity in
                  url.isFileURL
                      && FileDropPlanner.transferableKinds.contains(identity.kind)
                      && identity.matches(at: url)
                      && FileDropPlanner.hasNoSymlinkComponents(url.deletingLastPathComponent(), includingLeaf: true)
              }),
              !hasOverlappingClipboardSources(request.sourceURLs),
              !request.sourceURLs.contains(where: { clipboardTarget(request.targetDirectory, overlaps: $0) }),
              canAcceptFileOperationInput,
              !isFileOperationQueuePaused else { return false }

        if request.duplicatesInPlace {
            let physicalTargetPath = FileDropPlanner.physicalSystemAliasURL(request.targetDirectory.standardizedFileURL).path
            guard request.operation == .copy,
                  !request.sourceURLs.isEmpty,
                  request.sourceURLs.allSatisfy({
                      FileDropPlanner.physicalSystemAliasURL($0.standardizedFileURL).deletingLastPathComponent().path == physicalTargetPath
                  }),
                  let names = try? FileManager.default.contentsOfDirectory(atPath: request.targetDirectory.path) else {
                return false
            }
            var existingNames = Set(names)
            var operations: [QueuedFileOperation] = []
            operations.reserveCapacity(request.sourceURLs.count)
            for (sourceURL, sourceIdentity) in zip(request.sourceURLs, request.sourceIdentities) {
                let proposedName = DuplicateItemNaming.proposedName(
                    for: sourceURL.lastPathComponent,
                    isDirectory: sourceIdentity.kind == mode_t(S_IFDIR),
                    existingNames: existingNames
                )
                existingNames.insert(proposedName)
                // The engine binds only files and folders to their identity; a link runs like F5 (#166).
                let isBound = sourceIdentity.kind != mode_t(S_IFLNK)
                guard let plan = try? CopyAsPlan(
                    sources: [sourceURL],
                    targetDirectory: request.targetDirectory,
                    destinationName: proposedName
                ) else { return false }
                operations.append(QueuedFileOperation(
                    kind: .copy,
                    sources: plan.sources,
                    targetDirectory: plan.targetDirectory,
                    destinationName: plan.destinationName,
                    isCopyAs: true,
                    keepBothOnConflict: true,
                    expectedSourceIdentities: isBound ? [sourceIdentity] : nil,
                    expectedTargetIdentity: isBound ? request.targetIdentity : nil
                ))
            }
            if canEnqueueFileOperation {
                queuedFileOperations.append(contentsOf: operations)
            } else if guardMutationAvailable(), let first = operations.first {
                startFileOperation(first)
                if operations.count > 1 {
                    queuedFileOperations.append(contentsOf: operations.dropFirst())
                }
            } else {
                return false
            }
            return true
        }

        var acceptedRequest = request
        if request.operation == .move {
            guard let reserved = FileClipboard.reserveMove(request, pasteboard: fileClipboardPasteboard) else { return false }
            acceptedRequest = reserved
        }
        let queued = QueuedFileOperation(clipboardRequest: acceptedRequest)
        if canEnqueueFileOperation {
            queuedFileOperations.append(queued)
        } else if guardMutationAvailable() {
            startFileOperation(queued)
        } else {
            if let clipboard = queued.clipboardRequest, clipboard.operation == .move {
                FileClipboard.releaseReservation(clipboard, invalidate: false)
            }
            return false
        }
        return true
    }

    private func hasOverlappingClipboardSources(_ urls: [URL]) -> Bool {
        for firstIndex in urls.indices {
            let first = urls[firstIndex].standardizedFileURL.path
            for secondIndex in urls.indices where secondIndex != firstIndex {
                let second = urls[secondIndex].standardizedFileURL.path
                if second.isPath(below: first) { return true }
            }
        }
        return false
    }

    private func clipboardTarget(_ target: URL, overlaps source: URL) -> Bool {
        let targetPath = target.standardizedFileURL.path
        let sourcePath = source.standardizedFileURL.path
        return targetPath == sourcePath || targetPath.isPath(below: sourcePath)
    }

    @discardableResult
    func submitInternalFileDrop(_ request: InternalFileDropRequest) -> Bool {
        guard acceptsFileDrop(on: request.targetPanelID),
              !hasBlockingModalPresentation,
              !request.sources.isEmpty,
              !request.sources.contains(where: { FileDropPlanner.isSameOrDescendantTarget(request.targetDirectory, of: $0) }),
              request.targetIdentity.matches(at: request.targetDirectory),
              let sourceTab = tabs(for: request.sourcePanelID).first(where: { $0.id == request.sourceTabID }),
              tabs(for: request.targetPanelID).contains(where: { $0.id == request.targetTabID }) else { return false }

        let sourceCapability = FileExportCapability.resolve(
            isRemoteReadOnly: sourceTab.isRemoteReadOnly,
            isMountedSMB: sourceTab.smbLocation != nil,
            isBrowsingArchive: sourceTab.isBrowsingArchive
        )
        let targetTab = tabs(for: request.targetPanelID).first { $0.id == request.targetTabID }
        guard let targetTab,
              !targetTab.isRemoteReadOnly,
              !targetTab.isBrowsingArchive,
              sourceCapability != .unavailable,
              request.sources.allSatisfy({
                  $0.capability == sourceCapability && $0.identity.matches(at: $0.url)
              }),
              request.action != .move || sourceCapability == .localFilesystem,
              canAcceptFileOperationInput,
              !isFileOperationQueuePaused else { return false }

        let queued = QueuedFileOperation(internalDropRequest: request)
        if canEnqueueFileOperation {
            queuedFileOperations.append(queued)
        } else if guardMutationAvailable() {
            startFileOperation(queued)
        } else {
            return false
        }
        return true
    }

    @discardableResult
    func submitExternalFileDrop(_ request: ExternalFileDropRequest) -> Bool {
        guard acceptsFileDrop(on: request.targetPanelID),
              !hasBlockingModalPresentation,
              request.sourceURLs.count == request.sourceIdentities.count,
              zip(request.sourceURLs, request.sourceIdentities).allSatisfy({ url, identity in
                  url.isFileURL
                      && [mode_t(S_IFREG), mode_t(S_IFDIR)].contains(identity.kind)
                      && FileDropPlanner.hasNoSymlinkComponents(url, includingLeaf: true)
                      && identity.matches(at: url)
              }),
              request.targetIdentity.matches(at: request.targetDirectory),
              let targetTab = tabs(for: request.targetPanelID).first(where: { $0.id == request.targetTabID }),
              !targetTab.isRemoteReadOnly,
              targetTab.smbLocation == nil,
              !targetTab.isBrowsingArchive,
              canAcceptFileOperationInput,
              !isFileOperationQueuePaused else { return false }

        let queued = QueuedFileOperation(externalDropRequest: request)
        if canEnqueueFileOperation {
            queuedFileOperations.append(queued)
        } else if guardMutationAvailable() {
            startFileOperation(queued)
        } else {
            return false
        }
        return true
    }
}
