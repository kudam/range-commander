import Foundation

enum MutationKind: String, Equatable, Sendable {
    case copy
    case move
    case undo
    case trash
    case archiveCreate
    case archiveExtract
    case archiveTest

    var title: String {
        switch self {
        case .copy: L10n.string("mutation.copy")
        case .move: L10n.string("mutation.move")
        case .undo: L10n.string("mutation.undo")
        case .trash: L10n.string("mutation.trash")
        case .archiveCreate: L10n.string("mutation.archiveCreate")
        case .archiveExtract: L10n.string("mutation.archiveExtract")
        case .archiveTest: L10n.string("mutation.archiveTest")
        }
    }

    var iconName: String {
        switch self {
        case .copy, .archiveCreate: "doc.on.doc"
        case .move, .archiveExtract: "arrow.right"
        case .archiveTest: "checkmark.shield"
        case .undo: "arrow.uturn.backward"
        case .trash: "trash"
        }
    }

    var isArchive: Bool {
        switch self {
        case .archiveCreate, .archiveExtract, .archiveTest: true
        case .copy, .move, .undo, .trash: false
        }
    }
}

struct MutationProgress: Equatable, Sendable {
    let kind: MutationKind
    let completed: Int
    let total: Int?
    var completedBytes: Int64? = nil
    var totalBytes: Int64? = nil
    var bytesPerSecond: Double? = nil

    var fraction: Double? {
        if let completedBytes, let totalBytes, totalBytes > 0 {
            let bytesFraction = min(max(Double(completedBytes) / Double(totalBytes), 0), 1)
            return bytesFraction >= 1 && (total.map { completed < $0 } ?? true) ? 0.999 : bytesFraction
        }
        guard let total, total > 0 else { return nil }
        return min(max(Double(completed) / Double(total), 0), 1)
    }
}

struct MutationState: Equatable, Sendable {
    let id: UUID
    var progress: MutationProgress
    var isCancelling = false
    var isFinishing = false
    var transferPause: LocalTransferControl.Phase? = nil
}

/// The native call and its descriptors remain alive while only its worker waits.
/// Task-local scope keeps the gate out of archives, remote transfers and Undo.
final class LocalTransferControl: @unchecked Sendable {
    enum Phase: Sendable { case running, pausing, paused }
    @TaskLocal static var current: LocalTransferControl?
    private let condition = NSCondition()
    private var phaseStorage = Phase.running
    private var cancelled = false
    private var finishing = false
    let supportsPause: Bool
    private let onPaused: @Sendable () -> Void
    private let onFinishing: @Sendable () -> Void

    init(onPaused: @escaping @Sendable () -> Void = {}) {
        self.supportsPause = true
        self.onPaused = onPaused
        self.onFinishing = {}
    }

    // No default values so a trailing closure on `LocalTransferControl { ... }` can never become `onFinishing`.
    init(supportsPause: Bool, onPaused: @escaping @Sendable () -> Void, onFinishing: @escaping @Sendable () -> Void) {
        self.supportsPause = supportsPause
        self.onPaused = onPaused
        self.onFinishing = onFinishing
    }

    var phase: Phase {
        condition.lock()
        defer { condition.unlock() }
        return phaseStorage
    }

    var isFinishing: Bool {
        condition.lock()
        defer { condition.unlock() }
        return finishing
    }

    func pause() {
        condition.lock()
        if supportsPause, !finishing, phaseStorage == .running { phaseStorage = .pausing }
        condition.unlock()
    }

    func resume() {
        condition.lock()
        phaseStorage = .running
        condition.broadcast()
        condition.unlock()
    }

    @discardableResult
    func cancel() -> Bool {
        condition.lock()
        if finishing {
            condition.unlock()
            return false
        }
        cancelled = true
        condition.broadcast()
        condition.unlock()
        return true
    }

    static func checkpoint() throws {
        try Task.checkCancellation()
        try current?.waitIfPaused()
        try Task.checkCancellation()
    }

    /// The last point of cancellation. Waits for a pause, checks for cancellation and starts finishing
    /// under the same lock as `cancel()` and `pause()`. The caller then ignores any cancellation.
    static func beginFinishing() throws {
        guard let current else { return try Task.checkCancellation() }
        try current.enterFinishing()
    }

    private func waitIfPaused() throws {
        condition.lock()
        if phaseStorage == .pausing && !cancelled {
            phaseStorage = .paused
            condition.unlock()
            onPaused()
            condition.lock()
        }
        while phaseStorage == .paused && !cancelled { condition.wait() }
        let wasCancelled = cancelled
        condition.unlock()
        if wasCancelled { throw CancellationError() }
    }

    private func enterFinishing() throws {
        try Task.checkCancellation()
        condition.lock()
        while !cancelled, phaseStorage != .running {
            if phaseStorage == .pausing {
                phaseStorage = .paused
                // The callback can use this control, so it must not run under the lock.
                condition.unlock()
                onPaused()
                condition.lock()
            } else {
                condition.wait()
            }
        }
        guard !cancelled, !Task.isCancelled else {
            condition.unlock()
            throw CancellationError()
        }
        finishing = true
        condition.unlock()
        onFinishing()
    }
}

struct TransferRateSmoother {
    private var previous: (bytes: Int64, uptime: TimeInterval)?
    private var rate: Double?

    mutating func update(bytes: Int64, uptime: TimeInterval) -> Double? {
        guard let previous else {
            self.previous = (bytes, uptime)
            return nil
        }
        guard uptime > previous.uptime, bytes >= previous.bytes else { return rate }
        let elapsed = uptime - previous.uptime
        guard elapsed >= 1 else { return rate }
        rate = Double(bytes - previous.bytes) / elapsed
        self.previous = (bytes, uptime)
        return rate
    }

    mutating func reset() { previous = nil; rate = nil }
}

struct FileOperationProgress: Equatable, Sendable {
    enum Kind: String, Equatable, Sendable {
        case copy
        case move

        var title: String {
            switch self {
            case .copy: L10n.string("mutation.copy")
            case .move: L10n.string("mutation.move")
            }
        }
    }

    let kind: Kind
    let completed: Int
    let total: Int
    let completedBytes: Int64?
    let totalBytes: Int64?
    let bytesPerSecond: Double?

    init(kind: Kind, completed: Int, total: Int, completedBytes: Int64? = nil, totalBytes: Int64? = nil,
         bytesPerSecond: Double? = nil) {
        self.kind = kind
        self.completed = completed
        self.total = total
        self.completedBytes = completedBytes
        self.totalBytes = totalBytes
        self.bytesPerSecond = bytesPerSecond
    }

    var fraction: Double {
        guard total > 0 else { return 0 }
        return min(max(Double(completed) / Double(total), 0), 1)
    }
}

enum CopyConflictChoice: Sendable { case skip, keepBoth, replace, cancel }

struct CopyConflictDecision: Sendable {
    let choice: CopyConflictChoice
    var applyToRemaining = false
}

typealias CopyConflictResolver = @Sendable (URL, URL) async -> CopyConflictDecision

enum LocalCopyFailureDisposition: Equatable, Sendable {
    case clean
    case partialUncertain
    case rollbackFailed
}

struct LocalCopyExecutionFailure: LocalizedError, Sendable {
    let disposition: LocalCopyFailureDisposition
    private(set) var message: String
    /// Why the operation failed, if the message says only that its rollback failed too.
    private(set) var cause: String?
    private(set) var affectedPaths: [URL]
    /// The affected paths where nobody can tell whether something remains.
    private(set) var uncertainPaths: [URL]
    let wasCancellation: Bool
    private let isRollbackFailure: Bool

    init(_ error: Error, disposition: LocalCopyFailureDisposition, affectedPaths: [URL] = [], uncertainPaths: [URL] = []) {
        self.disposition = disposition
        self.message = error.localizedDescription
        self.affectedPaths = affectedPaths.map(\.standardizedFileURL)
        self.uncertainPaths = uncertainPaths.map(\.standardizedFileURL)
        self.wasCancellation = error is CancellationError || (error as? FolderCopyError) == .cancelled
        self.isRollbackFailure = switch error as? FileManagerError {
        case .rollbackFailed, .rollbackItemMissing: true
        default: false
        }
    }

    var errorDescription: String? {
        let text = cause.map { "\(message) — \($0)" } ?? message
        guard !affectedPaths.isEmpty else { return text }
        return text + " — " + affectedPaths.map {
            uncertainPaths.contains($0) ? L10n.string("file.error.uncertainPath", $0.path) : $0.path
        }.joined(separator: ", ")
    }

    func addingValidationReason(_ reason: String) -> Self {
        var result = self
        result.message += " — \(reason)"
        return result
    }

    func addingAffectedPaths(_ paths: [URL], uncertainPaths: [URL] = []) -> Self {
        var result = self
        result.affectedPaths += paths.map(\.standardizedFileURL).filter { !affectedPaths.contains($0) }
        result.uncertainPaths += uncertainPaths.map(\.standardizedFileURL)
        return result
    }

    /// Adds why the operation that could not be rolled back had failed. A cancellation is not a
    /// failure, and a failed rollback is already in the message.
    func addingCause(_ error: Error) -> Self {
        let failure = error as? Self ?? Self(error, disposition: disposition)
        var result = self
        result.cause = cause ?? failure.cause
            ?? (failure.wasCancellation || failure.isRollbackFailure ? nil : failure.message)
        return result
    }
}

struct CopyItemResult: Equatable, Sendable {
    enum Outcome: String, Sendable {
        case copied, moved, skipped, replaced, keptBoth

        var title: String { L10n.string("transfers.result." + rawValue) }
    }

    let source: URL
    let destination: URL
    let outcome: Outcome

    var detail: String {
        "\(outcome.title): \(destination.lastPathComponent) — \(source.path) → \(destination.path)"
    }
}

/// Copy As uses local filesystem items only; validation is repeated when queued work starts.
struct CopyAsPlan: Sendable {
    let sources: [URL]
    let targetDirectory: URL
    let destinationName: String?
    let destinations: [URL]

    init(sources: [URL], targetDirectory: URL, destinationName: String? = nil) throws {
        guard !sources.isEmpty else { throw FileManagerError.noSelection }
        try Self.requireLocal(sources + [targetDirectory])
        self.sources = sources.map(\.standardizedFileURL)
        self.targetDirectory = targetDirectory.standardizedFileURL
        self.destinationName = destinationName
        self.destinations = try FileOperationEngine.copyDestinations(sources, to: targetDirectory, destinationName: destinationName)
    }

    static func requireLocal(_ urls: [URL]) throws {
        for url in urls {
            guard url.isFileURL,
                  try url.resourceValues(forKeys: [.volumeIsLocalKey]).volumeIsLocal == true else {
                throw CopyAsError.localOnly
            }
        }
    }
}

/// A duplicate operation captures its source and sibling destination before the
/// user edits the copy name, so later panel navigation cannot redirect it.
struct DuplicateItemRequest: Equatable, Sendable {
    let sourceURL: URL
    let targetDirectory: URL
    let proposedName: String

    /// What the panel's listing already tells: one file or folder, not a link, in a local folder of
    /// the panel. No file-system access, so menus can ask it; the initializer checks the item itself.
    static func isEligible(entries: [FileEntry], sourceDirectory: URL, isRemoteReadOnly: Bool,
                           isBrowsingArchive: Bool) -> Bool {
        guard entries.count == 1, let entry = entries.first else { return false }
        return !isRemoteReadOnly && !isBrowsingArchive
            && entry.selectionSize != .unavailable
            && entry.url.isFileURL && sourceDirectory.isFileURL
            && entry.url.deletingLastPathComponent().standardizedFileURL == sourceDirectory.standardizedFileURL
            && !MountedVolumeTable.isPossiblyNetwork(sourceDirectory)
    }

    init?(entries: [FileEntry], sourceDirectory: URL, isRemoteReadOnly: Bool, isBrowsingArchive: Bool,
          fileManager: FileManager = .default) {
        guard entries.count == 1, let entry = entries.first,
              !isRemoteReadOnly, !isBrowsingArchive,
              entry.selectionSize != .unavailable,
              entry.url.isFileURL, sourceDirectory.isFileURL,
              entry.url.deletingLastPathComponent().standardizedFileURL == sourceDirectory.standardizedFileURL,
              (try? CopyAsPlan.requireLocal([entry.url, sourceDirectory])) != nil,
              let values = try? entry.url.resourceValues(forKeys: [.isDirectoryKey, .isRegularFileKey, .isSymbolicLinkKey]),
              values.isSymbolicLink != true,
              values.isDirectory == true || values.isRegularFile == true,
              let names = try? fileManager.contentsOfDirectory(atPath: sourceDirectory.path) else { return nil }

        sourceURL = entry.url.standardizedFileURL
        targetDirectory = sourceDirectory.standardizedFileURL
        proposedName = DuplicateItemNaming.proposedName(
            for: entry.name,
            isDirectory: values.isDirectory == true,
            existingNames: Set(names)
        )
    }

    func copyPlan(destinationName: String) throws -> CopyAsPlan {
        try CopyAsPlan(sources: [sourceURL], targetDirectory: targetDirectory, destinationName: destinationName)
    }
}

enum DuplicateItemNaming {
    static func proposedName(for sourceName: String, isDirectory: Bool, existingNames: Set<String>) -> String {
        let sourceURL = URL(fileURLWithPath: sourceName)
        let pathExtension = isDirectory ? "" : sourceURL.pathExtension
        let stem = pathExtension.isEmpty ? sourceName : sourceURL.deletingPathExtension().lastPathComponent
        let suffix = pathExtension.isEmpty ? "" : ".\(pathExtension)"
        let first = "\(stem) copy\(suffix)"
        guard existingNames.contains(first) else { return first }

        var number = 2
        while existingNames.contains("\(stem) copy \(number)\(suffix)") { number += 1 }
        return "\(stem) copy \(number)\(suffix)"
    }
}

enum CopyAsError: LocalizedError {
    case localOnly
    var errorDescription: String? { L10n.string("copyAs.localOnly") }
}
