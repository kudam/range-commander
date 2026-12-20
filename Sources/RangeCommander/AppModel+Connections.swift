import Foundation
import CoreFoundation
import AppKit
import Darwin
import SwiftUI
import UniformTypeIdentifiers

extension AppModel {
    func openSMBConnectionSheet() {
        smbStatusMessage = nil
        showSMBConnectionSheet = true
    }

    func openFTPManager() {
        guard !active.isRemoteReadOnly || active.isFTPRemote else {
            presentError(L10n.string("error.remoteWriteDenied"))
            return
        }
        let targetPanel = activePanel
        let targetTab = active
        ftpManager.setTargetPanel(targetPanel == .left ? L10n.string("panel.left") : L10n.string("panel.right"))
        ftpManager.onConnected = { [weak self] service, location, session, initialEntries in
            guard let self else { return }
            guard self.attachFTPConnection(
                service: service,
                location: location,
                session: session,
                initialEntries: initialEntries,
                to: targetTab,
                in: targetPanel
            ) else { return }
            self.showFTPManagerSheet = false
        }
        showFTPManagerSheet = true
    }

    func openSFTPManager() {
        guard !active.isRemoteReadOnly || active.isSFTPRemote else {
            presentError(L10n.string("error.remoteWriteDenied")); return
        }
        let targetPanel = activePanel
        let targetTab = active
        sftpManager.setTargetPanel(targetPanel == .left ? L10n.string("panel.left") : L10n.string("panel.right"))
        sftpManager.onConnected = { [weak self] service, location in
            guard let self, self.tabs(for: targetPanel).contains(where: { $0.id == targetTab.id }),
                  !targetTab.isRemoteReadOnly || targetTab.isSFTPRemote,
                  !self.remoteTabHasTransfers(targetTab.id) else {
                Task { await service.disconnect() }; return
            }
            // Restore the saved local state before replacing the remote attachment.
            // Pending queue rows retain their original service and are never retried.
            if let previous = targetTab.sftpServiceHandle {
                targetTab.detachRemote()
                Task { await previous.disconnect() }
            }
            targetTab.attachSFTP(service: service, location: location, username: self.sftpManager.connectedProfile?.username)
            self.showSFTPManagerSheet = false
        }
        showSFTPManagerSheet = true
    }

    func disconnectSFTP(from panelID: PanelID) {
        let panel = panel(panelID)
        guard !remoteTabHasTransfers(panel.id) else { return }
        guard let service = panel.sftpServiceHandle else { panel.detachRemote(); return }
        panel.detachRemote()
        Task { await service.disconnect() }
    }

    func disconnectRemote(from panelID: PanelID) {
        let panel = panel(panelID)
        if panel.isSFTPRemote { disconnectSFTP(from: panelID) }
        else { disconnectFTP(from: panelID) }
    }

    @discardableResult
    func attachFTPConnection(
        service: FTPConnectionService,
        location: RemoteLocation,
        session: RemoteSession,
        initialEntries: RemoteListing,
        to targetTab: PanelModel,
        in panelID: PanelID
    ) -> Bool {
        guard tabs(for: panelID).contains(where: { $0.id == targetTab.id }), !targetTab.isRemoteReadOnly else {
            Task { await service.disconnect(session) }
            return false
        }
        targetTab.attachFTPReadOnly(service: service, location: location, session: session, initialEntries: initialEntries)
        return true
    }

    func disconnectFTP(from panelID: PanelID) {
        let panel = panel(panelID)
        guard !remoteTabHasTransfers(panel.id) else { return }
        guard let session = panel.ftpSessionHandle, let service = panel.ftpServiceHandle else {
            panel.detachRemote(); return
        }
        panel.detachRemote()
        Task { @MainActor in
            await service.disconnect(session)
        }
    }

    func cancelFTPDownload() {
        // Cancellation is only a request. Keep the local destination reserved
        // until the backend has returned and removed any partial output.
        ftpDownloadTask?.cancel()
    }

    static func recentSMBAddress(for location: RemoteLocation) -> String? {
        guard location.scheme == .smb, let share = location.path.split(separator: "/").first else { return nil }
        var components = URLComponents()
        components.scheme = "smb"
        components.host = location.host
        if location.port != 445 { components.port = location.port }
        components.path = "/" + share
        return components.url?.absoluteString
    }

    private func rememberSMBServer(_ location: RemoteLocation) {
        guard let address = Self.recentSMBAddress(for: location) else { return }
        let previous = recentSMBServers.filter { $0.caseInsensitiveCompare(address) != .orderedSame }
        let updated = Array(([address] + previous).prefix(10))
        recentSMBServers = updated
        sessionDefaults.set(updated, forKey: "recentSMBServers")
    }

    func connectSMB(address: String) {
        smbConnectTask?.cancel()
        smbConnectionGeneration += 1
        let generation = smbConnectionGeneration
        smbIsConnecting = true
        smbStatusMessage = nil
        let targetPanel = activePanel
        let targetTab = active
        smbTargetTabID = targetTab.id
        smbTargetPanelID = targetPanel
        smbConnectTask = Task { [weak self] in
            guard let self else { return }
            do {
                let location = try Self.parseSMBAddress(address)
                let session = try await smbService.connect(to: location)
                guard !Task.isCancelled, smbConnectionGeneration == generation else {
                    await smbService.disconnect(session)
                    return
                }
                pendingSMBSession = session
                try await finishSMBConnection(for: targetPanel, targetTabID: targetTab.id, session: session)
            } catch {
                guard !Task.isCancelled, smbConnectionGeneration == generation else { return }
                smbStatusMessage = error.localizedDescription
            }
            guard smbConnectionGeneration == generation else { return }
            smbIsConnecting = false
            smbConnectTask = nil
        }
    }

    func retrySMBConnection() {
        guard let session = pendingSMBSession,
              let targetTabID = smbTargetTabID,
              let targetPanel = smbTargetPanelID,
              tabs(for: targetPanel).contains(where: { $0.id == targetTabID }) else { return }
        smbConnectTask?.cancel()
        smbConnectionGeneration += 1
        let generation = smbConnectionGeneration
        smbIsConnecting = true
        smbConnectTask = Task { [weak self] in
            guard let self else { return }
            do {
                try await finishSMBConnection(for: targetPanel, targetTabID: targetTabID, session: session)
            } catch {
                guard !Task.isCancelled, smbConnectionGeneration == generation else { return }
                smbStatusMessage = error.localizedDescription
            }
            guard smbConnectionGeneration == generation else { return }
            smbIsConnecting = false
            smbConnectTask = nil
        }
    }

    func cancelSMBConnection() {
        smbConnectTask?.cancel()
        smbConnectTask = nil
        smbConnectionGeneration += 1
        pendingSMBSession = nil
        smbTargetTabID = nil
        smbTargetPanelID = nil
        smbStatusMessage = nil
        smbIsConnecting = false
        showSMBConnectionSheet = false
    }

    func detachRemote(from panelID: PanelID) {
        guard !remoteTabHasTransfers(panel(panelID).id) else { return }
        panel(panelID).detachRemote()
    }
    func remoteTabHasTransfers(_ id: UUID) -> Bool {
        ([activeQueuedFileOperation].compactMap { $0 } + queuedFileOperations).contains { request in
            guard let remote = request.remoteCopy else { return false }
            return remote.sourceTabID == id || remote.destinationTabID == id
        }
    }

    func uploadFTPSelection() { copyRemoteSelection() }
    func downloadFTPSelection() { copyRemoteSelection() }
    func uploadSFTPSelection() { copyRemoteSelection() }
    func downloadSFTPSelection() { copyRemoteSelection() }

    func remoteService(for panel: PanelModel) -> (any RemoteTransferService)? {
        if let service = panel.sftpServiceHandle { return SFTPTransferService(service: service) }
        if let service = panel.ftpServiceHandle, let session = panel.ftpSessionHandle {
            return FTPTransferService(service: service, session: session)
        }
        return nil
    }

    func copyRemoteSelection() { transferRemoteSelection(kind: .copy) }

    /// F5 or F6 between a local panel and a server panel. A move copies each top-level item and
    /// then deletes its source (#218).
    func transferRemoteSelection(kind: FileOperationProgress.Kind) {
        let downloading = active.isFTPRemote || active.isSFTPRemote
        let uploading = inactive.isFTPRemote || inactive.isSFTPRemote
        guard !confirmsCopyAndMove || (!hasBlockingModalPresentation && NSApp?.modalWindow == nil),
              canAcceptFileOperationInput, !active.selectedEntries.isEmpty else { return }
        if kind == .move, downloading, uploading { presentError(L10n.string("remote.move.serverToServer")); return }
        guard kind == .move ? canMoveSelection : canTransferSelection else { return }
        guard downloading != uploading, !(downloading ? inactive : active).isRemoteReadOnly,
              let service = remoteService(for: downloading ? active : inactive) else {
            presentError(L10n.string(kind == .move ? "remote.move.serverToServer" : "remote.transfer.serverToServer")); return
        }
        do {
            let entries = active.selectedEntries
            let paths = entries.map(\.url)
            for entry in active.selectedEntries { try RemotePath.validateName(entry.name) }
            let originalTarget = inactive.directory
            let identities = try (uploading ? paths : [originalTarget]).map { try FileObjectIdentity.capture(at: $0) }
            let sourceTabID = active.id, destinationTabID = inactive.id
            let remotePanel = downloading ? active : inactive
            guard let location = remotePanel.ftpRemoteLocation ?? remotePanel.sftpRemoteLocation else { return }
            let prompt = TransferConfirmation(kind: kind, entries: entries, destination: originalTarget,
                                              remoteDestination: uploading ? location : nil,
                                              destinationPanel: activePanel == .left ? .right : .left,
                                              cannotBeUndone: kind == .move)
            let submit: (URL) throws -> Void = { [self] target in
                let editedTarget = uploading
                    ? !target.path.utf8.elementsEqual(originalTarget.path.utf8)
                    : target.standardizedFileURL.path != originalTarget.standardizedFileURL.path
                let localIdentities = downloading && editedTarget
                    ? [try FileObjectIdentity.capture(at: target)] : identities
                let remote = RemoteCopyRequest(service: service, uploading: uploading, paths: paths, target: target, location: location,
                    localIdentities: localIdentities, sourceTabID: sourceTabID, destinationTabID: destinationTabID,
                    validateTargetDirectory: uploading && editedTarget, isMove: kind == .move)
                let request = QueuedFileOperation(kind: kind, sources: paths, targetDirectory: target, remoteCopy: remote)
                if canEnqueueFileOperation { queuedFileOperations.append(request) }
                else if guardMutationAvailable() { startFileOperation(request) }
            }
            if !confirmsCopyAndMove { try submit(originalTarget); return }
            guard transferConfirmationTask == nil, let path = transferConfirmationPresenter(prompt) else { return }
            transferConfirmationTask = Task { @MainActor in
                defer { transferConfirmationTask = nil }
                do { try submit(await confirmedTransferDestination(path, isRemote: uploading)) }
                catch { presentError(error.localizedDescription) }
            }
        } catch { presentError(error.localizedDescription) }
    }

    func startRemoteCopy(_ request: QueuedFileOperation) {
        guard let remote = request.remoteCopy else { return }
        let id = UUID()
        activeQueuedFileOperation = request
        activeMutationFootprint = request.mutationFootprint
        progressRateSmoother.reset(); lastProgressPublishUptime = 0; lastProgressSampleUptime = 0
        mutationState = MutationState(id: id, progress: MutationProgress(kind: remote.isMove ? .move : .copy, completed: 0, total: nil))
        let runner = fileOperationRunner
        fileOperationTask = Task { @MainActor [weak self] in
            var results: [CopyItemResult] = []
            var failure: Error?
            let engine = RemoteTransferEngine(service: remote.service)
            do {
                results = try await engine.copy(remote, runner: runner, progress: { [weak self] progress in
                    let uptime = ProcessInfo.processInfo.systemUptime
                    Task { @MainActor [weak self] in self?.updateFileOperationProgress(progress, id: id, uptime: uptime) }
                }, conflict: { info in
                    await Self.resolveRemoteConflict(info, location: remote.location, isMove: remote.isMove)
                })
            } catch {
                failure = error
                results = (error as? RemoteCopyExecutionFailure)?.results ?? []
            }
            // One note for the whole operation, however many files it concerns (#215).
            let timeNote = await engine.modificationTimesNotKept ? L10n.string("remote.transfer.timesNotKept") : nil
            guard let self, self.mutationState?.id == id else { return }
            let cancelled = Task.isCancelled || failure is CancellationError || (failure as? FTPConnectionError) == .cancelled
                || (failure as? RemoteCopyExecutionFailure)?.wasCancelled == true
            let unsafeRollback = (failure as? LocalCopyExecutionFailure).map { $0.disposition != .clean } ?? false
            let outcome: CompletedTransferOutcome = failure == nil ? .completed : (cancelled && !unsafeRollback ? .cancelled : .failed)
            // A cancelled transfer publishes nothing under its final name if only its connection failed.
            if let failure, !(cancelled && (failure is FTPConnectionError || failure is SFTPConnectionError)) {
                self.recordQuitFailure(failure)
            }
            let paths = remote.endpointPaths
            let resultDetails = remote.resultDetails(results)
            let resultLines = results.map { result in
                let directory = result.destination.deletingLastPathComponent().lastPathComponent
                let target = remote.uploading ? remote.location.displayPath("/" + directory) : directory
                return "\(result.outcome.title): \(result.destination.lastPathComponent) → \(target)"
            }.joined(separator: "\n")
            // A cancelled download copy publishes nothing; a cancelled move keeps the items it already moved.
            let message = failure.map { error in
                cancelled && !remote.uploading && !remote.isMove && !unsafeRollback
                    ? L10n.string("transfers.cancelledRolledBack") : error.localizedDescription
            }
            let note = remote.isMove ? "\n" + L10n.string("remote.move.noUndo")
                : (remote.uploading ? "\n" + L10n.string("remote.transfer.noRollback") : "")
            let detail = message.map { message in
                message + " — " + paths + note + (results.isEmpty ? "" : "\n" + resultDetails)
            } ?? (results.isEmpty ? paths : resultDetails)
            // A failed row shows the same short form as a completed one, with its notes (#243).
            var compactDetail: String? = message.map { message in
                message + " — " + remote.shortEndpointPaths + note + (results.isEmpty ? "" : "\n" + resultLines)
            } ?? resultLines
            if let timeNote, let lines = compactDetail, !lines.isEmpty { compactDetail = timeNote + "\n" + lines }
            // A server transfer has no Undo: its row has no origin in the history.
            self.recordCompletedTransfer(title: L10n.string(remote.isMove ? "toolbar.move" : "toolbar.copy"),
                                         detail: timeNote.map { $0 + "\n" + detail } ?? detail, outcome: outcome,
                                         retainUntilDismissed: failure != nil, copyResults: results, isMove: remote.isMove,
                                         compactDetail: compactDetail?.isEmpty == true ? nil : compactDetail)
            self.mutationState = nil; self.activeQueuedFileOperation = nil; self.activeMutationFootprint = nil
            self.fileOperationTask = nil
            for panel in self.leftTabs + self.rightTabs where panel.id == remote.sourceTabID || panel.id == remote.destinationTabID { panel.load() }
            // Each row records its own failure. A lost remote connection does not
            // pause unrelated work already admitted to the shared queue.
            self.startNextQueuedFileOperation()
        }
    }

    static func remoteConflictComparison(_ conflict: RemoteConflict, location: RemoteLocation) -> [ConflictComparisonSection] {
        func item(_ info: RemoteEntry, url: URL, isRemote: Bool) -> ConflictItemPresentation {
            let type = L10n.string(info.isDirectory ? "copy.conflict.folder" : (info.isRegularFile ? "copy.conflict.file" : "copy.conflict.link"))
            return ConflictItemPresentation(path: isRemote ? location.displayPath(url.path) : conflictLocalPath(url),
                type: type, size: info.isDirectory ? nil : info.size, date: info.modified)
        }
        return conflictComparison(item(conflict.sourceInfo, url: conflict.source, isRemote: !conflict.destinationIsRemote),
                                  item(conflict.destinationInfo, url: conflict.destination, isRemote: conflict.destinationIsRemote))
    }

    /// The message for a server conflict. A local item replaced by F6 from a server goes to the
    /// Trash, but that move has no Undo (#234).
    static func remoteConflictMessage(_ conflict: RemoteConflict, isMove: Bool) -> String {
        guard conflict.destinationIsRemote else {
            return conflictMessage(destinationIsDirectory: conflict.destinationInfo.isDirectory, undoAvailable: !isMove)
        }
        return L10n.string("remote.conflict.message")
            + (remoteConflictAllowsReplacement(conflict) ? "" : "\n" + L10n.string("remote.transfer.directoryReplacement"))
    }

    static func remoteConflictAllowsReplacement(_ conflict: RemoteConflict) -> Bool {
        !conflict.destinationIsRemote || (conflict.sourceInfo.isRegularFile && conflict.destinationInfo.isRegularFile)
    }

    static func resolveRemoteConflict(_ conflict: RemoteConflict, location: RemoteLocation, isMove: Bool) -> CopyConflictDecision {
        resolveCopyConflict(source: conflict.source, destination: conflict.destination,
                            comparison: remoteConflictComparison(conflict, location: location),
                            message: remoteConflictMessage(conflict, isMove: isMove),
                            allowsReplacement: remoteConflictAllowsReplacement(conflict))
    }

    func createFTPDirectory(named name: String) {
        guard let service = remoteService(for: active) else { return }
        let name = name.trimmingCharacters(in: .whitespacesAndNewlines)
        let parent = active.directory.path
        runRemoteMutation { try await service.createUserDirectory(named: name, in: parent) }
    }

    func requestRemoteRename() {
        guard active.selectedEntries.count == 1, let entry = active.selectedEntries.first,
              let service = remoteService(for: active), guardMutationAvailable() else { return }
        let alert = NSAlert()
        alert.messageText = L10n.string("rename.single.title")
        alert.informativeText = L10n.string("remote.mutation.noUndo")
        let field = NSTextField(string: entry.name); field.frame = NSRect(x: 0, y: 0, width: 350, height: 24)
        field.setAccessibilityLabel(L10n.string("rename.candidate"))
        alert.accessoryView = field
        alert.addButton(withTitle: L10n.string("rename.apply")); alert.addButton(withTitle: L10n.string("dialog.cancel"))
        guard Self.presentPrompt(alert) == .alertFirstButtonReturn else { return }
        let name = field.stringValue
        let parent = active.directory.path
        runRemoteMutation { try await service.renameUserItem(entry.url.path, to: name, in: parent) }
    }

    func requestRemoteDelete() {
        guard let service = remoteService(for: active), !active.selectedEntries.isEmpty,
              let location = active.ftpRemoteLocation ?? active.sftpRemoteLocation else { return }
        let sources = active.selectedEntries.map(\.url)
        let paths = sources.map(\.path)
        let summary = TrashConfirmationSummary(sources: sources, panel: activePanel, directory: active.directory)
        let message = Self.remoteDeleteMessage(summary: summary, location: location)
        // Deletion checks for cancellation between items. Other changes are short, and a cancelled
        // request could leave an unknown result.
        runRemoteMutation(canCancel: true) {
            let engine = RemoteTransferEngine(service: service)
            let plan = try await engine.remoteTree(paths, forDeletion: true)
            let confirmed = await MainActor.run {
                let alert = NSAlert(); alert.alertStyle = .warning
                alert.messageText = L10n.string("ftp.delete.confirmTitle")
                alert.informativeText = message
                alert.addButton(withTitle: L10n.string("ftp.delete.confirmAction")); alert.addButton(withTitle: L10n.string("dialog.cancel"))
                return Self.presentPrompt(alert) == .alertFirstButtonReturn
            }
            guard confirmed else { throw CancellationError() }
            try await engine.delete(plan)
        }
    }

    static func remoteDeleteMessage(summary: TrashConfirmationSummary, location: RemoteLocation) -> String {
        var lines = [L10n.string("delete.permanent.count", summary.itemCount),
                     "\(location.scheme.rawValue.uppercased()) · \(location.host):\(location.port)",
                     L10n.string("remote.delete.path", summary.sourceDirectory.path),
                     summary.sampleNames.joined(separator: "\n")]
        if summary.omittedCount > 0 { lines.append(L10n.string("remote.delete.omitted", summary.omittedCount)) }
        lines.append(L10n.string("remote.delete.recursive"))
        lines.append(L10n.string("remote.mutation.noUndo"))
        return lines.joined(separator: "\n\n")
    }

    private func runRemoteMutation(canCancel: Bool = false, _ operation: @escaping @Sendable () async throws -> Void) {
        guard guardMutationAvailable() else { return }
        let panel = active
        isFTPMutationBusy = true
        canCancelFTPMutation = canCancel
        ftpMutationTask = Task { @MainActor [weak self] in
            do { try await operation() }
            catch {
                self?.recordQuitFailure(error)
                if !(error is CancellationError) { self?.presentError(error.localizedDescription) }
            }
            panel.load()
            self?.isFTPMutationBusy = false; self?.ftpMutationTask = nil
            self?.startNextQueuedFileOperation()
        }
    }
    func finishSMBConnection(for panelID: PanelID, targetTabID: UUID, session: SMBRemoteSession) async throws {
        guard tabs(for: panelID).contains(where: { $0.id == targetTabID }) else {
            pendingSMBSession = nil
            smbTargetTabID = nil
            smbTargetPanelID = nil
            return
        }
        guard let mountedURL = await smbService.mountedURL(for: session) else {
            smbStatusMessage = L10n.string("smb.connection.systemOpened")
            return
        }
        // The tab may have been closed while the mount lookup was waiting.
        guard tabs(for: panelID).contains(where: { $0.id == targetTabID }), !Task.isCancelled else { return }
        rememberSMBServer(session.location)
        let targetTab: PanelModel
        if let existing = tabs(for: panelID).first(where: {
            !$0.isRemoteReadOnly && $0.directory.standardizedFileURL == mountedURL.standardizedFileURL
        }) {
            activateTab(existing, in: panelID)
            targetTab = existing
        } else {
            createTab(in: panelID)
            targetTab = activePanel(for: panelID)
        }
        targetTab.prepareMountedDirectory(mountedURL)
        let directoryToReload = targetTab.directory
        let access = await requestFolderAccess(
            mountedURL,
            L10n.string("permission.smbMessage"),
            true
        )
        guard tabs(for: panelID).contains(where: { $0.id == targetTab.id }), !Task.isCancelled else { return }
        switch access {
        case .alreadyGranted:
            targetTab.navigate(to: directoryToReload)
        case .granted(let selectedRoot):
            let exactRoot = try await BoundedFileSystemWork.connections.run {
                ResolvedPathContainment.resolved(selectedRoot) == ResolvedPathContainment.resolved(mountedURL)
            }
            guard exactRoot else {
                targetTab.showAccessRequiredError(L10n.string("permission.exactMountRequired"))
                smbStatusMessage = L10n.string("permission.exactMountRequired")
                showSMBConnectionSheet = false
                return
            }
            targetTab.navigate(to: directoryToReload)
        case .cancelled:
            // The system mount succeeded; keep its tab available so the user can retry
            // folder access from the panel. Never unmount it when the permission sheet closes.
            targetTab.showAccessRequiredError(L10n.string("permission.smbAccessRequired"))
            smbStatusMessage = L10n.string("permission.smbAccessRequired")
            showSMBConnectionSheet = false
            pendingSMBSession = nil
            smbTargetTabID = nil
            smbTargetPanelID = nil
            return
        case .selectedFolderDoesNotContainTarget, .selectedFolderMustMatchTarget, .failed:
            // The system mount succeeded; keep its tab available so the user can retry
            // folder access from the panel. Never unmount it when the permission sheet closes.
            targetTab.showAccessRequiredError(access.message ?? L10n.string("permission.smbAccessRequired"))
            smbStatusMessage = L10n.string("permission.smbAccessRequired")
            showSMBConnectionSheet = false
            pendingSMBSession = nil
            smbTargetTabID = nil
            smbTargetPanelID = nil
            return
        }
        pendingSMBSession = nil
        smbTargetTabID = nil
        smbTargetPanelID = nil
        smbStatusMessage = nil
        showSMBConnectionSheet = false
    }

    private static func sameSMBShare(_ lhs: RemoteLocation, _ rhs: RemoteLocation) -> Bool {
        guard lhs.scheme == .smb, rhs.scheme == .smb,
              lhs.port == rhs.port,
              lhs.host.caseInsensitiveCompare(rhs.host) == .orderedSame,
              let leftShare = lhs.path.split(separator: "/").first,
              let rightShare = rhs.path.split(separator: "/").first else { return false }
        return leftShare.caseInsensitiveCompare(rightShare) == .orderedSame
    }

    private static func parseSMBAddress(_ input: String) throws -> RemoteLocation {
        let trimmed = input.trimmingCharacters(in: .whitespacesAndNewlines)
        guard let url = URL(string: trimmed) else { throw SMBConnectionError.invalidLocation }
        return try RemoteLocation(smbURL: url)
    }
}
