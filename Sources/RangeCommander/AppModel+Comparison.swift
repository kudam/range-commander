import Foundation
import CoreFoundation
import AppKit
import Combine
import Darwin
import SwiftUI
import UniformTypeIdentifiers

extension AppModel {
    func deferMirrorRecovery() {
        mirrorRecoveryJournal = nil
    }

    /// Offers the first recoverable mirror record without probing its roots on the main actor.
    func refreshMirrorRecovery() {
        isCheckingMirrorRecovery = true
        Task { @MainActor [weak self] in
            defer {
                self?.isCheckingMirrorRecovery = false
                self?.offerReplacedOriginals()
            }
            do {
                let journals = try await FolderMirrorJournalStore.scanRecoverable()
                guard self?.isQuitting != true else { return }
                self?.mirrorRecoveryJournal = journals.sorted { $0.id.uuidString < $1.id.uuidString }.first
            } catch {
                self?.presentError(L10n.string("folderMirror.recoveryScanFailed", error.localizedDescription))
            }
        }
    }

    func discardMirrorRecovery() {
        guard let journal = mirrorRecoveryJournal else { return }
        mirrorRecoveryJournal = nil
        do {
            try FolderMirrorJournalStore().abandon(journal)
            refreshMirrorRecovery()
        } catch {
            presentError(L10n.string("folderMirror.recoveryScanFailed", error.localizedDescription))
        }
    }

    func rollbackMirrorRecovery() {
        guard let journal = mirrorRecoveryJournal else { return }
        guard guardMutationAvailable() else {
            presentError(FileMutationConflict(path: nil).localizedDescription)
            return
        }
        mirrorRecoveryJournal = nil
        isRollingBackMirrorRecovery = true
        let rollback = mirrorRecoveryRollbackRunner
        let worker = Task.detached { () -> Error? in
            do {
                try rollback(journal)
                return nil
            } catch {
                return error
            }
        }
        mirrorRecoveryTask = Task { @MainActor [weak self] in
            let error = await worker.value
            guard let self else { return }
            self.mirrorRecoveryTask = nil
            self.isRollingBackMirrorRecovery = false
            self.refresh()
            if let error {
                let message = L10n.string("folderMirror.recoveryFailed", journal.stagingRoot.path, error.localizedDescription)
                self.recordQuitFailure(message)
                self.presentError(message)
            } else {
                self.refreshMirrorRecovery()
            }
            if !self.isFileOperationQueuePaused {
                self.startNextQueuedFileOperation()
            }
        }
    }
    var folderComparisonUnavailableReason: String? {
        if leftPanel.isRemoteReadOnly || rightPanel.isRemoteReadOnly {
            return L10n.string("comparison.unavailable.remote")
        }
        if leftPanel.isLoading || rightPanel.isLoading {
            return L10n.string("comparison.unavailable.loading")
        }
        if !folderComparisonService.canInspectRoot(leftPanel.directory)
            || !folderComparisonService.canInspectRoot(rightPanel.directory) {
            return L10n.string("comparison.unavailable.root")
        }
        return nil
    }

    var canStartFolderComparison: Bool { folderComparisonUnavailableReason == nil }
    /// Menu enablement from the listing only; starting a comparison checks both files themselves.
    var fileContentComparisonUnavailableReason: String? {
        if hasBlockingModalPresentation || folderComparisonPresentation != nil {
            return L10n.string("contentComparison.unavailable.modal")
        }
        for (side, panel) in [(FileContentComparisonSide.left, leftPanel), (.right, rightPanel)] {
            if panel.isRemoteReadOnly {
                return L10n.string("contentComparison.unavailable.remote", L10n.string(side == .left ? "panel.left" : "panel.right"))
            }
            if panel.isLoading {
                return L10n.string("contentComparison.unavailable.loading", L10n.string(side == .left ? "panel.left" : "panel.right"))
            }
            let selected = panel.selectedEntries
            guard selected.count == 1 else {
                return L10n.string("contentComparison.unavailable.selection", L10n.string(side == .left ? "panel.left" : "panel.right"))
            }
            guard !selected[0].isDirectory else {
                return L10n.string("contentComparison.unavailable.folder", L10n.string(side == .left ? "panel.left" : "panel.right"))
            }
            // A listed regular file that is not a link; `fileContentComparisonFileFailure` checks the disk.
            guard selected[0].url.isFileURL, case .knownRegularFile = selected[0].selectionSize else {
                return L10n.string("contentComparison.unavailable.unsupported", L10n.string(side == .left ? "panel.left" : "panel.right"))
            }
        }
        return nil
    }

    /// Why a selected file can no longer be compared, checked on disk when a comparison starts.
    private func fileContentComparisonFileFailure(left: URL, right: URL) -> String? {
        for (side, url) in [(FileContentComparisonSide.left, left), (.right, right)]
        where !FileContentComparisonService.isRegularFileWithoutFollowingSymlinks(at: url) {
            return L10n.string("contentComparison.unavailable.unsupported", L10n.string(side == .left ? "panel.left" : "panel.right"))
        }
        return nil
    }

    var canStartFileContentComparison: Bool {
        fileContentComparisonUnavailableReason == nil && !isFileContentComparisonTaskRunning
    }

    var canStartFileByteComparison: Bool {
        fileContentComparisonUnavailableReason == nil && !isFileByteComparisonTaskRunning
    }

    var isFileContentComparisonRunning: Bool {
        isFileContentComparisonTaskRunning || isFileByteComparisonTaskRunning
    }

    /// Compatibility projection for callers that only need to know whether an
    /// archive is active. The mutation state remains the single source of truth.
    func startFileContentComparison() {
        guard canStartFileContentComparison else { return }
        let leftPanel = activePanel(for: .left)
        let rightPanel = activePanel(for: .right)
        let left = leftPanel.selectedEntries[0].url
        let right = rightPanel.selectedEntries[0].url
        if let failure = fileContentComparisonFileFailure(left: left, right: right) {
            presentError(failure)
            return
        }
        let request = FileContentComparisonRequest(leftURL: left, rightURL: right)
        let presentationID = UUID()
        fileContentComparisonPresentation = FileContentComparisonPresentation(
            id: presentationID,
            leftTabID: leftPanel.id,
            rightTabID: rightPanel.id,
            request: request,
            mode: .text,
            status: .comparing
        )
        fileContentComparisonTask = Task { @MainActor [weak self] in
            await self?.runFileContentComparison(request, presentationID: presentationID, permissionAttempts: [])
        }
    }

    func startFileByteComparison() {
        guard canStartFileByteComparison else { return }
        let leftPanel = activePanel(for: .left)
        let rightPanel = activePanel(for: .right)
        let left = leftPanel.selectedEntries[0].url
        let right = rightPanel.selectedEntries[0].url
        if let failure = fileContentComparisonFileFailure(left: left, right: right) {
            presentError(failure)
            return
        }
        let request = FileContentComparisonRequest(leftURL: left, rightURL: right)
        let presentationID = UUID()
        fileContentComparisonPresentation = FileContentComparisonPresentation(
            id: presentationID,
            leftTabID: leftPanel.id,
            rightTabID: rightPanel.id,
            request: request,
            mode: .bytes,
            status: .comparingBytes(completedBytes: 0, totalBytes: 0)
        )
        fileByteComparisonTask = Task { @MainActor [weak self] in
            await self?.runFileByteComparison(request, presentationID: presentationID, permissionAttempts: [])
        }
    }

    func cancelFileContentComparison() {
        guard var presentation = fileContentComparisonPresentation,
              fileContentComparisonTask != nil || fileByteComparisonTask != nil else { return }
        fileContentComparisonWorkerTask?.cancel()
        fileByteComparisonWorkerTask?.cancel()
        fileContentComparisonTask?.cancel()
        fileByteComparisonTask?.cancel()
        presentation.status = .cancelled
        fileContentComparisonPresentation = presentation
    }

    func dismissFileContentComparison() {
        fileContentComparisonWorkerTask?.cancel()
        fileByteComparisonWorkerTask?.cancel()
        fileContentComparisonTask?.cancel()
        fileByteComparisonTask?.cancel()
        fileContentComparisonWorkerTask = nil
        fileByteComparisonWorkerTask = nil
        fileContentComparisonTask = nil
        fileByteComparisonTask = nil
        fileContentComparisonPresentation = nil
    }

    func fileContentComparisonSheetDidDismiss() {
        dismissFileContentComparison()
    }

    private func runFileContentComparison(
        _ request: FileContentComparisonRequest,
        presentationID: UUID,
        permissionAttempts: Set<String>
    ) async {
        let worker = Task.detached(priority: .userInitiated) { [fileContentComparisonService] in
            try fileContentComparisonService.compare(request)
        }
        fileContentComparisonWorkerTask = worker
        do {
            let result = try await worker.value
            try Task.checkCancellation()
            updateFileContentComparisonStatus(.completed(result), presentationID: presentationID)
        } catch let error as FileContentComparisonError {
            if case .permissionRequired(let deniedURL) = error {
                let side: FileContentComparisonSide = deniedURL.standardizedFileURL == request.leftURL
                    ? .left : .right
                let accessURL = deniedURL.deletingLastPathComponent().standardizedFileURL
                let key = accessURL.path
                guard !permissionAttempts.contains(key) else {
                    updateFileContentComparisonStatus(.failed(.permissionCancelled(deniedURL)), presentationID: presentationID)
                    fileContentComparisonWorkerTask = nil
                    fileContentComparisonTask = nil
                    return
                }
                updateFileContentComparisonStatus(.requestingPermission(side, accessURL), presentationID: presentationID)
                await Task.yield()
                guard !Task.isCancelled else {
                    updateFileContentComparisonStatus(.cancelled, presentationID: presentationID)
                    fileContentComparisonWorkerTask = nil
                    fileContentComparisonTask = nil
                    return
                }
                let sideName = L10n.string(side == .left ? "panel.left" : "panel.right")
                let purpose = L10n.string("contentComparison.permissionPurpose", sideName, accessURL.path)
                let access = requestComparisonAccess(accessURL, purpose)
                guard access.isGranted else {
                    updateFileContentComparisonStatus(.failed(.permissionCancelled(deniedURL)), presentationID: presentationID)
                    fileContentComparisonWorkerTask = nil
                    fileContentComparisonTask = nil
                    return
                }
                fileContentComparisonWorkerTask = nil
                await runFileContentComparison(
                    request,
                    presentationID: presentationID,
                    permissionAttempts: permissionAttempts.union([key])
                )
                return
            }
            updateFileContentComparisonStatus(error == .cancelled ? .cancelled : .failed(error), presentationID: presentationID)
        } catch is CancellationError {
            updateFileContentComparisonStatus(.cancelled, presentationID: presentationID)
        } catch {
            updateFileContentComparisonStatus(.failed(.readFailed(request.leftURL)), presentationID: presentationID)
        }
        fileContentComparisonWorkerTask = nil
        fileContentComparisonTask = nil
    }

    private func runFileByteComparison(
        _ request: FileContentComparisonRequest,
        presentationID: UUID,
        permissionAttempts: Set<String>
    ) async {
        guard !Task.isCancelled else {
            updateFileContentComparisonStatus(.cancelled, presentationID: presentationID)
            fileByteComparisonTask = nil
            return
        }
        let byteRequest = FileByteComparisonRequest(leftURL: request.leftURL, rightURL: request.rightURL)
        let (progressStream, progressContinuation) = AsyncStream<(Int64, Int64)>.makeStream()
        let progressTask = Task { @MainActor [weak self] in
            for await (completed, total) in progressStream {
                guard !Task.isCancelled else { return }
                self?.updateFileByteComparisonProgress(completed, total: total, presentationID: presentationID)
            }
        }
        defer { progressTask.cancel() }
        let worker = Task.detached(priority: .userInitiated) {
            let service = FileByteComparisonService(
                didProgress: { completed, total in progressContinuation.yield((completed, total)) }
            )
            defer { progressContinuation.finish() }
            return try service.compareDetails(byteRequest)
        }
        fileByteComparisonWorkerTask = worker
        do {
            let result = try await worker.value
            try Task.checkCancellation()
            updateFileContentComparisonStatus(.byteComparisonCompleted(result), presentationID: presentationID)
        } catch let error as FileByteComparisonError {
            if case .permissionRequired(let deniedURL) = error {
                let side: FileContentComparisonSide = deniedURL.standardizedFileURL == request.leftURL ? .left : .right
                let accessURL = deniedURL.deletingLastPathComponent().standardizedFileURL
                let key = accessURL.path
                guard !permissionAttempts.contains(key) else {
                    updateFileContentComparisonStatus(.byteComparisonFailed(.permissionCancelled(deniedURL)), presentationID: presentationID)
                    fileByteComparisonWorkerTask = nil
                    fileByteComparisonTask = nil
                    return
                }
                updateFileContentComparisonStatus(.requestingPermission(side, accessURL), presentationID: presentationID)
                await Task.yield()
                guard !Task.isCancelled else {
                    updateFileContentComparisonStatus(.cancelled, presentationID: presentationID)
                    fileByteComparisonWorkerTask = nil
                    fileByteComparisonTask = nil
                    return
                }
                let sideName = L10n.string(side == .left ? "panel.left" : "panel.right")
                let purpose = L10n.string("byteComparison.permissionPurpose", sideName, accessURL.path)
                let access = requestComparisonAccess(accessURL, purpose)
                if case .cancelled = access {
                    updateFileContentComparisonStatus(.cancelled, presentationID: presentationID)
                    fileByteComparisonWorkerTask = nil
                    fileByteComparisonTask = nil
                    return
                }
                guard access.isGranted else {
                    updateFileContentComparisonStatus(.byteComparisonFailed(.permissionCancelled(deniedURL)), presentationID: presentationID)
                    fileByteComparisonWorkerTask = nil
                    fileByteComparisonTask = nil
                    return
                }
                fileByteComparisonWorkerTask = nil
                await runFileByteComparison(
                    request,
                    presentationID: presentationID,
                    permissionAttempts: permissionAttempts.union([key])
                )
                return
            }
            updateFileContentComparisonStatus(
                error == .cancelled ? .cancelled : .byteComparisonFailed(error),
                presentationID: presentationID
            )
        } catch is CancellationError {
            updateFileContentComparisonStatus(.cancelled, presentationID: presentationID)
        } catch {
            updateFileContentComparisonStatus(.byteComparisonFailed(.readFailed(request.leftURL)), presentationID: presentationID)
        }
        fileByteComparisonWorkerTask = nil
        fileByteComparisonTask = nil
    }

    private func updateFileContentComparisonStatus(
        _ status: FileContentComparisonStatus,
        presentationID: UUID
    ) {
        guard var presentation = fileContentComparisonPresentation,
              presentation.id == presentationID else { return }
        presentation.status = status
        fileContentComparisonPresentation = presentation
    }

    private func updateFileByteComparisonProgress(_ completed: Int64, total: Int64, presentationID: UUID) {
        guard var presentation = fileContentComparisonPresentation,
              presentation.id == presentationID,
              case .comparingBytes = presentation.status else { return }
        presentation.status = .comparingBytes(completedBytes: completed, totalBytes: total)
        fileContentComparisonPresentation = presentation
    }

    func startFolderComparison() {
        guard !isFolderComparisonRunning else { return }
        guard canStartFolderComparison else {
            presentError(folderComparisonUnavailableReason)
            return
        }
        let left = activePanel(for: .left)
        let right = activePanel(for: .right)
        let snapshot = FolderComparisonSnapshot(
            leftTabID: left.id,
            leftRoot: left.directory,
            rightTabID: right.id,
            rightRoot: right.directory
        )
        startFolderComparisonRun(FolderComparisonPresentation(id: UUID(), snapshot: snapshot, status: .scanning(nil)))
    }

    func cancelFolderComparison() {
        guard var presentation = folderComparisonPresentation,
              folderComparisonTask != nil else { return }
        folderComparisonTask?.cancel()
        presentation.status = .cancelled
        folderComparisonPresentation = presentation
    }

    func dismissFolderComparison() {
        folderComparisonTask?.cancel()
        folderCopyTask?.cancel()
        folderComparisonPresentation = nil
    }

    func refreshFolderComparison() {
        guard let presentation = folderComparisonPresentation, !isFolderComparisonRunning,
              folderCopyTask == nil else { return }
        startFolderComparisonRun(FolderComparisonPresentation(id: presentation.id,
            snapshot: presentation.snapshot, status: .scanning(nil)))
    }

    /// The Compare Panels options can change only when no comparison runs and no copy flow is in progress.
    var canChangeFolderComparisonOptions: Bool {
        guard let presentation = folderComparisonPresentation, folderCopyTask == nil else { return false }
        return presentation.canChangeOptions
    }

    /// Re-runs the comparison of the same captured roots with new options. The options live only
    /// in this presentation's snapshot; they are not persisted.
    func setFolderComparisonOptions(includeHiddenEntries: Bool, compareFileContents: Bool) {
        guard let presentation = folderComparisonPresentation, canChangeFolderComparisonOptions else { return }
        let current = presentation.snapshot
        guard current.includeHiddenEntries != includeHiddenEntries
                || current.compareFileContents != compareFileContents else { return }
        // A cancelled run may still be finishing; its run token keeps it away from the new run.
        folderComparisonTask?.cancel()
        let snapshot = FolderComparisonSnapshot(
            leftTabID: current.leftTabID, leftRoot: current.leftRoot,
            rightTabID: current.rightTabID, rightRoot: current.rightRoot,
            includeHiddenEntries: includeHiddenEntries, compareFileContents: compareFileContents,
            modificationTimeTolerance: current.modificationTimeTolerance
        )
        startFolderComparisonRun(FolderComparisonPresentation(id: presentation.id, snapshot: snapshot, status: .scanning(nil)))
    }

    private func startFolderComparisonRun(_ presentation: FolderComparisonPresentation) {
        folderComparisonPresentation = presentation
        let snapshot = presentation.snapshot
        let runID = presentation.runID
        folderComparisonTask = Task { @MainActor [weak self] in
            await self?.runFolderComparison(snapshot, runID: runID, permissionAttempts: [])
        }
    }

    func beginFolderSelectionCopy(_ selections: [String: FolderCopyDirection]) {
        guard var presentation = folderComparisonPresentation, !presentation.isStale,
              presentation.copyFlow == nil, case .completed = presentation.status, !selections.isEmpty else { return }
        presentation.copySelections = selections
        presentation.copyFlow = .choosingDirection
        folderComparisonPresentation = presentation
        chooseFolderCopyDirection(.leftToRight)
    }

    func beginFolderRowCopy(_ relativePath: String, direction: FolderCopyDirection) {
        guard var presentation = folderComparisonPresentation, !presentation.isStale,
              presentation.copyFlow == nil, case .completed(let result) = presentation.status,
              let plan = try? folderCopyService.makePlan(from: result, direction: direction),
              (try? plan.selecting(relativePath: relativePath)) != nil else { return }
        presentation.copyRelativePath = relativePath
        presentation.copyFlow = .choosingDirection
        folderComparisonPresentation = presentation
        chooseFolderCopyDirection(direction)
    }

    func beginFolderCopy() {
        guard var presentation = folderComparisonPresentation,
              case .completed = presentation.status, !presentation.isStale,
              folderCopyService.canPlan(from: presentation.snapshot) else { return }
        presentation.copyFlow = .choosingDirection
        folderComparisonPresentation = presentation
    }

    func beginFolderUpdate() {
        guard var presentation = folderComparisonPresentation,
              case .completed = presentation.status, !presentation.isStale,
              folderCopyService.canPlan(from: presentation.snapshot) else { return }
        presentation.copyFlow = .choosingUpdateDirection
        presentation.copyIsUpdate = true
        folderComparisonPresentation = presentation
    }

    func beginFolderMirror() {
        guard var presentation = folderComparisonPresentation,
              case .completed = presentation.status, !presentation.isStale,
              folderCopyService.canPlan(from: presentation.snapshot) else { return }
        presentation.copyFlow = .choosingMirrorDirection
        presentation.copyIsMirror = true
        presentation.copyIsUpdate = false
        presentation.copyMirrorConsentGranted = false
        folderComparisonPresentation = presentation
    }

    func chooseFolderCopyDirection(_ direction: FolderCopyDirection) {
        guard var presentation = folderComparisonPresentation,
              presentation.copyFlow == .choosingDirection || presentation.copyFlow == .choosingUpdateDirection ||
                presentation.copyFlow == .choosingMirrorDirection else { return }
        let snapshot = presentation.snapshot
        let isUpdate = presentation.copyIsUpdate
        let isMirror = presentation.copyIsMirror
        presentation.copyFlow = .scanning(direction)
        folderComparisonPresentation = presentation
        folderCopyTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                var plan = try await freshFolderCopyPlan(snapshot: snapshot, direction: direction,
                    selections: presentation.copySelections, attemptedPermissions: [], isUpdate: isUpdate, isMirror: isMirror)
                if let path = presentation.copyRelativePath { plan = try plan.selecting(relativePath: path) }
                guard !Task.isCancelled else { return }
                updateCopyFlow(.preview(plan), presentationID: presentation.id)
            } catch {
                guard !Task.isCancelled else { return }
                updateCopyFlow(.failed(error.localizedDescription), presentationID: presentation.id)
            }
            folderCopyTask = nil
        }
    }

    func confirmFolderCopyPlan() {
        guard let presentation = folderComparisonPresentation,
              let displayedPlan = {
                  switch presentation.copyFlow {
                  case .preview(let plan), .awaitingMirrorConsent(let plan): plan
                  default: nil
                  }
              }() else { return }
        if displayedPlan.isMirror && !presentation.copyMirrorConsentGranted {
            updateCopyFlow(.awaitingMirrorConsent(displayedPlan), presentationID: presentation.id)
            if var current = folderComparisonPresentation, current.id == presentation.id {
                current.copyMirrorConsentGranted = true
                folderComparisonPresentation = current
            }
            return
        }
        let destinations = Set(displayedPlan.files.map { $0.direction == .rightToLeft ? displayedPlan.sourceRoot : displayedPlan.destinationRoot }
            + displayedPlan.directories.map { _ in displayedPlan.destinationRoot })
        for destination in destinations {
            let access = requestComparisonAccess(destination, L10n.string("folderCopy.permissionPurpose", destination.path))
            guard access.isGranted else {
                updateCopyFlow(.failed(access.message ?? L10n.string("folderCopy.permissionDenied")), presentationID: presentation.id)
                return
            }
        }
        updateCopyFlow(.scanning(displayedPlan.direction), presentationID: presentation.id)
        folderCopyTask = Task { @MainActor [weak self] in
            guard let self else { return }
            do {
                var currentPlan = try await freshFolderCopyPlan(
                    snapshot: displayedPlan.comparisonSnapshot,
                    direction: displayedPlan.direction,
                    selections: displayedPlan.selectionDirections,
                    attemptedPermissions: [folderCopyPermissionKey(displayedPlan.destinationRoot)],
                    isUpdate: displayedPlan.isUpdate, isMirror: displayedPlan.isMirror
                )
                guard !Task.isCancelled else { return }
                if let path = presentation.copyRelativePath { currentPlan = try currentPlan.selecting(relativePath: path) }
                guard currentPlan == displayedPlan else {
                    if var current = folderComparisonPresentation, current.id == presentation.id {
                        current.copyMirrorConsentGranted = false
                        current.copyFlow = .preview(currentPlan)
                        folderComparisonPresentation = current
                    }
                    presentError(L10n.string("folderCopy.planChanged"))
                    return
                }
                try folderCopyService.validate(currentPlan)
                let request = QueuedFileOperation(copyBatchPlan: currentPlan)
                folderCopyRequestPresentationIDs[request.id] = presentation.id
                if guardMutationAvailable() {
                    startFileOperation(request)
                    updateCopyFlow(.queued(currentPlan.copiedItemCount), presentationID: presentation.id)
                } else if canEnqueueFileOperation {
                    queuedFileOperations.append(request)
                    updateCopyFlow(.queued(currentPlan.copiedItemCount), presentationID: presentation.id)
                } else {
                    folderCopyRequestPresentationIDs[request.id] = nil
                    updateCopyFlow(.failed(L10n.string("folderCopy.queueUnavailable")), presentationID: presentation.id)
                }
            } catch {
                guard !Task.isCancelled else { return }
                updateCopyFlow(.failed(error.localizedDescription), presentationID: presentation.id)
            }
            folderCopyTask = nil
        }
    }

    func cancelFolderCopyFlow() {
        folderCopyTask?.cancel()
        folderCopyTask = nil
        guard var presentation = folderComparisonPresentation else { return }
        presentation.copyFlow = nil
        presentation.copyRelativePath = nil
        presentation.copySelections = nil
        presentation.copyIsUpdate = false
        presentation.copyIsMirror = false
        presentation.copyMirrorConsentGranted = false
        folderComparisonPresentation = presentation
    }

    private func freshFolderCopyPlan(
        snapshot: FolderComparisonSnapshot,
        direction: FolderCopyDirection,
        selections: [String: FolderCopyDirection]? = nil,
        attemptedPermissions: Set<String>,
        isUpdate: Bool = false,
        isMirror: Bool = false
    ) async throws -> FolderCopyPlan {
        let effectiveSnapshot = isUpdate || isMirror
            ? FolderComparisonSnapshot(leftTabID: snapshot.leftTabID, leftRoot: snapshot.leftRoot,
                rightTabID: snapshot.rightTabID, rightRoot: snapshot.rightRoot,
                includeHiddenEntries: true, compareFileContents: true)
            : snapshot
        do {
            let result = try await folderComparisonService.compare(effectiveSnapshot)
            guard folderCopyService.canPlan(from: effectiveSnapshot) else { throw FolderCopyError.overlappingRoots }
            if isMirror { return try folderCopyService.makeMirrorPlan(from: result, direction: direction) }
            if isUpdate { return try folderCopyService.makeUpdatePlan(from: result, direction: direction) }
            if let selections { return try folderCopyService.makePlan(from: result, selections: selections) }
            return try folderCopyService.makePlan(from: result, direction: direction)
        } catch let error as FolderComparisonError {
            guard case .permissionRequired(let deniedURL) = error,
                  let target = comparisonPermissionTarget(for: deniedURL, snapshot: effectiveSnapshot) else { throw error }
            let key = folderCopyPermissionKey(target.url)
            guard !attemptedPermissions.contains(key) else { throw FolderCopyError.permissionRequired(target.url) }
            let sideName = L10n.string(target.side == .left ? "panel.left" : "panel.right")
            let result = requestComparisonAccess(
                target.url,
                L10n.string("comparison.permissionPurpose", sideName, target.url.path)
            )
            guard result.isGranted else { throw FolderCopyError.permissionRequired(target.url) }
            return try await freshFolderCopyPlan(
                snapshot: effectiveSnapshot,
                direction: direction,
                selections: selections,
                attemptedPermissions: attemptedPermissions.union([key]),
                isUpdate: isUpdate, isMirror: isMirror
            )
        }
    }

    private func folderCopyPermissionKey(_ url: URL) -> String {
        FolderCopyService.canonicalRoot(url)?.path ?? url.standardizedFileURL.path
    }

    func updateCopyFlow(_ state: FolderCopyFlowState, presentationID: UUID) {
        guard var presentation = folderComparisonPresentation, presentation.id == presentationID else { return }
        presentation.copyFlow = state
        folderComparisonPresentation = presentation
    }

    func folderComparisonSheetDidDismiss() {
        folderComparisonTask?.cancel()
        folderCopyTask?.cancel()
    }

    private func runFolderComparison(
        _ snapshot: FolderComparisonSnapshot,
        runID: UUID,
        permissionAttempts: Set<String>
    ) async {
        do {
            let result = try await folderComparisonService.compare(snapshot) { [weak self] progress in
                Task { @MainActor [weak self] in
                    self?.updateFolderComparisonProgress(progress, runID: runID)
                }
            }
            guard !Task.isCancelled else { throw CancellationError() }
            updateFolderComparisonStatus(.completed(result), runID: runID)
            finishFolderComparisonRun(runID)
        } catch let error as FolderComparisonError {
            if case .permissionRequired(let deniedURL) = error,
               let permissionTarget = comparisonPermissionTarget(for: deniedURL, snapshot: snapshot) {
                let attemptKey = permissionTarget.url.standardizedFileURL.path
                guard !permissionAttempts.contains(attemptKey) else {
                    updateFolderComparisonStatus(.failed(error), runID: runID)
                    finishFolderComparisonRun(runID)
                    return
                }
                updateFolderComparisonStatus(
                    .requestingPermission(permissionTarget.side, permissionTarget.url),
                    runID: runID
                )
                await Task.yield()
                guard !Task.isCancelled else {
                    updateFolderComparisonStatus(.cancelled, runID: runID)
                    finishFolderComparisonRun(runID)
                    return
                }
                let sideName = L10n.string(permissionTarget.side == .left ? "panel.left" : "panel.right")
                let purpose = L10n.string(
                    "comparison.permissionPurpose",
                    sideName,
                    permissionTarget.url.path
                )
                let access = requestComparisonAccess(permissionTarget.url, purpose)
                guard access.isGranted else {
                    updateFolderComparisonStatus(
                        .failed(.permissionCancelled(permissionTarget.url)),
                        runID: runID
                    )
                    finishFolderComparisonRun(runID)
                    return
                }
                await runFolderComparison(
                    snapshot,
                    runID: runID,
                    permissionAttempts: permissionAttempts.union([attemptKey])
                )
                return
            }
            if error == .cancelled || Task.isCancelled {
                updateFolderComparisonStatus(.cancelled, runID: runID)
            } else {
                updateFolderComparisonStatus(.failed(error), runID: runID)
            }
        } catch is CancellationError {
            updateFolderComparisonStatus(.cancelled, runID: runID)
        } catch {
            updateFolderComparisonStatus(.failed(.itemReadFailed(snapshot.leftRoot)), runID: runID)
        }
        finishFolderComparisonRun(runID)
    }

    private func comparisonPermissionTarget(
        for deniedURL: URL,
        snapshot: FolderComparisonSnapshot
    ) -> (side: FolderComparisonSide, url: URL)? {
        let deniedPath = deniedURL.standardizedFileURL.path
        for (side, root) in [(FolderComparisonSide.left, snapshot.leftRoot), (.right, snapshot.rightRoot)] {
            let rootPath = root.standardizedFileURL.path
            if deniedPath == rootPath || deniedPath.isPath(below: rootPath) {
                return (side, root)
            }
        }
        return nil
    }

    /// Clears the task only for the current run, so a cancelled run never drops a newer run's task.
    private func finishFolderComparisonRun(_ runID: UUID) {
        guard folderComparisonPresentation == nil || folderComparisonPresentation?.runID == runID else { return }
        folderComparisonTask = nil
    }

    private func updateFolderComparisonProgress(_ progress: FolderComparisonProgress, runID: UUID) {
        guard var presentation = folderComparisonPresentation,
              presentation.runID == runID,
              case .scanning = presentation.status else { return }
        presentation.status = .scanning(progress)
        folderComparisonPresentation = presentation
    }

    private func updateFolderComparisonStatus(
        _ status: FolderComparisonPresentationStatus,
        runID: UUID
    ) {
        guard var presentation = folderComparisonPresentation, presentation.runID == runID else { return }
        presentation.status = status
        folderComparisonPresentation = presentation
    }

    func folderComparisonErrorMessage(_ error: FolderComparisonError) -> String {
        error.localizedMessage
    }
}
