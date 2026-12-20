import Foundation
import CoreFoundation
import AppKit
import Combine
import Darwin
import SwiftUI
import UniformTypeIdentifiers

extension AppModel {
    func toggleTransferPause() {
        guard let control = localTransferControl,
              control.supportsPause,
              !control.isFinishing,
              let current = mutationState,
              !current.isCancelling,
              !current.isFinishing else { return }
        if control.phase == .running { control.pause() } else { control.resume() }
        updateTransferPause()
    }

    private func updateTransferPause() {
        guard let control = localTransferControl,
              control.supportsPause,
              !control.isFinishing,
              var current = mutationState,
              !current.isFinishing else { return }
        current.transferPause = control.phase
        current.progress.bytesPerSecond = nil
        progressRateSmoother.reset()
        // Ignore progress already dispatched before this transition. A fresh sample
        // after Resume starts a new rate window, excluding all time spent paused.
        lastProgressSampleUptime = ProcessInfo.processInfo.systemUptime
        lastProgressPublishUptime = 0
        mutationState = current
    }

    private func markTransferFinishing() {
        guard var current = mutationState else { return }
        current.isFinishing = true
        current.transferPause = nil
        current.progress.bytesPerSecond = nil
        progressRateSmoother.reset()
        mutationState = current
    }

    /// The phase shown by the Transfers strip's Pause/Resume button, or nil when it shows none.
    /// The Transfers menu command is available exactly when this is non-nil.
    var transferPausePhase: LocalTransferControl.Phase? {
        guard let mutationState, !mutationState.isCancelling else { return nil }
        return mutationState.transferPause
    }

    var transferPauseMenuTitleKey: String {
        transferPausePhase == nil || transferPausePhase == .running ? "transfers.menu.pause" : "transfers.menu.resume"
    }

    /// Whether the strip's Cancel button for this target is shown and enabled.
    func canCancelTransfer(_ target: TransferCancelTarget) -> Bool {
        switch target {
        case .mutation:
            guard let mutationState else { return false }
            return !mutationState.isCancelling && !mutationState.isFinishing
        case .permanentDeletePreparation: return isPreparingPermanentDelete
        case .permanentDelete: return permanentDeleteProgress.map { !$0.isCancelling } ?? false
        case .ftpDownload: return isFTPDownloadBusy
        }
    }

    /// The action of the strip's Cancel button for this target.
    func cancelTransfer(_ target: TransferCancelTarget) {
        switch target {
        case .mutation: cancelMutation()
        case .permanentDeletePreparation: cancelPermanentDeletePreparation()
        case .permanentDelete: cancelPermanentDelete()
        case .ftpDownload: cancelFTPDownload()
        }
    }

    /// What the Cancel Operation command stops: the first enabled Cancel button of the strip,
    /// top to bottom. Waiting operations keep their own buttons and are never cancelled by it.
    var currentTransferCancelTarget: TransferCancelTarget? {
        TransferCancelTarget.allCases.first { canCancelTransfer($0) }
    }

    @discardableResult
    func cancelCurrentTransfer() -> Bool {
        guard let target = currentTransferCancelTarget else { return false }
        cancelTransfer(target)
        return true
    }

    func cancelFileOperation() {
        cancelMutation()
    }

    func cancelMutation() {
        guard var mutationState, !mutationState.isCancelling, !mutationState.isFinishing else { return }
        if let control = localTransferControl, !control.cancel() { return }
        mutationState.isCancelling = true
        self.mutationState = mutationState

        if mutationState.progress.kind.isArchive {
            archiveTask?.cancel()
        } else {
            fileOperationTask?.cancel()
        }
    }

    func continueFileOperationQueue() {
        guard !isQuitting, mutationState == nil, isFileOperationQueuePaused,
              !queuedFileOperations.isEmpty else { return }
        isFileOperationQueuePaused = false
        startNextQueuedFileOperation()
    }

    @discardableResult
    func moveQueuedFileOperation(id: UUID, to destinationIndex: Int) -> Bool {
        guard let sourceIndex = queuedFileOperations.firstIndex(where: { $0.id == id }),
              queuedFileOperations.indices.contains(destinationIndex),
              sourceIndex != destinationIndex else { return false }
        let request = queuedFileOperations.remove(at: sourceIndex)
        queuedFileOperations.insert(request, at: destinationIndex)
        return true
    }

    @discardableResult
    func cancelQueuedFileOperation(id: UUID) -> Bool {
        guard let index = queuedFileOperations.firstIndex(where: { $0.id == id }) else { return false }
        let request = queuedFileOperations.remove(at: index)
        releaseQueuedOperationResources(request)
        if queuedFileOperations.isEmpty && isFileOperationQueuePaused {
            isFileOperationQueuePaused = false
        }
        return true
    }

    func discardFileOperationQueue() {
        guard mutationState == nil, isFileOperationQueuePaused else { return }
        for request in queuedFileOperations {
            releaseQueuedOperationResources(request)
        }
        queuedFileOperations.removeAll()
        isFileOperationQueuePaused = false
    }

    private func releaseQueuedOperationResources(_ request: QueuedFileOperation) {
        if let clipboard = request.clipboardRequest, clipboard.operation == .move {
            FileClipboard.releaseReservation(clipboard, invalidate: false)
        }
        if let presentationID = folderCopyRequestPresentationIDs.removeValue(forKey: request.id) {
            updateCopyFlow(.cancelled, presentationID: presentationID)
        }
    }
    /// The engine binds only files and folders to their identity. Like F5/F6 (#166), a batch with a
    /// link then runs without that binding, after this last check of each item, of the target and of
    /// their folders. The engine copies or moves a link itself, never its target.
    static func requiresUnboundTransfer(
        _ sources: [URL],
        identities: [FileObjectIdentity],
        to targetDirectory: URL,
        targetIdentity: FileObjectIdentity
    ) throws -> Bool {
        guard identities.contains(where: { $0.kind == mode_t(S_IFLNK) }) else { return false }
        guard sources.count == identities.count else {
            throw FileManagerError.itemChangedSinceOperation(sources.first ?? targetDirectory)
        }
        for (source, identity) in zip(sources, identities) {
            let changed = FileManagerError.itemChangedSinceOperation(source)
            try FileOperationEngine.requireNoSymlinkPathComponents(source.deletingLastPathComponent(), orThrow: changed)
            try identity.require(at: source, orThrow: changed)
        }
        let targetChanged = FileManagerError.itemChangedSinceOperation(targetDirectory)
        try FileOperationEngine.requireNoSymlinkPathComponents(targetDirectory, orThrow: targetChanged)
        try targetIdentity.require(at: targetDirectory, orThrow: targetChanged)
        return true
    }

    static func captureTransferIdentitiesIfEligible(
        sources: [URL],
        targetDirectory: URL,
        expectedSourceIdentities: [FileObjectIdentity]? = nil,
        expectedTargetIdentity: FileObjectIdentity? = nil
    ) -> (sources: [FileObjectIdentity], target: FileObjectIdentity)? {
        guard !sources.isEmpty,
              FileDropPlanner.hasNoSymlinkComponents(targetDirectory, includingLeaf: true) else { return nil }
        let targetIdentity: FileObjectIdentity
        if let expectedTargetIdentity {
            targetIdentity = expectedTargetIdentity
        } else if let captured = try? FileObjectIdentity.capture(at: targetDirectory) {
            targetIdentity = captured
        } else {
            return nil
        }
        guard targetIdentity.kind == mode_t(S_IFDIR) else { return nil }

        let sourceIdentities: [FileObjectIdentity]
        if let expectedSourceIdentities {
            guard expectedSourceIdentities.count == sources.count else { return nil }
            sourceIdentities = expectedSourceIdentities
        } else {
            var captured: [FileObjectIdentity] = []
            captured.reserveCapacity(sources.count)
            for source in sources {
                guard let identity = try? FileObjectIdentity.capture(at: source) else { return nil }
                captured.append(identity)
            }
            sourceIdentities = captured
        }
        guard zip(sources, sourceIdentities).allSatisfy({ source, identity in
            FileDropPlanner.hasNoSymlinkComponents(source, includingLeaf: true)
                && [mode_t(S_IFREG), mode_t(S_IFDIR)].contains(identity.kind)
        }) else { return nil }
        return (sourceIdentities, targetIdentity)
    }

    func makeFileOperationRequest(
        kind: FileOperationProgress.Kind,
        sources: [URL],
        targetDirectory: URL,
        expectedSourceIdentities: [FileObjectIdentity]? = nil,
        expectedTargetIdentity: FileObjectIdentity? = nil
    ) throws -> QueuedFileOperation {
        guard !sources.isEmpty else { throw FileManagerError.noSelection }
        guard targetDirectory.isFileURL else {
            throw FileManagerError.unsafeDestination(targetDirectory)
        }
        var isDirectory: ObjCBool = false
        guard FileManager.default.fileExists(atPath: targetDirectory.path, isDirectory: &isDirectory),
              isDirectory.boolValue else {
            throw FileManagerError.notDirectory(targetDirectory)
        }
        let identities = Self.captureTransferIdentitiesIfEligible(
            sources: sources,
            targetDirectory: targetDirectory,
            expectedSourceIdentities: expectedSourceIdentities,
            expectedTargetIdentity: expectedTargetIdentity
        )
        return QueuedFileOperation(
            kind: kind,
            sources: sources,
            targetDirectory: targetDirectory,
            expectedSourceIdentities: identities?.sources,
            expectedTargetIdentity: identities?.target
        )
    }

    func startNextQueuedFileOperation() {
        guard guardMutationAvailable(), !isFileOperationQueuePaused,
              !queuedFileOperations.isEmpty else { return }
        let request = queuedFileOperations.removeFirst()
        startFileOperation(request)
    }

    func startFileOperation(
        _ request: QueuedFileOperation,
        admission: FileOperationAdmission = .ordinary
    ) {
        switch admission {
        case .ordinary:
            guard guardMutationAvailable() else { return }
        case .exclusiveRetry(let parentTransferID):
            guard request.retryParentTransferID == parentTransferID,
                  request.kind == .copy,
                  let parent = completedTransfers.first(where: { $0.id == parentTransferID }),
                  canRetryTransfer(parent),
                  let intent = parent.retryIntent,
                  request.localCopyRetryIntent == intent else { return }
            do {
                try intent.validateCurrentSourceAndTarget()
            } catch {
                presentError(error.localizedDescription)
                return
            }
            // MainActor admission and reservation are synchronous: a duplicate retry
            // cannot enter before mutationState and the active request are installed.
            retryingTransferIDs.insert(parentTransferID)
        }
        if request.remoteCopy != nil { startRemoteCopy(request); return }
        activeMutationFootprint = request.mutationFootprint
        activeQueuedFileOperation = request
        let mutationKind: MutationKind = request.kind == .copy ? .copy : .move
        let id = UUID()
        progressRateSmoother.reset()
        lastProgressPublishUptime = 0
        lastProgressSampleUptime = 0
        mutationState = MutationState(
            id: id,
            progress: MutationProgress(
                kind: mutationKind,
                completed: 0,
                total: request.kind == .copy
                    ? nil
                    : (request.copyBatchPlan?.operationCount ?? request.sources.count)
            )
        )

        let supportsPause = fileOperationRunner.supportsLocalTransferPause && request.copyBatchPlan == nil
            && (request.sources + [request.targetDirectory]).allSatisfy {
                (try? $0.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal) == true
            }
        let needsControl = supportsPause || (request.kind == .move && request.copyBatchPlan == nil)
        let control: LocalTransferControl? = needsControl ? LocalTransferControl(
            supportsPause: supportsPause,
            onPaused: { [weak self] in
                Task { @MainActor [weak self] in
                    guard self?.mutationState?.id == id else { return }
                    self?.updateTransferPause()
                }
            },
            onFinishing: { [weak self] in
                Task { @MainActor [weak self] in
                    guard self?.mutationState?.id == id else { return }
                    self?.markTransferFinishing()
                }
            }
        ) : nil
        localTransferControl = control
        mutationState?.transferPause = supportsPause ? control?.phase : nil
        let runner = fileOperationRunner
        let conflictResolver = copyConflictResolver
        fileOperationTask = Task { @MainActor [weak self] in
          await TransferUndoOrigin.$current.withValue(request.id) {
            await LocalTransferControl.$current.withValue(control) {
                let progressHandler: @Sendable (FileOperationProgress) -> Void = { [weak self] progress in
                    guard let model = self else { return }
                    let capturedUptime = ProcessInfo.processInfo.systemUptime
                    Task { @MainActor [weak model] in
                        model?.updateFileOperationProgress(progress, id: id, uptime: capturedUptime)
                    }
                }

                var copyResults: [CopyItemResult] = []
                var mirrorQuarantine: FolderMirrorQuarantine?
                do {
                    if request.retryParentTransferID != nil,
                       let intent = request.localCopyRetryIntent {
                        try intent.validateCurrentSourceAndTarget()
                        copyResults = try await runner.copyAsync(
                            [intent.sourceURL],
                            to: intent.targetDirectory,
                            expectedSourceIdentities: [intent.sourceIdentity],
                            expectedTargetIdentity: intent.targetDirectoryIdentity,
                            destinationName: request.destinationName,
                            progress: progressHandler,
                            resolveConflict: { source, destination in
                                let decision = await conflictResolver(source, destination)
                                guard (try? intent.validateCurrentSourceAndTarget()) != nil else {
                                    return CopyConflictDecision(choice: .cancel)
                                }
                                return decision
                            }
                        )
                    } else if let drop = request.internalDropRequest {
                        let unbound = try Self.requiresUnboundTransfer(
                            drop.sourceURLs, identities: drop.sourceIdentities,
                            to: drop.targetDirectory, targetIdentity: drop.targetIdentity)
                        switch drop.action {
                        case .copy where unbound:
                            copyResults = try await runner.copyAsync(
                                drop.sourceURLs,
                                to: drop.targetDirectory,
                                progress: progressHandler,
                                resolveConflict: { source, destination in
                                    await Self.resolveCopyConflict(source: source, destination: destination)
                                }
                            )
                        case .move where unbound:
                            copyResults = try await runner.moveAsync(
                                drop.sourceURLs,
                                to: drop.targetDirectory,
                                progress: progressHandler,
                                resolveConflict: conflictResolver
                            )
                        case .copy:
                            copyResults = try await runner.copyAsync(
                                drop.sourceURLs,
                                to: drop.targetDirectory,
                                expectedSourceIdentities: drop.sourceIdentities,
                                expectedTargetIdentity: drop.targetIdentity,
                                progress: progressHandler,
                                resolveConflict: { source, destination in
                                    await Self.resolveCopyConflict(source: source, destination: destination)
                                }
                            )
                        case .move:
                            copyResults = try await runner.moveAsync(
                                drop.sourceURLs,
                                to: drop.targetDirectory,
                                expectedSourceIdentities: drop.sourceIdentities,
                                expectedTargetIdentity: drop.targetIdentity,
                                progress: progressHandler,
                                resolveConflict: conflictResolver
                            )
                        }
                    } else if let external = request.externalDropRequest {
                        copyResults = try await runner.copyAsync(
                            external.sourceURLs,
                            to: external.targetDirectory,
                            expectedSourceIdentities: external.sourceIdentities,
                            expectedTargetIdentity: external.targetIdentity,
                            progress: progressHandler,
                            resolveConflict: { source, destination in
                                await Self.resolveCopyConflict(source: source, destination: destination)
                            }
                        )
                    } else if let clipboard = request.clipboardRequest {
                        let unbound = try Self.requiresUnboundTransfer(
                            clipboard.sourceURLs, identities: clipboard.sourceIdentities,
                            to: clipboard.targetDirectory, targetIdentity: clipboard.targetIdentity)
                        switch clipboard.operation {
                        case .copy where unbound:
                            copyResults = try await runner.copyAsync(
                                clipboard.sourceURLs,
                                to: clipboard.targetDirectory,
                                progress: progressHandler,
                                resolveConflict: { source, destination in
                                    await conflictResolver(source, destination)
                                }
                            )
                        case .move where unbound:
                            copyResults = try await runner.moveAsync(
                                clipboard.sourceURLs,
                                to: clipboard.targetDirectory,
                                progress: progressHandler,
                                resolveConflict: conflictResolver
                            )
                        case .copy:
                            copyResults = try await runner.copyAsync(
                                clipboard.sourceURLs,
                                to: clipboard.targetDirectory,
                                expectedSourceIdentities: clipboard.sourceIdentities,
                                expectedTargetIdentity: clipboard.targetIdentity,
                                progress: progressHandler,
                                resolveConflict: { source, destination in
                                    await conflictResolver(source, destination)
                                }
                            )
                        case .move:
                            copyResults = try await runner.moveAsync(
                                clipboard.sourceURLs,
                                to: clipboard.targetDirectory,
                                expectedSourceIdentities: clipboard.sourceIdentities,
                                expectedTargetIdentity: clipboard.targetIdentity,
                                progress: progressHandler,
                                resolveConflict: conflictResolver
                            )
                        }
                    } else {
                        switch request.kind {
                        case .copy:
                            if let plan = request.copyBatchPlan, plan.isMirror {
                                mirrorQuarantine = try await runner.mirrorAsync(plan, progress: progressHandler)
                            } else if let plan = request.copyBatchPlan {
                                try await runner.copyBatchAsync(plan, progress: progressHandler, resolveConflict: { source, destination in
                                    await Self.resolveCopyConflict(source: source, destination: destination)
                                })
                            } else {
                                if request.isCopyAs {
                                    _ = try CopyAsPlan(sources: request.sources, targetDirectory: request.targetDirectory,
                                                       destinationName: request.destinationName)
                                }
                                let effectiveResolver: CopyConflictResolver = request.keepBothOnConflict
                                    ? { @Sendable _, _ in CopyConflictDecision(choice: .keepBoth) }
                                    : conflictResolver
                                if let expectedSourceIdentities = request.expectedSourceIdentities,
                                   let expectedTargetIdentity = request.expectedTargetIdentity {
                                    copyResults = try await runner.copyAsync(
                                        request.sources,
                                        to: request.targetDirectory,
                                        expectedSourceIdentities: expectedSourceIdentities,
                                        expectedTargetIdentity: expectedTargetIdentity,
                                        destinationName: request.destinationName,
                                        progress: progressHandler,
                                        resolveConflict: effectiveResolver
                                    )
                                } else {
                                    copyResults = try await runner.copyAsync(
                                        request.sources,
                                        to: request.targetDirectory,
                                        destinationName: request.destinationName,
                                        progress: progressHandler,
                                        resolveConflict: effectiveResolver
                                    )
                                }
                            }
                        case .move:
                            if let expectedSourceIdentities = request.expectedSourceIdentities,
                               let expectedTargetIdentity = request.expectedTargetIdentity {
                                copyResults = try await runner.moveAsync(
                                    request.sources,
                                    to: request.targetDirectory,
                                    expectedSourceIdentities: expectedSourceIdentities,
                                    expectedTargetIdentity: expectedTargetIdentity,
                                    progress: progressHandler,
                                    resolveConflict: conflictResolver
                                )
                            } else {
                                copyResults = try await runner.moveAsync(
                                    request.sources,
                                    to: request.targetDirectory,
                                    progress: progressHandler,
                                    resolveConflict: conflictResolver
                                )
                            }
                        }
                    }
                } catch {
                    var reportedError = error
                    if request.retryParentTransferID != nil,
                       let intent = request.localCopyRetryIntent,
                       let failure = error as? LocalCopyExecutionFailure,
                       failure.wasCancellation {
                        do { try intent.validateCurrentSourceAndTarget() }
                        catch {
                            reportedError = failure.disposition == .clean
                                ? error
                                : failure.addingValidationReason(error.localizedDescription)
                        }
                    }
                    self?.completeMutation(id: id, error: reportedError)
                    return
                }
                self?.completeMutation(id: id, copyResults: copyResults, mirrorQuarantine: mirrorQuarantine)
            }
          }
        }
    }

    struct ConflictItemPresentation {
        let path: String
        let type: String
        let size: Int64?
        let date: Date?
    }

    /// One side of a conflict as the dialog shows it: a heading, the full path and a line with the
    /// type, size and modification time.
    struct ConflictComparisonSection: Equatable {
        let label: String
        let path: String
        let details: String
    }

    static func conflictLocalPath(_ url: URL) -> String {
        url.deletingLastPathComponent().resolvingSymlinksInPath().appendingPathComponent(url.lastPathComponent).path
    }

    static func conflictComparison(_ source: ConflictItemPresentation, _ destination: ConflictItemPresentation) -> [ConflictComparisonSection] {
        func describe(_ item: ConflictItemPresentation, other: ConflictItemPresentation, label: String) -> ConflictComparisonSection {
            let size = item.size.map { FileEntry.formattedSize($0) } ?? L10n.string("copy.conflict.sizeUnknown")
            let sizeMarker = item.size != nil && other.size != nil && item.size != other.size ? " (\(L10n.string("copy.conflict.different")))" : ""
            let date = item.date.map { DateFormatter.localizedString(from: $0, dateStyle: .medium, timeStyle: .medium) } ?? "—"
            let dateMarker = item.date != nil && other.date != nil && item.date! > other.date! ? " (\(L10n.string("copy.conflict.newer")))" : ""
            return ConflictComparisonSection(label: label, path: item.path,
                                             details: "\(item.type) · \(size)\(sizeMarker) · \(date)\(dateMarker)")
        }
        return [describe(source, other: destination, label: L10n.string("copy.conflict.source")),
                describe(destination, other: source, label: L10n.string("copy.conflict.destination"))]
    }

    /// Explains Replace for the existing item. Only a folder gets the warning about its contents.
    /// Without Undo (F6 from a server), the replaced item is restored from the Trash instead.
    static func conflictMessage(destinationIsDirectory: Bool, undoAvailable: Bool) -> String {
        let replacement = L10n.string(destinationIsDirectory ? "copy.conflict.message.folder" : "copy.conflict.message.file")
        let recovery = undoAvailable
            ? L10n.string("copy.conflict.message.undo", L10n.string("action.undo.empty"))
            : L10n.string("copy.conflict.message.trash")
        return replacement + " " + recovery
    }

    /// Splits a path into the units the conflict dialog may hide: folder and file names, with the
    /// root slash or a `scheme://host` glued to the first name. Joining them with "/" restores it.
    static func conflictPathUnits(_ path: String) -> [String] {
        var units: [String] = []
        var carry = ""
        for piece in path.split(separator: "/", omittingEmptySubsequences: false) {
            if piece.isEmpty || (units.isEmpty && piece.hasSuffix(":")) {
                carry += piece + "/"
            } else {
                units.append(carry + piece)
                carry = ""
            }
        }
        if !carry.isEmpty { units.append(String(carry.dropLast())) }
        return units
    }

    /// Shortens both conflict paths together so that, whenever they differ, the first differing
    /// unit and the last one (the item's name) stay visible and the two results differ. Paths that
    /// both fit are returned unchanged. The common beginning is hidden first, keeping as much of
    /// its end as fits; then the units between the differing one and the name, keeping those
    /// nearest the name. If not even that fits, the most compact form is returned and the label's
    /// own middle truncation is the last resort.
    static func conflictDisplayPaths(_ source: String, _ destination: String,
                                     fits: (String) -> Bool) -> (String, String) {
        guard source != destination, !(fits(source) && fits(destination)) else { return (source, destination) }
        let sides = [conflictPathUnits(source), conflictPathUnits(destination)]
        guard sides.allSatisfy({ !$0.isEmpty }) else { return (source, destination) }
        let common = zip(sides[0], sides[1]).prefix { $0 == $1 }.count
        let ellipsis = "\u{2026}"

        /// `context`: common units kept before the differing one; `inner`: units kept before the
        /// name, or nil to keep every unit between the differing one and the name.
        func render(_ units: [String], context: Int, inner: Int?) -> String {
            let differing = min(common, units.count - 1)
            let kept = min(context, differing)
            var parts = kept < differing ? [ellipsis] : []
            parts += units[(differing - kept)...differing]
            let between = units.count - 1 - (differing + 1)
            if between > 0 {
                if let inner, inner < between {
                    parts.append(ellipsis)
                    if inner > 0 { parts += units[(units.count - 1 - inner)..<(units.count - 1)] }
                } else {
                    parts += units[(differing + 1)..<(units.count - 1)]
                }
            }
            if differing < units.count - 1 { parts.append(units[units.count - 1]) }
            return parts.joined(separator: "/")
        }
        func accepted(context: Int, inner: Int?) -> (String, String)? {
            let pair = (render(sides[0], context: context, inner: inner), render(sides[1], context: context, inner: inner))
            return pair.0 != pair.1 && fits(pair.0) && fits(pair.1) ? pair : nil
        }
        for context in stride(from: common - 1, through: 0, by: -1) {
            if let pair = accepted(context: context, inner: nil) { return pair }
        }
        let longestBetween = sides.map { max($0.count - 2 - min(common, $0.count - 1), 0) }.max() ?? 0
        for inner in stride(from: longestBetween - 1, through: 0, by: -1) {
            if let pair = accepted(context: 0, inner: inner) { return pair }
        }
        let compact = (render(sides[0], context: 0, inner: 0), render(sides[1], context: 0, inner: 0))
        return compact.0 != compact.1 ? compact : (source, destination)
    }

    /// The comparison below the message. Every heading and details line is always fully visible:
    /// a path stays on one line, shortened together with the other path so that the first
    /// differing folder stays visible (#252), with the full path in its tooltip, accessibility
    /// value and selectable text. Its height does not depend on the path lengths.
    static func conflictAccessoryView(_ sections: [ConflictComparisonSection], width: CGFloat = 440) -> NSView {
        let fontSize = NSFont.smallSystemFontSize
        let stack = NSStackView()
        stack.orientation = .vertical
        stack.alignment = .leading
        stack.spacing = 2
        stack.translatesAutoresizingMaskIntoConstraints = false
        for (index, section) in sections.enumerated() {
            let heading = NSTextField(labelWithString: section.label)
            heading.font = .boldSystemFont(ofSize: fontSize)
            let path = ConflictPathField(labelWithString: section.path)
            if sections.count == 2, let cell = path.cell as? ConflictPathCell {
                cell.comparedPaths = (sections[0].path, sections[1].path)
                cell.isSource = index == 0
            }
            path.font = .systemFont(ofSize: fontSize)
            path.lineBreakMode = .byTruncatingMiddle
            path.usesSingleLineMode = true
            path.isSelectable = true
            path.toolTip = section.path
            path.setAccessibilityValue(section.path)
            path.setContentCompressionResistancePriority(.defaultLow, for: .horizontal)
            let details = NSTextField(wrappingLabelWithString: section.details)
            details.font = .systemFont(ofSize: fontSize)
            details.isSelectable = false
            details.preferredMaxLayoutWidth = width
            for view in [heading, path, details] {
                stack.addArrangedSubview(view)
                view.widthAnchor.constraint(equalTo: stack.widthAnchor).isActive = true
            }
            if index < sections.count - 1 { stack.setCustomSpacing(10, after: details) }
        }
        let container = NSView(frame: NSRect(x: 0, y: 0, width: width, height: 0))
        container.addSubview(stack)
        NSLayoutConstraint.activate([
            stack.leadingAnchor.constraint(equalTo: container.leadingAnchor),
            stack.trailingAnchor.constraint(equalTo: container.trailingAnchor),
            stack.topAnchor.constraint(equalTo: container.topAnchor),
            stack.bottomAnchor.constraint(equalTo: container.bottomAnchor),
            stack.widthAnchor.constraint(equalToConstant: width),
        ])
        container.setFrameSize(NSSize(width: width, height: ceil(stack.fittingSize.height)))
        container.layoutSubtreeIfNeeded()
        return container
    }

    private static func copyConflictItem(_ url: URL) -> (item: ConflictItemPresentation, isDirectory: Bool) {
        let attributes = try? FileManager.default.attributesOfItem(atPath: url.path)
        let fileType = attributes?[.type] as? FileAttributeType
        let key: String
        switch fileType {
        case .typeDirectory: key = "copy.conflict.folder"
        case .typeRegular: key = "copy.conflict.file"
        case .typeSymbolicLink: key = "copy.conflict.link"
        default: key = "copy.conflict.unknown"
        }
        return (ConflictItemPresentation(path: conflictLocalPath(url), type: L10n.string(key),
            size: fileType == .typeDirectory ? nil : (attributes?[.size] as? NSNumber)?.int64Value,
            date: attributes?[.modificationDate] as? Date), fileType == .typeDirectory)
    }

    static func resolveCopyConflict(source: URL, destination: URL) -> CopyConflictDecision {
        let existing = copyConflictItem(destination)
        return resolveCopyConflict(source: source, destination: destination,
                                   comparison: conflictComparison(copyConflictItem(source).item, existing.item),
                                   message: conflictMessage(destinationIsDirectory: existing.isDirectory, undoAvailable: true))
    }

    static func resolveCopyConflict(source: URL, destination: URL, comparison: [ConflictComparisonSection],
                                    message: String, allowsReplacement: Bool = true) -> CopyConflictDecision {
        let alert = NSAlert()
        alert.messageText = L10n.string("copy.conflict.title", destination.lastPathComponent)
        alert.informativeText = message
        alert.accessoryView = conflictAccessoryView(comparison)
        for key in ["copy.conflict.skip", "copy.conflict.keepBoth", "copy.conflict.replace", "dialog.cancel"] {
            alert.addButton(withTitle: L10n.string(key))
        }
        alert.buttons[2].hasDestructiveAction = true
        alert.buttons[2].isEnabled = allowsReplacement
        alert.showsSuppressionButton = true
        alert.suppressionButton?.title = L10n.string("copy.conflict.applyAll")
        let response = Self.presentPrompt(alert)
        let choices: [CopyConflictChoice] = [.skip, .keepBoth, .replace, .cancel]
        let index = response.rawValue - NSApplication.ModalResponse.alertFirstButtonReturn.rawValue
        return CopyConflictDecision(choice: choices.indices.contains(index) ? choices[index] : .cancel,
                                    applyToRemaining: alert.suppressionButton?.state == .on)
    }
    func updateFileOperationProgress(_ progress: FileOperationProgress, id: UUID, uptime: TimeInterval) {
        guard var current = mutationState, current.id == id else { return }
        let kind: MutationKind = progress.kind == .copy ? .copy : .move
        guard current.progress.kind == kind else { return }
        let now = uptime
        guard current.transferPause == nil || current.transferPause == .running else { return }
        let isFinal = progress.total > 0 && progress.completed >= progress.total
        guard isFinal ? now >= lastProgressSampleUptime : now > lastProgressSampleUptime else { return }
        lastProgressSampleUptime = now
        var rate: Double?
        if let bytes = progress.completedBytes, progress.totalBytes != nil {
            rate = progressRateSmoother.update(bytes: bytes, uptime: now)
        } else {
            progressRateSmoother.reset()
        }
        guard lastProgressPublishUptime == 0 || now - lastProgressPublishUptime >= 0.25
                || isFinal || progress.completed >= progress.total else { return }
        lastProgressPublishUptime = now
        current.progress = MutationProgress(
            kind: kind,
            completed: progress.completed,
            total: progress.total,
            completedBytes: progress.completedBytes,
            totalBytes: progress.totalBytes,
            bytesPerSecond: rate
        )
        mutationState = current
    }
    /// The last Test Archive result, which the collapsed Transfers bar shows until another
    /// operation starts or finishes, or the row goes (#243).
    var collapsedTransferResult: CompletedTransfer? {
        guard transferActivityCount == 0, !isFileOperationQueuePaused,
              let last = completedTransfers.last, last.kind == .archiveTest else { return nil }
        return last
    }

    func removeCompletedTransfer(_ id: UUID) {
        completedTransfers.removeAll { $0.id == id }
        transferExpiryTasks.removeValue(forKey: id)?.cancel()
    }

    func canRetryTransfer(_ transfer: CompletedTransfer) -> Bool {
        transfer.outcome == .failed
            && transfer.failureDisposition == .clean
            && transfer.retryIntent != nil
            && !retryingTransferIDs.contains(transfer.id)
            && mutationState == nil
            && !isFTPMutationBusy
            && (queuedFileOperations.isEmpty || isFileOperationQueuePaused)
            && !hasBlockingModalPresentation
            && NSApp?.modalWindow == nil
    }

    func retryFailedTransfer(_ transferID: UUID) {
        guard let transfer = completedTransfers.first(where: { $0.id == transferID }),
              let intent = transfer.retryIntent else { return }
        let request = QueuedFileOperation(retrying: intent, parentTransferID: transfer.id)
        startFileOperation(request, admission: .exclusiveRetry(parentTransferID: transfer.id))
    }

    func expireCompletedTransfers(now: Date = Date()) {
        for transfer in completedTransfers where !transfer.retainUntilDismissed && now.timeIntervalSince(transfer.completedAt) >= 180 {
            removeCompletedTransfer(transfer.id)
        }
    }

    func recordCompletedTransfer(title: String, detail: String, succeeded: Bool) {
        recordCompletedTransfer(title: title, detail: detail,
                                outcome: succeeded ? .completed : .failed)
    }

    func recordCompletedTransfer(
        title: String,
        detail: String,
        outcome: CompletedTransferOutcome,
        retryIntent: LocalCopyRetryIntent? = nil,
        retryParentTransferID: UUID? = nil,
        failureDisposition: LocalCopyFailureDisposition? = nil,
        retainUntilDismissed: Bool = false,
        copyResults: [CopyItemResult] = [],
        isMove: Bool = false,
        originTransferID: UUID? = nil,
        compactDetail: String? = nil,
        mirrorQuarantine: FolderMirrorQuarantine? = nil,
        kind: MutationKind? = nil
    ) {
        let row = CompletedTransfer(id: UUID(), title: title, detail: detail, outcome: outcome,
                                    completedAt: Date(), retryIntent: retryIntent,
                                    retryParentTransferID: retryParentTransferID,
                                    failureDisposition: failureDisposition, retainUntilDismissed: retainUntilDismissed,
                                    copyResults: copyResults, isMove: isMove, originTransferID: originTransferID,
                                    compactDetail: compactDetail, mirrorQuarantine: mirrorQuarantine, kind: kind)
        completedTransfers.append(row)
        guard !retainUntilDismissed else { return }
        transferExpiryTasks[row.id] = Task { @MainActor [weak self] in
            do { try await Task.sleep(nanoseconds: 180_000_000_000) } catch { return }
            self?.removeCompletedTransfer(row.id)
        }
    }

    /// `shortPaths` is the short form of `paths` (names instead of full paths) for an operation
    /// without a queued request, such as an archive operation.
    func completeMutation(id: UUID, error: Error? = nil, copyResults: [CopyItemResult] = [], paths operationPaths: String? = nil,
                          shortPaths operationShortPaths: String? = nil, mirrorQuarantine: FolderMirrorQuarantine? = nil) {
        guard let current = mutationState, current.id == id else { return }

        // Every local operation here (copy, move, Trash, archive create and extract) throws when it
        // stops early or rolls back. One that returned without an error has finished every item,
        // even if Cancel came late, so the result decides and not the button.
        let outcome: CompletedTransferOutcome = error == nil
            ? .completed
            : CompletedTransferOutcome.resolve(error: error, isCancelling: current.isCancelling)
        let failed = outcome != .completed
        let paths = activeQueuedFileOperation.map { request in
            if let plan = request.copyBatchPlan, plan.isUpdate {
                return plan.sourceRoot.path + " → " + plan.destinationRoot.path
            }
            return request.sources.map(\.path).joined(separator: ", ") + " → " + request.targetDirectory.path
        } ?? operationPaths ?? ""
        // The same items by name, which every row shows whatever its outcome (#243).
        let shortPaths = activeQueuedFileOperation.map { request in
            if let plan = request.copyBatchPlan, plan.isUpdate {
                return plan.sourceRoot.lastPathComponent + " → " + plan.destinationRoot.lastPathComponent
            }
            return request.sources.map(\.lastPathComponent).joined(separator: ", ") + " → " + request.targetDirectory.lastPathComponent
        } ?? operationShortPaths ?? ""
        let request = activeQueuedFileOperation
        if let clipboard = request?.clipboardRequest, clipboard.operation == .move {
            if outcome == .completed {
                FileClipboard.completeReservation(clipboard, results: copyResults)
            } else {
                FileClipboard.releaseReservation(clipboard, invalidate: true)
            }
        }
        let copyFailure = error as? LocalCopyExecutionFailure
        let retryIntent = outcome == .failed && copyFailure?.disposition == .clean
            ? request?.localCopyRetryIntent : nil
        let committedResults = outcome == .completed ? copyResults : []
        let localRequest = outcome == .completed && request?.remoteCopy == nil ? request : nil
        let changesFiles = current.progress.kind != .archiveTest
        let compactDetail: String?
        if localRequest != nil, !committedResults.isEmpty {
            compactDetail = committedResults.map { "\($0.outcome.title): \($0.destination.lastPathComponent) → \($0.destination.deletingLastPathComponent().lastPathComponent)" }.joined(separator: "\n")
        } else if request?.remoteCopy == nil, !shortPaths.isEmpty {
            compactDetail = outcome.compactDetail(error: error, shortPaths: shortPaths, changesFiles: changesFiles)
        } else {
            compactDetail = nil
        }
        recordCompletedTransfer(title: current.progress.kind.title,
            detail: committedResults.isEmpty
                ? outcome.detail(error: error, paths: paths, changesFiles: changesFiles)
                : committedResults.map(\.detail).joined(separator: "\n"), outcome: outcome,
            retryIntent: retryIntent,
            retryParentTransferID: request?.retryParentTransferID,
            failureDisposition: copyFailure?.disposition, retainUntilDismissed: mirrorQuarantine != nil,
            copyResults: committedResults, isMove: request?.kind == .move,
            originTransferID: localRequest?.id, compactDetail: compactDetail, mirrorQuarantine: mirrorQuarantine,
            kind: current.progress.kind)
        if let parentID = request?.retryParentTransferID { retryingTransferIDs.remove(parentID) }
        if let request = activeQueuedFileOperation,
           let presentationID = folderCopyRequestPresentationIDs.removeValue(forKey: request.id) {
            let state: FolderCopyFlowState
            if failed {
                state = outcome == .cancelled
                    ? .cancelled
                    : .failed(error?.localizedDescription ?? L10n.string("folderCopy.cancelled"))
            } else {
                state = .completed(request.copyBatchPlan?.copiedItemCount ?? 0, request.copyBatchPlan?.skippedCount ?? 0)
            }
            updateCopyFlow(state, presentationID: presentationID)
            if !failed, var presentation = folderComparisonPresentation, presentation.id == presentationID {
                presentation.isStale = true
                folderComparisonPresentation = presentation
            }
        }
        if let error {
            recordQuitFailure(error)
            if !isExpectedCancellation(error) { presentError(error.localizedDescription) }
        }
        if !current.progress.kind.isArchive, failed, !queuedFileOperations.isEmpty {
            isFileOperationQueuePaused = true
        }
        refresh()
        mutationState = nil
        localTransferControl = nil
        activeMutationFootprint = nil
        if current.progress.kind.isArchive {
            archiveTask = nil
        } else {
            fileOperationTask = nil
            activeQueuedFileOperation = nil
            if !failed, !isFileOperationQueuePaused {
                startNextQueuedFileOperation()
            }
        }
    }

    private func isExpectedCancellation(_ error: Error) -> Bool {
        CompletedTransferOutcome.resolve(error: error, isCancelling: false) == .cancelled
    }
}

/// The Cancel buttons of the Transfers strip, in the order the strip shows them.
enum TransferCancelTarget: CaseIterable, Equatable {
    case mutation, permanentDeletePreparation, permanentDelete, ftpDownload
}

/// The path label of the conflict dialog. Its text, tooltip and accessibility value stay the full
/// path; only its cell draws a shorter form (#252).
final class ConflictPathField: NSTextField {
    override class var cellClass: AnyClass? {
        get { ConflictPathCell.self }
        set {}
    }
}

/// Draws a conflict path shortened together with the other side's path at the width the label
/// actually has, measured with the same cell drawing, so the first differing folder stays visible.
final class ConflictPathCell: NSTextFieldCell {
    var comparedPaths: (source: String, destination: String)?
    var isSource = true
    private let drawingCell = NSTextFieldCell(textCell: "")

    private func configuredDrawingCell() -> NSTextFieldCell {
        drawingCell.font = font
        drawingCell.textColor = textColor
        drawingCell.alignment = alignment
        drawingCell.lineBreakMode = lineBreakMode
        drawingCell.usesSingleLineMode = usesSingleLineMode
        drawingCell.isBezeled = false
        drawingCell.isBordered = false
        drawingCell.drawsBackground = false
        drawingCell.backgroundStyle = backgroundStyle
        drawingCell.isEnabled = isEnabled
        return drawingCell
    }

    /// The text drawn in a frame of the given width.
    func displayPath(forWidth width: CGFloat) -> String {
        guard let comparedPaths else { return stringValue }
        let cell = configuredDrawingCell()
        let shortened = AppModel.conflictDisplayPaths(comparedPaths.source, comparedPaths.destination) { text in
            cell.stringValue = text
            return cell.cellSize.width <= width
        }
        return isSource ? shortened.0 : shortened.1
    }

    override func drawInterior(withFrame cellFrame: NSRect, in controlView: NSView) {
        // While the path is selected, the field editor shows the full path; draw nothing beneath it.
        guard comparedPaths != nil, (controlView as? NSControl)?.currentEditor() == nil else {
            return super.drawInterior(withFrame: cellFrame, in: controlView)
        }
        let text = displayPath(forWidth: cellFrame.width)
        let cell = configuredDrawingCell()
        cell.stringValue = text
        cell.drawInterior(withFrame: cellFrame, in: controlView)
    }
}
