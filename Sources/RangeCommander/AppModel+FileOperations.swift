import Foundation
import CoreFoundation
import AppKit
import Combine
import Darwin
import SwiftUI
import UniformTypeIdentifiers

extension AppModel {
    var isMutationBusy: Bool {
        isQuitting || isChangingPermissions || isEditingFinderTags || isRollingBackMirrorRecovery || mutationState != nil || isFileOperationQueuePaused || isFTPMutationBusy || isFTPDownloadBusy
            || isPreparingPermanentDelete || isPermanentDeleteRunning || isRenameRunning
    }
    var canMutateFTPActivePanel: Bool { active.isFTPRemote || active.isSFTPRemote }
    var canCreateDirectoryInActivePanel: Bool { canMutateActivePanel || canMutateFTPActivePanel }
    func canCreateNewFile(in panel: PanelModel) -> Bool {
        let hasWritableLocalAccess = !panel.isRemoteReadOnly
            || (panel.smbLocation != nil && panel.permissionTarget == nil && panel.loadError == nil)
        return hasWritableLocalAccess && !panel.isBrowsingArchive
            && !panel.isFTPRemote && !panel.isSFTPRemote
    }
    var canDeleteActiveSelection: Bool {
        if canMutateFTPActivePanel {
            return !active.selectedEntries.isEmpty
        }
        return canMutateActivePanel && !active.selectedEntries.isEmpty
    }
    var canPermanentlyDeleteActiveSelection: Bool {
        !isPreparingPermanentDelete && !isPermanentDeleteRunning && pendingPermanentDelete == nil && !active.isBrowsingArchive && !active.isFTPRemote && !active.isSFTPRemote
            && !active.selectedEntries.isEmpty
            && (!active.isRemoteReadOnly || (active.smbLocation != nil && active.permissionTarget == nil && active.loadError == nil))
    }
    var permanentDeleteConfirmationSummary: TrashConfirmationSummary? { pendingPermanentDelete?.summary }
    var archiveIsBusy: Bool { mutationState?.progress.kind.isArchive == true }

    var canEnqueueFileOperation: Bool {
        guard !isQuitting, !isFileOperationQueuePaused, let mutationState,
              !mutationState.isCancelling else { return false }
        let kind = mutationState.progress.kind
        return kind == .copy || kind == .move || kind == .undo || kind == .trash
    }

    var canAcceptFileOperationInput: Bool {
        !isMutationBusy || canEnqueueFileOperation
    }
    var fileOperation: FileOperationState? {
        guard let mutationState,
              let progress = mutationState.progress.fileOperationProgress else { return nil }
        return FileOperationState(progress: progress, isCancelling: mutationState.isCancelling)
    }
    var canUseLocalFileOperations: Bool {
        !isMutationBusy && canCopySelection && !active.isBrowsingArchive && !inactive.isBrowsingArchive
    }

    var canCopySelection: Bool {
        if active.isBrowsingArchive { return archiveExtractionUnavailableReason == nil }
        return !inactive.isRemoteReadOnly && !inactive.isBrowsingArchive
    }

    /// Local to local, or between a local panel and an FTP/FTPS/SFTP panel (#218). Decided from
    /// the panels' state only, never the disk or the network (#187).
    var canMoveSelection: Bool {
        guard !active.isBrowsingArchive, !inactive.isBrowsingArchive else { return false }
        let sourceRemote = active.isFTPRemote || active.isSFTPRemote
        let targetRemote = inactive.isFTPRemote || inactive.isSFTPRemote
        if sourceRemote || targetRemote { return sourceRemote != targetRemote && !(sourceRemote ? inactive : active).isRemoteReadOnly }
        return !active.isRemoteReadOnly && !inactive.isRemoteReadOnly
    }

    /// Why a panel cannot be written. A server panel never gets the SMB text (#218).
    func writeDeniedMessage(_ panels: PanelModel...) -> String {
        if panels.contains(where: { $0.isFTPRemote || $0.isSFTPRemote }) { return L10n.string("error.remoteWriteDenied") }
        return SMBConnectionError.remoteWriteDenied.localizedDescription
    }

    var canRenameActiveSelection: Bool {
        active.selectedEntries.count == 1 && (canMutateActivePanel || canMutateFTPActivePanel)
    }

    var canMutateActivePanel: Bool {
        !active.isRemoteReadOnly && !active.isBrowsingArchive
    }

    @discardableResult
    func guardMutationAvailable() -> Bool {
        !isMutationBusy && permanentDeleteFootprint == nil && renameFootprint == nil
    }

    /// Synchronous MainActor mutations cannot interleave admission and execution.
    /// Async workers keep their reservation until completion, including rollback.
    func validateMutationPaths(_ paths: [URL]) throws {
        try validateMutationFootprint(FileMutationFootprint(paths))
    }

    func validateMutationFootprint(_ proposed: FileMutationFootprint) throws {
        // Legacy undo closures do not describe every path they restore. Keep undo
        // exclusive until its worker has finished rather than guessing those paths.
        if isQuitting || isChangingPermissions || isEditingFinderTags || isRollingBackMirrorRecovery || (mutationState != nil && activeMutationFootprint == nil) {
            throw FileMutationConflict(path: nil)
        }
        let reservations = [activeMutationFootprint, ftpLocalFootprint, permanentDeleteFootprint, renameFootprint]
            .compactMap { $0 } + queuedFileOperations.map(\.mutationFootprint)
        for reservation in reservations {
            if let path = reservation.firstConflict(with: proposed) {
                throw FileMutationConflict(path: path)
            }
        }
    }

    @discardableResult
    func guardMutationPaths(_ paths: [URL]) -> Bool {
        do { try validateMutationPaths(paths); return true }
        catch { presentError(error.localizedDescription); return false }
    }

    /// Renames off the main actor. Cancelling the calling task before the first change leaves
    /// everything as it was, without an Undo record; after that the rename runs to its end.
    func applyRename(_ plan: [RenamePlanItem]) async throws {
        let paths = plan.filter(\.isExecutable).flatMap { [$0.original, $0.candidate] }
        try validateMutationPaths(paths)
        guard renameTask == nil else { throw FileMutationConflict(path: nil) }
        try Task.checkCancellation()
        let service = renameService
        let worker = Task.detached(priority: .userInitiated) { try service.rename(plan) }
        renameFootprint = FileMutationFootprint(paths)
        renameWorker = worker
        // Quit protection waits for this task, so it also records the result.
        let task = Task { @MainActor [weak self] in
            let result = await worker.result
            switch result {
            case .success(let receipt): service.record(receipt)
            case .failure(let error): self?.recordQuitFailure(error)
            }
            guard let self else { return }
            self.renameFootprint = nil
            self.renameWorker = nil
            self.renameTask = nil
            self.startNextQueuedFileOperation()
        }
        renameTask = task
        await withTaskCancellationHandler(operation: { await task.value }, onCancel: { worker.cancel() })
        _ = try await worker.value
    }
    var canInvokeCopyAs: Bool {
        active.visibleSelectedItemCount > 0 && canAcceptFileOperationInput
    }

    /// Menu enablement: only the panel's listing, never the disk. `duplicateSelection` checks the item.
    func canDuplicateSelection(in panel: PanelModel) -> Bool {
        canAcceptFileOperationInput && DuplicateItemRequest.isEligible(
            entries: panel.selectedEntries,
            sourceDirectory: panel.directory,
            isRemoteReadOnly: panel.isRemoteReadOnly,
            isBrowsingArchive: panel.isBrowsingArchive
        )
    }

    func duplicateSelection(in panel: PanelModel) {
        guard canDuplicateSelection(in: panel), !hasBlockingModalPresentation, NSApp.modalWindow == nil,
              let entry = panel.selectedEntries.first else { return }
        guard let request = DuplicateItemRequest(
            entries: panel.selectedEntries,
            sourceDirectory: panel.directory,
            isRemoteReadOnly: panel.isRemoteReadOnly,
            isBrowsingArchive: panel.isBrowsingArchive,
            fileManager: duplicateFileManager
        ) else {
            presentError(L10n.string("duplicate.unavailable", entry.name))
            return
        }

        let alert = NSAlert()
        alert.messageText = L10n.string("duplicate.action")
        alert.informativeText = L10n.string("duplicate.destination", request.targetDirectory.path)
        alert.addButton(withTitle: L10n.string("duplicate.confirm"))
        alert.addButton(withTitle: L10n.string("dialog.cancel"))
        let name = NSTextField(string: request.proposedName)
        name.setAccessibilityLabel(L10n.string("duplicate.name"))
        name.widthAnchor.constraint(equalToConstant: 420).isActive = true
        alert.accessoryView = name
        alert.window.initialFirstResponder = name
        guard Self.presentPrompt(alert) == .alertFirstButtonReturn else { return }

        do {
            submitCopyAsPlan(try request.copyPlan(destinationName: name.stringValue))
        } catch {
            presentError(error.localizedDescription)
        }
    }

    func copyAsSelection() {
        guard canInvokeCopyAs, !hasBlockingModalPresentation, NSApp.modalWindow == nil else { return }
        guard !active.isRemoteReadOnly, !inactive.isRemoteReadOnly,
              !active.isBrowsingArchive, !inactive.isBrowsingArchive else {
            presentError(CopyAsError.localOnly.localizedDescription)
            return
        }
        do {
            let sources = try requireSelection()
            // Check local source/default destination before presenting editable paths.
            try CopyAsPlan.requireLocal(sources + [inactive.directory])
            let alert = NSAlert()
            alert.messageText = L10n.string("copyAs.action")
            alert.informativeText = L10n.string(sources.count == 1 ? "copyAs.single" : "copyAs.multiple")
            alert.addButton(withTitle: L10n.string("copyAs.review"))
            alert.addButton(withTitle: L10n.string("dialog.cancel"))
            let folder = NSTextField(string: inactive.directory.path)
            folder.setAccessibilityLabel(L10n.string("copyAs.folder"))
            let name = NSTextField(string: sources.first?.lastPathComponent ?? "")
            name.setAccessibilityLabel(L10n.string("copyAs.name"))
            let stack = NSStackView()
            stack.orientation = .vertical
            stack.alignment = .leading
            stack.spacing = 8
            stack.addArrangedSubview(NSTextField(labelWithString: L10n.string("copyAs.folder")))
            stack.addArrangedSubview(folder)
            if sources.count == 1 {
                stack.addArrangedSubview(NSTextField(labelWithString: L10n.string("copyAs.name")))
                stack.addArrangedSubview(name)
            }
            stack.frame = NSRect(x: 0, y: 0, width: 520, height: sources.count == 1 ? 112 : 56)
            folder.widthAnchor.constraint(equalToConstant: 520).isActive = true
            if sources.count == 1 { name.widthAnchor.constraint(equalToConstant: 520).isActive = true }
            alert.accessoryView = stack
            alert.window.initialFirstResponder = folder
            guard Self.presentPrompt(alert) == .alertFirstButtonReturn else { return }
            let path = (folder.stringValue as NSString).expandingTildeInPath
            guard path.hasPrefix("/"), !path.contains("\0") else {
                throw FileManagerError.unsafeDestination(URL(fileURLWithPath: path))
            }
            let plan = try CopyAsPlan(sources: sources, targetDirectory: URL(fileURLWithPath: path),
                                      destinationName: sources.count == 1 ? name.stringValue : nil)
            let confirmation = NSAlert()
            confirmation.messageText = L10n.string("copyAs.confirm")
            confirmation.informativeText = L10n.string("copyAs.confirmMessage")
            confirmation.addButton(withTitle: L10n.string("toolbar.copy"))
            confirmation.addButton(withTitle: L10n.string("dialog.cancel"))
            let preview = NSTextView(frame: NSRect(x: 0, y: 0, width: 520, height: 180))
            preview.isEditable = false
            preview.isSelectable = true
            preview.isVerticallyResizable = true
            preview.minSize = NSSize(width: 0, height: 180)
            preview.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
            preview.textContainer?.widthTracksTextView = true
            preview.string = zip(plan.sources, plan.destinations).map { "\($0.path)\n→ \($1.path)" }.joined(separator: "\n\n")
            let scroll = NSScrollView(frame: preview.frame)
            scroll.hasVerticalScroller = true
            scroll.documentView = preview
            preview.autoresizingMask = [.width]
            confirmation.accessoryView = scroll
            guard confirmation.runModal() == .alertFirstButtonReturn else { return }
            submitCopyAsPlan(plan)
        } catch { presentError(error.localizedDescription) }
    }

    func submitCopyAsPlan(_ plan: CopyAsPlan) {
        let identities = Self.captureTransferIdentitiesIfEligible(
            sources: plan.sources,
            targetDirectory: plan.targetDirectory
        )
        let request = QueuedFileOperation(kind: .copy, sources: plan.sources,
                                          targetDirectory: plan.targetDirectory,
                                          destinationName: plan.destinationName, isCopyAs: true,
                                          expectedSourceIdentities: identities?.sources,
                                          expectedTargetIdentity: identities?.target)
        if canEnqueueFileOperation { queuedFileOperations.append(request) }
        else { startFileOperation(request) }
    }

    func copySelection() {
        guard !confirmsCopyAndMove || (!hasBlockingModalPresentation && NSApp?.modalWindow == nil) else { return }
        if active.isBrowsingArchive { extractSelectedArchiveEntries(); return }
        if active.isFTPRemote || active.isSFTPRemote || inactive.isFTPRemote || inactive.isSFTPRemote {
            copyRemoteSelection(); return
        }
        submitSelectionTransfer(kind: .copy)
    }
    var canTransferSelection: Bool {
        let sourceRemote = active.isFTPRemote || active.isSFTPRemote
        let targetRemote = inactive.isFTPRemote || inactive.isSFTPRemote
        if sourceRemote || targetRemote {
            return sourceRemote != targetRemote && !(sourceRemote ? inactive : active).isRemoteReadOnly && !inactive.isBrowsingArchive
        }
        return canCopySelection
    }

    var canInvokeCopySelection: Bool {
        if active.isBrowsingArchive { return archiveExtractionUnavailableReason == nil }
        return !active.selectedEntries.isEmpty && canTransferSelection && canAcceptFileOperationInput
    }

    func copySelectionFromShortcut() {
        guard canInvokeCopySelection else { return }
        copySelection()
    }
    func moveSelection() {
        guard !confirmsCopyAndMove || (!hasBlockingModalPresentation && NSApp?.modalWindow == nil) else { return }
        if active.isFTPRemote || active.isSFTPRemote || inactive.isFTPRemote || inactive.isSFTPRemote {
            transferRemoteSelection(kind: .move); return
        }
        submitSelectionTransfer(kind: .move)
    }

    private func submitSelectionTransfer(kind: FileOperationProgress.Kind) {
        guard canAcceptFileOperationInput, permanentDeleteFootprint == nil else { return }
        guard kind == .copy ? canCopySelection : canMoveSelection else {
            presentError(active.isSFTPRemote || inactive.isSFTPRemote
                ? SFTPConnectionError.remoteMutationsUnsupported.localizedDescription
                : writeDeniedMessage(active, inactive))
            return
        }
        do {
            let entries = active.selectedEntries
            let sources = try requireSelection()
            let originalTarget = inactive.directory
            let identities = try sources.map { try FileObjectIdentity.capture(at: $0) }
            let targetIdentity = try FileObjectIdentity.capture(at: originalTarget)
            let prompt = TransferConfirmation(kind: kind, entries: entries, destination: originalTarget,
                                              destinationPanel: activePanel == .left ? .right : .left)
            let submit: (URL) throws -> Void = { [self] target in
                for (source, identity) in zip(sources, identities) where !identity.matches(at: source) {
                    throw FileManagerError.itemChangedSinceOperation(source)
                }
                let resolvedTargetIdentity: FileObjectIdentity
                if target.standardizedFileURL.path == originalTarget.standardizedFileURL.path {
                    guard targetIdentity.matches(at: target) else {
                        throw FileManagerError.itemChangedSinceOperation(target)
                    }
                    resolvedTargetIdentity = targetIdentity
                } else {
                    resolvedTargetIdentity = try FileObjectIdentity.capture(at: target)
                }
                let request = try makeFileOperationRequest(
                    kind: kind,
                    sources: sources,
                    targetDirectory: target,
                    expectedSourceIdentities: identities,
                    expectedTargetIdentity: resolvedTargetIdentity
                )
                if canEnqueueFileOperation { queuedFileOperations.append(request) }
                else if guardMutationAvailable() { startFileOperation(request) }
            }
            if !confirmsCopyAndMove { try submit(originalTarget); return }
            guard transferConfirmationTask == nil, let path = transferConfirmationPresenter(prompt) else { return }
            transferConfirmationTask = Task { @MainActor in
                defer { transferConfirmationTask = nil }
                do { try submit(await confirmedTransferDestination(path, isRemote: false)) }
                catch { presentError(error.localizedDescription) }
            }
        } catch { presentError(error.localizedDescription) }
    }
    func requestTrash() {
        if canMutateFTPActivePanel { requestRemoteDelete(); return }
        guard guardMutationPaths(active.isFTPRemote ? [] : active.selectedURLs) else { return }
        pendingLocalTrash = nil
        // The Trash is a tracked operation: like Undo, it cannot start while another mutation runs.
        guard guardMutationAvailable() else {
            presentError(FileMutationConflict(path: nil).localizedDescription)
            return
        }
        if active.isSFTPRemote {
            presentError(SFTPConnectionError.remoteMutationsUnsupported.localizedDescription)
            return
        }
        guard canMutateActivePanel else {
            presentError(writeDeniedMessage(active))
            return
        }
        do {
            let selectedURLs = try active.validatedSelectedURLs()
            guard !selectedURLs.isEmpty else {
                presentError(FileManagerError.noSelection.localizedDescription)
                return
            }
            pendingLocalTrash = PendingLocalTrash(panelID: activePanel, tabID: active.id, sources: selectedURLs,
                summary: TrashConfirmationSummary(sources: selectedURLs, panel: activePanel, directory: active.directory))
        } catch {
            presentError(error.localizedDescription)
            return
        }
        showTrashConfirmation = true
    }

    func requestPermanentDelete() {
        guard canPermanentlyDeleteActiveSelection, guardMutationPaths(active.selectedURLs) else { return }
        let panelID = activePanel
        let tabID = active.id
        let root = active.directory.standardizedFileURL
        let sources = active.selectedURLs.map(\.standardizedFileURL)
        let remoteRoot = active.permanentDeletionRemoteRoot?.standardizedFileURL
        guard root.isFileURL, !sources.isEmpty else {
            presentError(FileManagerError.noSelection.localizedDescription)
            return
        }
        permanentDeleteFootprint = FileMutationFootprint(sources)
        let summary = TrashConfirmationSummary(sources: sources, panel: panelID, directory: root)
        let token = UUID()
        permanentDeleteToken = token
        pendingPermanentDelete = nil
        isPreparingPermanentDelete = true

        let preparer = permanentDeletionSnapshotPreparer
        let worker = Task.detached(priority: .utility) {
            try preparer(root, sources, remoteRoot)
        }
        permanentDeletePreparationWorkerTask = worker
        permanentDeletePreparationTask = Task { @MainActor [weak self] in
            do {
                let snapshot = try await worker.value
                guard let self, self.permanentDeleteToken == token else { return }
                self.permanentDeletePreparationTask = nil
                self.permanentDeletePreparationWorkerTask = nil
                self.isPreparingPermanentDelete = false
                guard self.permanentDeleteContextMatches(
                    token: token, panelID: panelID, tabID: tabID, root: root,
                    sources: sources, remoteRoot: remoteRoot
                ) else {
                    self.permanentDeleteToken = nil
                    self.permanentDeleteFootprint = nil
                    self.startNextQueuedFileOperation()
                    return
                }
                self.pendingPermanentDelete = PendingPermanentDelete(
                    token: token,
                    panelID: panelID,
                    tabID: tabID,
                    root: root,
                    remoteRoot: remoteRoot,
                    sources: sources,
                    rootIdentity: snapshot.rootIdentity,
                    targets: snapshot.targets,
                    summary: summary
                )
                self.showPermanentDeleteConfirmation = true
            } catch {
                guard let self, self.permanentDeleteToken == token else { return }
                self.permanentDeletePreparationTask = nil
                self.permanentDeletePreparationWorkerTask = nil
                self.isPreparingPermanentDelete = false
                guard self.permanentDeleteContextMatches(
                    token: token, panelID: panelID, tabID: tabID, root: root,
                    sources: sources, remoteRoot: remoteRoot
                ) else {
                    self.permanentDeleteToken = nil
                    self.permanentDeleteFootprint = nil
                    self.startNextQueuedFileOperation()
                    return
                }
                self.permanentDeleteToken = nil
                self.permanentDeleteFootprint = nil
                self.startNextQueuedFileOperation()
                self.presentError(error.localizedDescription)
            }
        }
    }

    func cancelPermanentDeletePreparation() {
        guard isPreparingPermanentDelete else { return }
        permanentDeleteToken = nil
        permanentDeleteFootprint = nil
        permanentDeletePreparationWorkerTask?.cancel()
        permanentDeletePreparationTask?.cancel()
        permanentDeletePreparationWorkerTask = nil
        permanentDeletePreparationTask = nil
        isPreparingPermanentDelete = false
        startNextQueuedFileOperation()
    }

    private func permanentDeleteContextMatches(
        token: UUID,
        panelID: PanelID,
        tabID: UUID,
        root: URL,
        sources: [URL],
        remoteRoot: URL?
    ) -> Bool {
        guard permanentDeleteToken == token, activePanel == panelID, active.id == tabID,
              active.directory.standardizedFileURL.path == root.path,
              active.permanentDeletionRemoteRoot?.standardizedFileURL.path == remoteRoot?.path else { return false }
        return active.selectedURLs.map { $0.standardizedFileURL.path }.sorted()
            == sources.map(\.path).sorted()
    }

    func confirmPermanentDelete() {
        guard permanentDeleteTask == nil, let request = pendingPermanentDelete else { return }
        pendingPermanentDelete = nil
        showPermanentDeleteConfirmation = false
        guard permanentDeleteContextMatches(
            token: request.token,
            panelID: request.panelID,
            tabID: request.tabID,
            root: request.root,
            sources: request.sources,
            remoteRoot: request.remoteRoot
        ) else {
            permanentDeleteToken = nil
            permanentDeleteFootprint = nil
            startNextQueuedFileOperation()
            presentError(L10n.string("delete.permanent.changed"))
            return
        }
        let targets = request.targets
        let root = request.root
        let rootIdentity = request.rootIdentity
        let token = request.token
        let remove = permanentDeletionRunner
        permanentDeleteProgress = PermanentDeleteProgress(total: targets.count, completed: 0)
        permanentDeleteTask = Task { @MainActor [weak self] in
            let worker = Task.detached(priority: .userInitiated) {
                try remove(targets, root, rootIdentity) { completed in
                    Task { @MainActor [weak self] in
                        guard let self, self.permanentDeleteToken == token,
                              var progress = self.permanentDeleteProgress else { return }
                        progress.completed = max(progress.completed, completed)
                        self.permanentDeleteProgress = progress
                    }
                }
            }
            var failure: Error?
            do {
                // Cancel reaches the worker, which stops before its next top-level item.
                try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
            } catch {
                failure = error
            }
            guard let self, self.permanentDeleteToken == token else { return }
            self.finishPermanentDelete(request, error: failure)
        }
    }

    /// Adds a history row without Undo: nothing can bring the deleted items back.
    private func finishPermanentDelete(_ request: PendingPermanentDelete, error: Error?) {
        let failure = error as? PermanentDeletionFailure
        let deleted = error == nil ? request.targets.map(\.url) : failure?.completed ?? []
        let outcome: CompletedTransferOutcome = error == nil ? .completed
            : (failure?.wasCancelled == true ? .cancelled : .failed)
        // Cancel before the first item changed nothing, so it is quiet like other cancelled operations.
        let changedNothingOnCancel = outcome == .cancelled && deleted.isEmpty
        if !deleted.isEmpty, activePanel == request.panelID, active.id == request.tabID { refresh() }
        if let error, !changedNothingOnCancel {
            recordQuitFailure(error.localizedDescription)
            presentError(error.localizedDescription)
        }
        recordCompletedTransfer(
            title: L10n.string("mutation.permanentDelete"),
            detail: error.map(\.localizedDescription)
                ?? outcome.detail(error: nil, paths: deleted.map(\.path).joined(separator: ", ")),
            outcome: outcome, retainUntilDismissed: error != nil && !changedNothingOnCancel)
        permanentDeleteToken = nil
        permanentDeleteFootprint = nil
        permanentDeleteProgress = nil
        permanentDeleteTask = nil
        startNextQueuedFileOperation()
    }

    /// Stops before the next top-level item. An item that is being removed is finished first.
    func cancelPermanentDelete() {
        guard let task = permanentDeleteTask, var progress = permanentDeleteProgress, !progress.isCancelling else { return }
        progress.isCancelling = true
        permanentDeleteProgress = progress
        task.cancel()
    }

    /// Everything that the Transfers dock shows as running or waiting.
    var transferActivityCount: Int {
        queuedFileOperations.count + (mutationState == nil ? 0 : 1) + (isFTPDownloadBusy ? 1 : 0)
            + (isPreparingPermanentDelete ? 1 : 0) + (isPermanentDeleteRunning ? 1 : 0)
    }

    func cancelPermanentDeleteConfirmation() {
        if let request = pendingPermanentDelete, permanentDeleteToken == request.token {
            permanentDeleteToken = nil
            permanentDeleteFootprint = nil
        }
        pendingPermanentDelete = nil
        showPermanentDeleteConfirmation = false
        startNextQueuedFileOperation()
    }

    func confirmTrash() {
        guard guardMutationPaths(pendingLocalTrash?.sources ?? []) else { return }
        let localRequest = pendingLocalTrash
        pendingLocalTrash = nil
        showTrashConfirmation = false
        guard guardMutationAvailable() else {
            presentError(FileMutationConflict(path: nil).localizedDescription)
            return
        }
        guard canMutateActivePanel else {
            presentError(L10n.string("error.remoteWriteDenied"))
            return
        }
        guard let localRequest,
              activePanel == localRequest.panelID,
              active.id == localRequest.tabID,
              active.directory.standardizedFileURL == localRequest.summary.sourceDirectory.standardizedFileURL else {
            presentError(L10n.string("trash.confirm.changed"))
            return
        }
        do {
            // The displayed snapshot and the confirmed operation must name the same items.
            guard Set(try active.validatedSelectedURLs()) == Set(localRequest.sources) else {
                presentError(L10n.string("trash.confirm.changed"))
                return
            }
        } catch {
            presentError(error.localizedDescription)
            return
        }
        startTrash(localRequest.sources)
    }

    /// Runs off the main actor as a tracked mutation, like copy and move: the Transfers dock shows
    /// and cancels it, quit protection waits for it, and its sources stay reserved until it ends.
    func startTrash(_ sources: [URL], verify: (@Sendable (URL, FileObjectIdentity) throws -> Void)? = nil,
                    onSuccess: (@MainActor () -> Void)? = nil) {
        guard guardMutationAvailable(), !sources.isEmpty else { return }
        let id = UUID()
        activeMutationFootprint = FileMutationFootprint(sources)
        mutationState = MutationState(id: id, progress: MutationProgress(kind: .trash, completed: 0, total: sources.count))
        let operations = operations
        let paths = sources.map(\.path).joined(separator: ", ")
        let shortPaths = sources.map(\.lastPathComponent).joined(separator: ", ")
        fileOperationTask = Task { @MainActor [weak self] in
            var failure: Error?
            do {
                try await operations.trashAsync(sources, verify: verify) { [weak self] completed in
                    Task { @MainActor [weak self] in
                        guard let self, var state = self.mutationState, state.id == id else { return }
                        state.progress = MutationProgress(kind: .trash, completed: completed, total: sources.count)
                        self.mutationState = state
                    }
                }
            } catch {
                failure = error
            }
            if failure == nil { onSuccess?() }
            self?.completeMutation(id: id, error: failure, paths: paths, shortPaths: shortPaths)
        }
    }

    /// Moves a finished mirror's quarantine to the Trash with the tracked Trash operation, but
    /// only while the folder at its path is still that quarantine.
    func trashMirrorQuarantine(transferID: UUID) {
        guard let quarantine = completedTransfers.first(where: { $0.id == transferID })?.mirrorQuarantine,
              guardMutationPaths([quarantine.url]) else { return }
        guard guardMutationAvailable() else {
            presentError(FileMutationConflict(path: nil).localizedDescription)
            return
        }
        let expected = quarantine.identity
        startTrash([quarantine.url], verify: { url, identity in
            guard UInt64(identity.device) == expected.device, UInt64(identity.inode) == expected.inode,
                  identity.kind == mode_t(S_IFDIR) else {
                throw FolderCopyError.mirrorQuarantineChanged(quarantine.url)
            }
        }, onSuccess: { [weak self] in
            self?.forgetMirrorQuarantine { $0.id == transferID }
        })
    }

    /// A row stops naming and offering a quarantine that is no longer in its place: after it went
    /// to the Trash, or after its mirror was undone. Undoing that Trash does not bring the row back.
    func forgetMirrorQuarantine(where matches: (CompletedTransfer) -> Bool) {
        for index in completedTransfers.indices
        where completedTransfers[index].mirrorQuarantine != nil && matches(completedTransfers[index]) {
            completedTransfers[index].mirrorQuarantine = nil
        }
    }

    func showMirrorQuarantineInFinder(transferID: UUID) {
        guard let quarantine = completedTransfers.first(where: { $0.id == transferID })?.mirrorQuarantine else { return }
        NSWorkspace.shared.activateFileViewerSelecting([quarantine.url])
    }

    func cancelTrashConfirmation() {
        pendingLocalTrash = nil
        showTrashConfirmation = false
    }

    func undo(originTransferID: UUID? = nil) {
        guard guardMutationAvailable() else {
            presentError(FileMutationConflict(path: nil).localizedDescription)
            return
        }
        let item: UndoItem
        let restoreIndex: Int
        do {
            if let originTransferID {
                let taken = try history.takeUndo(originTransferID: originTransferID)
                item = taken.item
                restoreIndex = taken.index
            } else {
                item = try history.takeUndo()
                restoreIndex = 0
            }
        }
        catch { presentError(error.localizedDescription); return }
        let id = UUID()
        mutationState = MutationState(id: id, progress: MutationProgress(kind: .undo, completed: 0, total: item.total))
        fileOperationTask = Task { @MainActor [weak self] in
            let progress = UndoProgress(paths: item.paths, total: item.total) { [weak self] completed, total in
                Task { @MainActor [weak self] in
                    guard let self, var state = self.mutationState, state.id == id else { return }
                    state.progress = MutationProgress(kind: .undo, completed: completed, total: total)
                    self.mutationState = state
                }
            }
            let worker = Task.detached { () -> Error? in
                do { try Task.checkCancellation(); try item.action(progress); return nil }
                catch { return error }
            }
            let error = await withTaskCancellationHandler(operation: { await worker.value }, onCancel: { worker.cancel() })
            guard let self, self.mutationState?.id == id else { return }
            let isUntouched = progress.completed.isEmpty && progress.attempted == nil && !progress.legacyStarted
            if error != nil && isUntouched {
                self.history.restoreUndo(item, at: restoreIndex)
            }
            let outcome: CompletedTransferOutcome = error == nil ? .completed : ((error is CancellationError) ? .cancelled : .failed)
            let detail: String
            if let error {
                if !(error is CancellationError) { self.presentError(error.localizedDescription) }
                let remaining = item.precise || !progress.legacyStarted
                    ? item.paths.filter { !progress.completed.contains($0) && $0 != progress.attempted } : []
                let done = progress.completed.map(\.path).joined(separator: ", ")
                let pending = remaining.map(\.path).joined(separator: ", ")
                let uncertain = progress.attempted?.path ?? (progress.legacyStarted ? item.paths.map(\.path).joined(separator: ", ") : "—")
                let reason = error is CancellationError ? L10n.string("transfers.cancelled") : error.localizedDescription
                detail = L10n.string("undo.result", reason, done.isEmpty ? "—" : done,
                                     pending.isEmpty ? "—" : pending, uncertain)
                if !(error is CancellationError && isUntouched) { self.recordQuitFailure(detail) }
            } else {
                detail = item.description
                // A mirror's rollback removes its quarantine.
                if let origin = item.originTransferID { self.forgetMirrorQuarantine { $0.originTransferID == origin } }
            }
            self.recordCompletedTransfer(title: L10n.string("mutation.undo"), detail: detail, outcome: outcome,
                                         retainUntilDismissed: error != nil)
            self.refresh()
            self.mutationState = nil
            self.fileOperationTask = nil
            if outcome != .completed && !self.queuedFileOperations.isEmpty { self.isFileOperationQueuePaused = true }
            if outcome == .completed && !self.isFileOperationQueuePaused { self.startNextQueuedFileOperation() }
        }
    }

    func openSingleRenameSheet() {
        if canMutateFTPActivePanel { requestRemoteRename(); return }
        guard guardMutationPaths(active.isFTPRemote ? [] : active.selectedURLs) else { return }
        if active.isSFTPRemote {
            presentError(SFTPConnectionError.remoteMutationsUnsupported.localizedDescription)
            return
        }
        guard canMutateActivePanel else {
            presentError(writeDeniedMessage(active))
            return
        }
        do {
            let selected = try requireSelection()
            guard selected.count == 1 else {
                presentError(L10n.string("rename.single.selectionRequired"))
                return
            }
            singleRenameSource = selected[0]
            showSingleRenameSheet = true
        } catch {
            presentError(error.localizedDescription)
        }
    }

    func openBatchRenameSheet() {
        guard guardMutationPaths(active.isFTPRemote ? [] : active.selectedURLs) else { return }
        if active.isFTPRemote {
            presentError(FTPConnectionError.renameUnavailable.localizedDescription)
            return
        }
        guard canMutateActivePanel else {
            presentError(writeDeniedMessage(active))
            return
        }
        do {
            renameSources = try requireSelection()
            showBatchRenameSheet = true
        } catch {
            presentError(error.localizedDescription)
        }
    }
    func openNewFolderSheet() {
        guard canCreateDirectoryInActivePanel else {
            presentError(active.isSFTPRemote
                ? SFTPConnectionError.remoteMutationsUnsupported.localizedDescription
                : writeDeniedMessage(active))
            return
        }
        showNewFolderSheet = true
    }

    func openNewFileSheet(in panel: PanelModel, panelID: PanelID) {
        guard tabs(for: panelID).contains(where: { $0.id == panel.id }),
              canCreateNewFile(in: panel) else { return }
        guard let target = NewFileTarget(panelID: panelID, tabID: panel.id, directory: panel.directory) else {
            presentError(FileManagerError.notDirectory(panel.directory).localizedDescription)
            return
        }
        activateTab(panel, in: panelID)
        newFileTarget = target
        showNewFileSheet = true
    }

    @discardableResult
    func createNewFile(named name: String) -> String? {
        guard let target = newFileTarget,
              let panel = tabs(for: target.panelID).first(where: { $0.id == target.tabID }),
              canCreateNewFile(in: panel),
              panel.directory.standardizedFileURL == target.directory,
              target.stillLeadsToFolder else {
            return FileManagerError.itemChangedSinceOperation(newFileTarget?.directory ?? active.directory).localizedDescription
        }
        do {
            try validateMutationPaths([target.creationFolder.appendingPathComponent(name)])
            let destination = try operations.createFile(
                named: name,
                in: target.creationFolder,
                expectedParentIdentity: target.folder.identity
            )
            panel.loadAndSelectCreatedFile(at: destination)
            newFileTarget = nil
            showNewFileSheet = false
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func cancelNewFileSheet() {
        newFileTarget = nil
        showNewFileSheet = false
    }

    /// #208: why Make Symbolic Link in Other Panel is unavailable for `panel`, or nil. Decided
    /// from the panels' loaded state only, never the disk (#187); the item is checked on invoke.
    func symbolicLinkUnavailableReason(in panel: PanelModel, panelID: PanelID) -> String? {
        let destination = activePanel(for: panelID == .left ? .right : .left)
        let panels = [panel, destination]
        if panels.contains(where: \.isBrowsingArchive) {
            return L10n.string("symbolicLink.unavailable.archive")
        }
        if panels.contains(where: { $0.isFTPRemote || $0.isSFTPRemote || !$0.directory.isFileURL
            || ($0.isRemoteReadOnly && $0.smbLocation == nil) }) {
            return L10n.string("symbolicLink.unavailable.remote")
        }
        if panel.isLoading || destination.isLoading || destination.loadError != nil || !canCreateNewFile(in: destination) {
            return L10n.string("symbolicLink.unavailable.folder")
        }
        let entries = panel.selectedEntries
        guard entries.count == 1, entries[0].url.isFileURL else {
            return L10n.string("symbolicLink.unavailable.selection")
        }
        return nil
    }

    func openSymbolicLinkSheet(in panel: PanelModel, panelID: PanelID) {
        guard tabs(for: panelID).contains(where: { $0.id == panel.id }), !hasBlockingModalPresentation,
              symbolicLinkUnavailableReason(in: panel, panelID: panelID) == nil,
              let entry = panel.selectedEntries.first else { return }
        let destinationPanelID: PanelID = panelID == .left ? .right : .left
        let destination = activePanel(for: destinationPanelID)
        let source = entry.url.standardizedFileURL
        var info = stat()
        guard source.path.withCString({ lstat($0, &info) }) == 0 else {
            presentError(FileManagerError.sourceMissing(source).localizedDescription)
            return
        }
        guard let target = SymbolicLinkTarget(source: source, destinationPanelID: destinationPanelID,
                                              destinationTabID: destination.id, directory: destination.directory) else {
            presentError(FileManagerError.notDirectory(destination.directory).localizedDescription)
            return
        }
        activateTab(panel, in: panelID)
        symbolicLinkTarget = target
        showSymbolicLinkSheet = true
    }

    /// Creates the link in the folder captured when the sheet opened. Returns the error to show
    /// in the sheet, which then stays open.
    @discardableResult
    func createSymbolicLink(named name: String) -> String? {
        guard let target = symbolicLinkTarget,
              let panel = tabs(for: target.destinationPanelID).first(where: { $0.id == target.destinationTabID }),
              canCreateNewFile(in: panel),
              panel.directory.standardizedFileURL == target.directory,
              target.stillLeadsToFolder else {
            return FileManagerError.itemChangedSinceOperation(symbolicLinkTarget?.directory ?? inactive.directory).localizedDescription
        }
        do {
            var info = stat()
            guard target.source.path.withCString({ lstat($0, &info) }) == 0 else {
                throw FileManagerError.sourceMissing(target.source)
            }
            try validateMutationPaths([target.creationFolder.appendingPathComponent(name)])
            let link = try operations.createSymbolicLink(
                named: name,
                in: target.creationFolder,
                pointingTo: target.source,
                expectedParentIdentity: target.folder.identity
            )
            panel.loadAndSelectCreatedFile(at: link)
            symbolicLinkTarget = nil
            showSymbolicLinkSheet = false
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    func cancelSymbolicLinkSheet() {
        symbolicLinkTarget = nil
        showSymbolicLinkSheet = false
    }
    /// Returns the error to show in the New Folder sheet, which then stays open (#241). Nil once
    /// the local folder exists, or once the asynchronous FTP request has started.
    @discardableResult
    func createNewFolder(named name: String) -> String? {
        if canMutateFTPActivePanel {
            showNewFolderSheet = false
            createFTPDirectory(named: name)
            return nil
        }
        guard canMutateActivePanel else {
            presentError(active.isSFTPRemote
                ? SFTPConnectionError.remoteMutationsUnsupported.localizedDescription
                : writeDeniedMessage(active))
            return nil
        }
        let trimmed = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard SafeFileOperations.isValidNewItemName(trimmed) else {
            return FileManagerError.invalidName.localizedDescription
        }
        let panel = active
        do {
            try validateMutationPaths([panel.directory.appendingPathComponent(trimmed)])
            let destination = try operations.createDirectory(named: trimmed, in: panel.directory)
            showNewFolderSheet = false
            panel.loadAndSelectCreatedFile(at: destination)
            return nil
        } catch FileManagerError.destinationExists(let destination) {
            return Self.newFolderCollisionMessage(name: trimmed, existing: destination)
        } catch {
            return error.localizedDescription
        }
    }

    /// Names what is in the way without following a symbolic link.
    static func newFolderCollisionMessage(name: String, existing: URL) -> String {
        var info = stat()
        let isFolder = existing.path.withCString { lstat($0, &info) } == 0 && info.st_mode & S_IFMT == S_IFDIR
        return L10n.string(isFolder ? "folder.new.error.folderExists" : "folder.new.error.itemExists", name)
    }
    func renameApplied() {
        showBatchRenameSheet = false
        showSingleRenameSheet = false
        refresh()
    }

    func requireSelection() throws -> [URL] {
        let selectedURLs = try active.validatedSelectedURLs()
        guard !selectedURLs.isEmpty else { throw FileManagerError.noSelection }
        return selectedURLs
    }
}
