import Foundation
import CoreFoundation
import AppKit
import Combine
import Darwin
import SwiftUI
import UniformTypeIdentifiers

struct TrashConfirmationSummary: Equatable {
    static let maximumSampleCount = 5
    static let maximumNameLength = 80
    let itemCount: Int
    let sourcePanel: PanelID
    let sourceDirectory: URL
    let sampleNames: [String]
    let omittedCount: Int

    init(sources: [URL], panel: PanelID, directory: URL) {
        itemCount = sources.count
        sourcePanel = panel
        sourceDirectory = directory
        sampleNames = sources.prefix(Self.maximumSampleCount).map { source in
            let prefix = String(source.lastPathComponent.prefix(Self.maximumNameLength))
                .replacingOccurrences(of: "\n", with: "↵")
                .replacingOccurrences(of: "\r", with: "↵")
                .replacingOccurrences(of: "\t", with: "⇥")
            return source.lastPathComponent.count > Self.maximumNameLength ? prefix + "…" : prefix
        }
        omittedCount = max(0, sources.count - sampleNames.count)
    }

    var message: String { message(countKey: "trash.confirm.count") }

    var permanentDeleteMessage: String { message(countKey: "delete.permanent.count") }

    /// What is affected comes first: the item's name, or the count and sample names. Then the
    /// panel and folder, and the folder's full path on the last line (#245).
    private func message(countKey: String) -> String {
        var lines: [String]
        if itemCount == 1, let name = sampleNames.first {
            lines = [name]
        } else {
            lines = [L10n.string(countKey, itemCount)]
            if !sampleNames.isEmpty { lines.append(sampleNames.joined(separator: "\n")) }
            if omittedCount > 0 { lines.append(L10n.string("trash.confirm.omitted", omittedCount)) }
        }
        let folder = sourceDirectory.lastPathComponent.isEmpty ? sourceDirectory.path : sourceDirectory.lastPathComponent
        lines.append(L10n.string("trash.confirm.source", sourcePanel.title, folder) + "\n" + sourceDirectory.path)
        return lines.joined(separator: "\n\n")
    }
}

struct PendingLocalTrash: Equatable {
    let panelID: PanelID
    let tabID: UUID
    let sources: [URL]
    let summary: TrashConfirmationSummary
}

struct PendingPermanentDelete {
    let token: UUID
    let panelID: PanelID
    let tabID: UUID
    let root: URL
    let remoteRoot: URL?
    let sources: [URL]
    let rootIdentity: FileObjectIdentity
    let targets: [ConfirmedDeletionTarget]
    let summary: TrashConfirmationSummary
}
/// Top-level items of a running permanent deletion.
struct PermanentDeleteProgress: Equatable {
    let total: Int
    var completed: Int
    var isCancelling = false
}

struct NewFileTarget: Equatable, Sendable {
    let panelID: PanelID
    let tabID: UUID
    /// The folder as the panel shows it, possibly through a link.
    let directory: URL
    /// #213: the real folder that `directory` led to when the sheet opened, resolved once (#186).
    /// The file is created only there.
    let folder: RealFolder

    init?(panelID: PanelID, tabID: UUID, directory: URL) {
        guard directory.isFileURL,
              let folder = try? RealFolder.capture(at: directory.standardizedFileURL) else { return nil }
        self.panelID = panelID
        self.tabID = tabID
        self.directory = directory.standardizedFileURL
        self.folder = folder
    }

    /// The panel's path still leads to the same real folder.
    var stillLeadsToFolder: Bool { (try? RealFolder.capture(at: directory)) == folder }
    /// Where to create: the real folder, in the system's own `/var` and `/tmp` spelling as before.
    var creationFolder: URL { folder.url.standardizedFileURL }
}
/// #208: what Make Symbolic Link in Other Panel captured when its sheet opened.
struct SymbolicLinkTarget: Equatable, Sendable {
    /// The item the link points to, by its absolute path in the source panel's folder.
    let source: URL
    let destinationPanelID: PanelID
    let destinationTabID: UUID
    /// The other panel's folder as it shows it, possibly through a link.
    let directory: URL
    /// #213: the real folder that `directory` led to when the sheet opened, resolved once (#186).
    /// The link is created only there.
    let folder: RealFolder

    var defaultName: String { source.lastPathComponent }

    init?(source: URL, destinationPanelID: PanelID, destinationTabID: UUID, directory: URL) {
        guard source.isFileURL, directory.isFileURL,
              let folder = try? RealFolder.capture(at: directory.standardizedFileURL) else { return nil }
        self.source = source.standardizedFileURL
        self.destinationPanelID = destinationPanelID
        self.destinationTabID = destinationTabID
        self.directory = directory.standardizedFileURL
        self.folder = folder
    }

    /// The panel's path still leads to the same real folder.
    var stillLeadsToFolder: Bool { (try? RealFolder.capture(at: directory)) == folder }
    /// Where to create: the real folder, in the system's own `/var` and `/tmp` spelling as before.
    var creationFolder: URL { folder.url.standardizedFileURL }
}

struct FileOperationState: Equatable, Sendable {
    var progress: FileOperationProgress
    var isCancelling = false
}

struct QueuedFileOperation: Identifiable, Equatable, Sendable {
    let id: UUID
    let kind: FileOperationProgress.Kind
    let sources: [URL]
    let targetDirectory: URL
    let copyBatchPlan: FolderCopyPlan?
    let destinationName: String?
    let isCopyAs: Bool
    let keepBothOnConflict: Bool
    let expectedSourceIdentities: [FileObjectIdentity]?
    let expectedTargetIdentity: FileObjectIdentity?
    let internalDropRequest: InternalFileDropRequest?
    let externalDropRequest: ExternalFileDropRequest?
    let clipboardRequest: ClipboardFileOperationRequest?
    let localCopyRetryIntent: LocalCopyRetryIntent?
    let retryParentTransferID: UUID?
    var remoteCopy: RemoteCopyRequest? = nil

    init(
        id: UUID = UUID(),
        kind: FileOperationProgress.Kind,
        sources: [URL],
        targetDirectory: URL,
        destinationName: String? = nil,
        isCopyAs: Bool = false,
        keepBothOnConflict: Bool = false,
        expectedSourceIdentities: [FileObjectIdentity]? = nil,
        expectedTargetIdentity: FileObjectIdentity? = nil,
        localCopyRetryIntent: LocalCopyRetryIntent? = nil,
        retryParentTransferID: UUID? = nil,
        remoteCopy: RemoteCopyRequest? = nil
    ) {
        self.id = id
        self.remoteCopy = remoteCopy
        self.kind = kind
        self.sources = sources.map(\.standardizedFileURL)
        self.targetDirectory = targetDirectory.standardizedFileURL
        self.copyBatchPlan = nil
        self.destinationName = destinationName
        self.isCopyAs = isCopyAs
        self.keepBothOnConflict = keepBothOnConflict
        self.expectedSourceIdentities = expectedSourceIdentities
        self.expectedTargetIdentity = expectedTargetIdentity
        self.internalDropRequest = nil
        self.externalDropRequest = nil
        self.clipboardRequest = nil
        self.localCopyRetryIntent = localCopyRetryIntent ?? (kind == .copy && remoteCopy == nil
            ? LocalCopyRetryIntent.capture(sources: self.sources, targetDirectory: self.targetDirectory,
                                           destinationName: destinationName, wasCopyAs: isCopyAs)
            : nil)
        self.retryParentTransferID = retryParentTransferID
    }

    var mutationFootprint: FileMutationFootprint {
        if let remoteCopy { return FileMutationFootprint(remoteCopy.uploading ? remoteCopy.paths : [remoteCopy.target]) }
        if let plan = copyBatchPlan { return FileMutationFootprint([plan.sourceRoot, plan.destinationRoot]) }
        return FileMutationFootprint(sources + [targetDirectory])
    }

    init(id: UUID = UUID(), internalDropRequest: InternalFileDropRequest) {
        self.id = id
        self.kind = internalDropRequest.action.operationKind
        self.sources = internalDropRequest.sourceURLs
        self.targetDirectory = internalDropRequest.targetDirectory
        self.copyBatchPlan = nil
        self.destinationName = nil
        self.isCopyAs = false
        self.keepBothOnConflict = false
        self.expectedSourceIdentities = nil
        self.expectedTargetIdentity = nil
        self.internalDropRequest = internalDropRequest
        self.externalDropRequest = nil
        self.clipboardRequest = nil
        self.localCopyRetryIntent = internalDropRequest.action == .copy
            ? LocalCopyRetryIntent.capture(sources: internalDropRequest.sourceURLs,
                                           targetDirectory: internalDropRequest.targetDirectory,
                                           destinationName: nil, wasCopyAs: false)
            : nil
        self.retryParentTransferID = nil
    }

    init(id: UUID = UUID(), externalDropRequest: ExternalFileDropRequest) {
        self.id = id
        self.kind = .copy
        self.sources = externalDropRequest.sourceURLs
        self.targetDirectory = externalDropRequest.targetDirectory
        self.copyBatchPlan = nil
        self.destinationName = nil
        self.isCopyAs = false
        self.keepBothOnConflict = false
        self.expectedSourceIdentities = nil
        self.expectedTargetIdentity = nil
        self.internalDropRequest = nil
        self.externalDropRequest = externalDropRequest
        self.clipboardRequest = nil
        self.localCopyRetryIntent = LocalCopyRetryIntent.capture(sources: externalDropRequest.sourceURLs,
                                                                 targetDirectory: externalDropRequest.targetDirectory,
                                                                 destinationName: nil, wasCopyAs: false)
        self.retryParentTransferID = nil
    }

    init(id: UUID = UUID(), copyBatchPlan: FolderCopyPlan) {
        self.id = id
        self.kind = .copy
        self.sources = copyBatchPlan.files.map(\.sourceURL)
        self.targetDirectory = copyBatchPlan.destinationRoot
        self.copyBatchPlan = copyBatchPlan
        self.destinationName = nil
        self.isCopyAs = false
        self.keepBothOnConflict = false
        self.expectedSourceIdentities = nil
        self.expectedTargetIdentity = nil
        self.internalDropRequest = nil
        self.externalDropRequest = nil
        self.clipboardRequest = nil
        self.localCopyRetryIntent = nil
        self.retryParentTransferID = nil
    }

    init(id: UUID = UUID(), retrying intent: LocalCopyRetryIntent, parentTransferID: UUID) {
        self.id = id
        self.kind = .copy
        self.sources = [intent.sourceURL]
        self.targetDirectory = intent.targetDirectory
        self.copyBatchPlan = nil
        self.destinationName = intent.wasCopyAs ? intent.destinationName : nil
        self.isCopyAs = intent.wasCopyAs
        self.keepBothOnConflict = false
        self.expectedSourceIdentities = nil
        self.expectedTargetIdentity = nil
        self.internalDropRequest = nil
        self.externalDropRequest = nil
        self.clipboardRequest = nil
        self.localCopyRetryIntent = intent
        self.retryParentTransferID = parentTransferID
    }

    init(id: UUID = UUID(), clipboardRequest: ClipboardFileOperationRequest) {
        self.id = id
        self.kind = clipboardRequest.operation == .copy ? .copy : .move
        self.sources = clipboardRequest.sourceURLs
        self.targetDirectory = clipboardRequest.targetDirectory
        self.copyBatchPlan = nil
        self.destinationName = nil
        self.isCopyAs = false
        self.keepBothOnConflict = false
        self.expectedSourceIdentities = nil
        self.expectedTargetIdentity = nil
        self.internalDropRequest = nil
        self.externalDropRequest = nil
        self.clipboardRequest = clipboardRequest
        self.localCopyRetryIntent = clipboardRequest.operation == .copy
            ? LocalCopyRetryIntent.capture(sources: clipboardRequest.sourceURLs,
                                           targetDirectory: clipboardRequest.targetDirectory,
                                           destinationName: nil, wasCopyAs: false)
            : nil
        self.retryParentTransferID = nil
    }
}

enum FileOperationAdmission {
    case ordinary
    case exclusiveRetry(parentTransferID: UUID)
}

struct LocalCopyRetryIntent: Equatable, Sendable {
    let sourceURL: URL
    let destinationURL: URL
    let targetDirectory: URL
    let destinationName: String
    let wasCopyAs: Bool
    let sourceIdentity: FileObjectIdentity
    let sourceFingerprint: FolderComparisonFingerprint
    let targetDirectoryIdentity: FileObjectIdentity
    let originalDestinationWasPresent: Bool
    let originalDestinationSnapshot: FileTreeSnapshot?

    static func capture(sources: [URL], targetDirectory: URL, destinationName: String?, wasCopyAs: Bool) -> Self? {
        guard sources.count == 1,
              (try? CopyAsPlan.requireLocal(sources + [targetDirectory])) != nil else { return nil }
        let source = sources[0].standardizedFileURL
        let target = targetDirectory.standardizedFileURL
        guard FileDropPlanner.hasNoSymlinkComponents(source, includingLeaf: true),
              FileDropPlanner.hasNoSymlinkComponents(target, includingLeaf: true),
              let sourceIdentity = try? FileObjectIdentity.capture(at: source),
              sourceIdentity.kind == mode_t(S_IFREG),
              let sourceMetadata = try? LocalFolderComparisonReader().metadata(at: source),
              sourceMetadata.type == .file,
              let targetIdentity = try? FileObjectIdentity.capture(at: target),
              targetIdentity.kind == mode_t(S_IFDIR) else { return nil }

        let name = destinationName ?? source.lastPathComponent
        guard !name.isEmpty, name != ".", name != "..", !name.contains("/"), !name.contains("\\") else { return nil }
        let destination = target.appendingPathComponent(name).standardizedFileURL
        let destinationSnapshot: FileTreeSnapshot?
        do {
            _ = try FileObjectIdentity.capture(at: destination)
            guard let snapshot = try? FileTreeSnapshot.capture(at: destination) else { return nil }
            destinationSnapshot = snapshot
        } catch {
            let failure = error as NSError
            guard failure.domain == NSPOSIXErrorDomain, failure.code == Int(ENOENT) else { return nil }
            destinationSnapshot = nil
        }
        return Self(sourceURL: source, destinationURL: destination, targetDirectory: target,
                    destinationName: name,
                    wasCopyAs: wasCopyAs,
                    sourceIdentity: sourceIdentity, sourceFingerprint: sourceMetadata.fingerprint,
                    targetDirectoryIdentity: targetIdentity,
                    originalDestinationWasPresent: destinationSnapshot != nil,
                    originalDestinationSnapshot: destinationSnapshot)
    }

    func validateCurrentSourceAndTarget() throws {
        guard FileDropPlanner.hasNoSymlinkComponents(sourceURL, includingLeaf: true),
              sourceIdentity.matches(at: sourceURL),
              let metadata = try? LocalFolderComparisonReader().metadata(at: sourceURL),
              metadata.type == .file,
              metadata.fingerprint == sourceFingerprint else {
            throw FileManagerError.copySourceChanged(sourceURL)
        }
        guard FileDropPlanner.hasNoSymlinkComponents(targetDirectory, includingLeaf: true),
              targetDirectoryIdentity.kind == mode_t(S_IFDIR),
              targetDirectoryIdentity.matches(at: targetDirectory) else {
            throw FileManagerError.itemChangedSinceOperation(targetDirectory)
        }
    }
}
extension MutationProgress {
    var fileOperationProgress: FileOperationProgress? {
        let fileKind: FileOperationProgress.Kind
        switch kind {
        case .copy: fileKind = .copy
        case .move: fileKind = .move
        case .undo, .trash, .archiveCreate, .archiveExtract, .archiveTest: return nil
        }
        guard let total else { return nil }
        return FileOperationProgress(kind: fileKind, completed: completed, total: total)
    }
}

enum CompletedTransferOutcome: Equatable {
    case completed
    case cancelled
    case failed

    var isSuccess: Bool { self == .completed }

    var iconName: String {
        switch self {
        case .completed: "checkmark.circle"
        case .cancelled: "xmark.circle"
        case .failed: "exclamationmark.circle"
        }
    }

    /// The status image's VoiceOver name (#246). Without it SwiftUI reads the symbol's own
    /// name, such as "Selected" for the checkmark or "Close" for the xmark.
    var accessibilityLabelKey: String {
        switch self {
        case .completed: "transfers.completed"
        case .cancelled: "transfers.cancelled"
        case .failed: "transfers.status.failed"
        }
    }

    var accessibilityLabel: String { L10n.string(accessibilityLabelKey) }

    static func resolve(error: Error?, isCancelling: Bool) -> Self {
        if let error {
            if let copyFailure = error as? LocalCopyExecutionFailure {
                if copyFailure.disposition != .clean { return .failed }
                if copyFailure.wasCancellation { return .cancelled }
            }
            if let copyError = error as? FolderCopyError, case .rollbackFailed = copyError {
                return .failed
            }
            return isExpectedCancellation(error) ? .cancelled : .failed
        }
        return isCancelling ? .cancelled : .completed
    }

    /// `changesFiles` is false for a read-only operation (Test Archive, #221): its cancel has nothing to roll back.
    func detail(error: Error?, paths: String, changesFiles: Bool = true) -> String {
        let status: String
        switch self {
        case .completed: status = L10n.string("transfers.completed")
        case .cancelled: status = L10n.string(changesFiles ? "transfers.cancelledRolledBack" : "transfers.cancelled")
        case .failed: status = error?.localizedDescription ?? L10n.string("transfers.failed")
        }
        return status + (paths.isEmpty ? "" : " — " + paths)
    }

    /// The row's short text (#243): the short paths alone when completed, and after the same
    /// status as `detail` when cancelled or failed, so every row reads alike.
    func compactDetail(error: Error?, shortPaths: String, changesFiles: Bool = true) -> String {
        self == .completed ? shortPaths : detail(error: error, paths: shortPaths, changesFiles: changesFiles)
    }

    private static func isExpectedCancellation(_ error: Error) -> Bool {
        if error is CancellationError { return true }
        if (error as? FolderCopyError) == .cancelled { return true }
        if (error as? ArchiveBrowserError) == .cancelled { return true }
        return (error as? ArchiveServiceError) == .cancelled
    }
}

struct CompletedTransfer: Identifiable, Equatable {
    let id: UUID
    let title: String
    let detail: String
    let outcome: CompletedTransferOutcome
    let completedAt: Date
    var retryIntent: LocalCopyRetryIntent? = nil
    var retryParentTransferID: UUID? = nil
    var failureDisposition: LocalCopyFailureDisposition? = nil
    var retainUntilDismissed = false

    var copyResults: [CopyItemResult] = []
    /// The results are from a move.
    var isMove = false
    var originTransferID: UUID? = nil
    var compactDetail: String? = nil
    /// A finished mirror's removed items, which the row shows and can move to the Trash.
    var mirrorQuarantine: FolderMirrorQuarantine? = nil
    /// The operation that recorded the row, when it ran as a tracked mutation.
    var kind: MutationKind? = nil

    @MainActor func canUndo(in history: OperationHistory) -> Bool {
        guard let originTransferID else { return false }
        return history.canUndo(originTransferID: originTransferID)
    }

    var copySummary: String? {
        guard !copyResults.isEmpty else { return nil }
        // A move reports an item that stayed in both places as copied (#218), so it is not counted as moved.
        let counted: [CopyItemResult.Outcome] = isMove ? [.moved, .keptBoth] : [.copied, .moved, .keptBoth]
        let transferred = copyResults.filter { counted.contains($0.outcome) }.count
        let skipped = copyResults.filter { $0.outcome == .skipped }.count
        let replaced = copyResults.filter { $0.outcome == .replaced }.count
        return L10n.string(isMove ? "transfers.moveSummary" : "transfers.copySummary", transferred, skipped, replaced)
    }

    var succeeded: Bool { outcome.isSuccess }
    var iconName: String { outcome.iconName }

    /// The row's short text on one line, for the collapsed Transfers bar (#243).
    var singleLineSummary: String {
        (compactDetail ?? detail).split(separator: "\n", omittingEmptySubsequences: true).joined(separator: " · ")
    }
}
