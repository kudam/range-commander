import Foundation
import Combine

@MainActor
protocol FileOperationRunning {
    var supportsLocalTransferPause: Bool { get }
    @discardableResult
    func copyAsync(
        _ sources: [URL],
        to targetDirectory: URL,
        progress: @Sendable @escaping (FileOperationProgress) -> Void
    ) async throws -> [CopyItemResult]
    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedTargetIdentity: FileObjectIdentity,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws -> [CopyItemResult]
    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult]
    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL, destinationName: String?,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult]
    func moveAsync(
        _ sources: [URL],
        to targetDirectory: URL,
        progress: @Sendable @escaping (FileOperationProgress) -> Void
    ) async throws
    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedSourceIdentities: [FileObjectIdentity], expectedTargetIdentity: FileObjectIdentity,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult]
    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedSourceIdentities: [FileObjectIdentity], expectedTargetIdentity: FileObjectIdentity,
                   destinationName: String?, progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult]
    func moveAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedSourceIdentities: [FileObjectIdentity], expectedTargetIdentity: FileObjectIdentity,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws
    /// Without a collision, these two work like the moves above. They return one result for each source.
    @discardableResult
    func moveAsync(_ sources: [URL], to targetDirectory: URL,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult]
    @discardableResult
    func moveAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedSourceIdentities: [FileObjectIdentity], expectedTargetIdentity: FileObjectIdentity,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult]
    /// Copies items extracted from an archive or downloaded from a server. With a quarantine,
    /// nothing gets its final name before it is marked. Nil only means an archive without one.
    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL, quarantine: FileQuarantine?,
                   expectedSourceIdentities: [FileObjectIdentity]?, expectedTargetIdentity: FileObjectIdentity,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: CopyConflictResolver?) async throws -> [CopyItemResult]
    /// The call above, with or without its Undo. A move from a server deletes each source once its
    /// download is published, so an Undo would remove or replace the only copy (#234).
    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL, quarantine: FileQuarantine?,
                   expectedSourceIdentities: [FileObjectIdentity]?, expectedTargetIdentity: FileObjectIdentity,
                   recordsUndo: Bool, progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: CopyConflictResolver?) async throws -> [CopyItemResult]
    func copyBatchAsync(
        _ plan: FolderCopyPlan,
        progress: @Sendable @escaping (FileOperationProgress) -> Void
    ) async throws
    func copyBatchAsync(_ plan: FolderCopyPlan, progress: @Sendable @escaping (FileOperationProgress) -> Void,
                        resolveConflict: @escaping CopyConflictResolver) async throws
    /// Runs a mirror plan and returns where it keeps the items it removed or replaced.
    func mirrorAsync(_ plan: FolderCopyPlan,
                     progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws -> FolderMirrorQuarantine?
}

extension FileOperationRunning {
    var supportsLocalTransferPause: Bool { false }

    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedSourceIdentities: [FileObjectIdentity], expectedTargetIdentity: FileObjectIdentity,
                   destinationName: String?, progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult] {
        guard destinationName == nil else { throw FileManagerError.itemChangedSinceOperation(targetDirectory) }
        return try await copyAsync(sources, to: targetDirectory,
                            expectedSourceIdentities: expectedSourceIdentities,
                            expectedTargetIdentity: expectedTargetIdentity,
                            progress: progress, resolveConflict: resolveConflict)
    }

    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedSourceIdentities: [FileObjectIdentity], expectedTargetIdentity: FileObjectIdentity,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult] {
        throw FileManagerError.itemChangedSinceOperation(targetDirectory)
    }

    func moveAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedSourceIdentities: [FileObjectIdentity], expectedTargetIdentity: FileObjectIdentity,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws {
        throw FileManagerError.itemChangedSinceOperation(targetDirectory)
    }

    /// Runners without a resolver report a collision as an error.
    @discardableResult
    func moveAsync(_ sources: [URL], to targetDirectory: URL,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult] {
        try await moveAsync(sources, to: targetDirectory, progress: progress)
        return []
    }

    @discardableResult
    func moveAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedSourceIdentities: [FileObjectIdentity], expectedTargetIdentity: FileObjectIdentity,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult] {
        try await moveAsync(sources, to: targetDirectory, expectedSourceIdentities: expectedSourceIdentities,
                            expectedTargetIdentity: expectedTargetIdentity, progress: progress)
        return []
    }

    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL, destinationName: String?,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult] {
        guard destinationName == nil else { throw FileManagerError.unsafeDestination(targetDirectory) }
        return try await copyAsync(sources, to: targetDirectory, progress: progress, resolveConflict: resolveConflict)
    }

    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedTargetIdentity: FileObjectIdentity,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws -> [CopyItemResult] {
        // Runners without identity-aware publication must fail closed.
        throw FileManagerError.itemChangedSinceOperation(targetDirectory)
    }

    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL, quarantine: FileQuarantine?,
                   expectedSourceIdentities: [FileObjectIdentity]?, expectedTargetIdentity: FileObjectIdentity,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: CopyConflictResolver?) async throws -> [CopyItemResult] {
        // A runner that cannot mark items must not copy them.
        throw FileManagerError.unsafeDestination(targetDirectory)
    }

    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL, quarantine: FileQuarantine?,
                   expectedSourceIdentities: [FileObjectIdentity]?, expectedTargetIdentity: FileObjectIdentity,
                   recordsUndo: Bool, progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: CopyConflictResolver?) async throws -> [CopyItemResult] {
        // A runner that cannot leave out its Undo must not publish a move.
        guard recordsUndo else { throw FileManagerError.unsafeDestination(targetDirectory) }
        return try await copyAsync(sources, to: targetDirectory, quarantine: quarantine,
                                   expectedSourceIdentities: expectedSourceIdentities,
                                   expectedTargetIdentity: expectedTargetIdentity,
                                   progress: progress, resolveConflict: resolveConflict)
    }

    func copyBatchAsync(_ plan: FolderCopyPlan, progress: @Sendable @escaping (FileOperationProgress) -> Void,
                        resolveConflict: @escaping CopyConflictResolver) async throws {
        try await copyBatchAsync(plan, progress: progress)
    }

    /// Runners that do not report a quarantine run the mirror as a batch copy.
    func mirrorAsync(_ plan: FolderCopyPlan,
                     progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws -> FolderMirrorQuarantine? {
        try await copyBatchAsync(plan, progress: progress, resolveConflict: { source, destination in
            await AppModel.resolveCopyConflict(source: source, destination: destination)
        })
        return nil
    }
    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult] {
        try await copyAsync(sources, to: targetDirectory, progress: progress)
    }
    func copyBatchAsync(
        _ plan: FolderCopyPlan,
        progress: @Sendable @escaping (FileOperationProgress) -> Void
    ) async throws {
        throw FolderCopyError.unsupportedRoots
    }
}

@MainActor
final class SafeFileOperations: FileOperationRunning {
    var supportsLocalTransferPause: Bool { true }

    private func runLocalWorker<T: Sendable>(
        _ operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        let control = LocalTransferControl.current
        let worker = Task.detached(priority: .userInitiated) {
            try await LocalTransferControl.$current.withValue(control) { try await operation() }
        }
        return try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: {
            worker.cancel()
            control?.cancel()
        })
    }

    private let fileManager = FileManager.default
    private let history: OperationHistory
    private let captureSnapshot: (URL) throws -> FileTreeSnapshot
    private let copyFault: FileOperationFault?
    private let calls: FileOperationCalls

    init(history: OperationHistory, captureSnapshot: ((URL) throws -> FileTreeSnapshot)? = nil,
         copyFault: FileOperationFault? = nil, calls: FileOperationCalls = FileOperationCalls()) {
        self.history = history
        self.captureSnapshot = captureSnapshot ?? { try FileTreeSnapshot.capture(at: $0) }
        self.copyFault = copyFault
        self.calls = calls
    }

    func copy(_ sources: [URL], to targetDirectory: URL) throws {
        try requireDirectory(targetDirectory)
        var copied: [URL] = []
        var identities: [URL: FileObjectIdentity] = [:]
        var snapshots: [FileTreeSnapshot] = []
        do {
            for source in sources {
                let source = try requireExisting(source)
                let destination = try destination(for: source, in: targetDirectory)
                try requireDifferent(source, destination)
                guard PathOccupancy.check(destination) == .free else {
                    throw FileManagerError.destinationExists(destination)
                }
                try fileManager.copyItem(at: source, to: destination)
                copied.append(destination)
                identities[destination] = try FileObjectIdentity.capture(at: destination)
                snapshots.append(try captureSnapshot(destination))
            }
        } catch {
            var rollbackFailure: URL?
            for (index, destination) in copied.enumerated().reversed() {
                // An incomplete receipt cannot authorize recursive deletion. Preserve
                // recovery data when ownership or current contents cannot be verified.
                guard index < snapshots.count,
                      identities[destination]?.matches(at: destination) == true,
                      snapshots[index].matchesCurrent(at: destination, fileManager: fileManager) else {
                    rollbackFailure = rollbackFailure ?? destination
                    continue
                }
                // Never recursively delete during failure recovery. rmdir refuses a
                // nonempty tree, and unlink cannot turn a file replacement into a tree deletion.
                let removed = destination.path.withCString {
                    identities[destination]?.kind == mode_t(S_IFDIR) ? rmdir($0) : unlink($0)
                }
                if removed != 0 { rollbackFailure = rollbackFailure ?? destination }
            }
            if let rollbackFailure { throw FileManagerError.rollbackFailed(rollbackFailure) }
            throw error
        }
        history.record(L10n.string("undo.copyItems", copied.count), paths: copied,
                       total: snapshots.reduce(copied.count) { $0 + $1.entryCount },
                       retainedEntryCount: max(1, snapshots.reduce(0) { $0 + $1.entryCount })) { [fileManager] progress in
            for (destination, snapshot) in zip(copied, snapshots).reversed() {
                try snapshot.verifyCurrent(at: destination, fileManager: fileManager, onEntry: { try progress.advance() })
            }
            for destination in copied.reversed() {
                try progress.apply(destination) { try fileManager.removeItem(at: destination) }
            }
        }
    }

    func move(_ sources: [URL], to targetDirectory: URL) throws {
        try requireDirectory(targetDirectory)
        var pairs: [(source: URL, destination: URL, identity: FileObjectIdentity)] = []
        var snapshots: [FileTreeSnapshot] = []
        do {
            for source in sources {
                let source = try requireExisting(source)
                let destination = try destination(for: source, in: targetDirectory)
                try requireDifferent(source, destination)
                guard PathOccupancy.check(destination) == .free else {
                    throw FileManagerError.destinationExists(destination)
                }
                let identity = try FileObjectIdentity.capture(at: source)
                try FileOperationEngine.moveItem(at: source, to: destination, calls: calls)
                pairs.append((source, destination, identity))
            }
            snapshots = try pairs.map { try captureSnapshot($0.destination) }
        } catch {
            var rollbackFailure: URL?
            for pair in pairs.reversed() {
                guard pair.identity.matches(at: pair.destination),
                      PathOccupancy.check(pair.source) == .free else {
                    rollbackFailure = rollbackFailure ?? pair.destination
                    continue
                }
                do {
                    try FileOperationEngine.moveItem(at: pair.destination, to: pair.source, calls: calls)
                } catch {
                    rollbackFailure = rollbackFailure ?? pair.destination
                }
            }
            if let rollbackFailure { throw FileManagerError.rollbackFailed(rollbackFailure) }
            throw error
        }
        history.record(L10n.string("undo.moveItems", pairs.count), paths: pairs.map(\.destination),
                       total: snapshots.reduce(pairs.count) { $0 + $1.entryCount },
                       retainedEntryCount: max(1, snapshots.reduce(0) { $0 + $1.entryCount })) { [fileManager, calls] progress in
            for (pair, snapshot) in zip(pairs, snapshots).reversed() {
                guard PathOccupancy.check(pair.destination) == .occupied else {
                    throw FileManagerError.sourceMissing(pair.destination)
                }
                guard PathOccupancy.check(pair.source) == .free else {
                    throw FileManagerError.destinationExists(pair.source)
                }
                try snapshot.verifyCurrent(at: pair.destination, fileManager: fileManager, onEntry: { try progress.advance() })
            }
            for pair in pairs.reversed() {
                try progress.apply(pair.destination) {
                    try FileOperationEngine.moveItem(at: pair.destination, to: pair.source, calls: calls)
                }
            }
        }
    }

    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws -> [CopyItemResult] {
        try await performCopy(sources, to: targetDirectory, quarantine: nil, progress: progress, resolveConflict: nil)
    }

    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult] {
        try await performCopy(sources, to: targetDirectory, quarantine: nil, progress: progress, resolveConflict: resolveConflict)
    }

    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedTargetIdentity: FileObjectIdentity,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws -> [CopyItemResult] {
        try await performCopy(sources, to: targetDirectory, quarantine: nil, progress: progress,
                              resolveConflict: nil, expectedTargetIdentity: expectedTargetIdentity)
    }

    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedSourceIdentities: [FileObjectIdentity], expectedTargetIdentity: FileObjectIdentity,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult] {
        return try await copyAsync(sources, to: targetDirectory,
                            expectedSourceIdentities: expectedSourceIdentities,
                            expectedTargetIdentity: expectedTargetIdentity,
                            destinationName: nil, progress: progress,
                            resolveConflict: resolveConflict)
    }

    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedSourceIdentities: [FileObjectIdentity], expectedTargetIdentity: FileObjectIdentity,
                   destinationName: String?, progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult] {
        guard sources.count == expectedSourceIdentities.count else {
            throw FileManagerError.itemChangedSinceOperation(sources.first ?? targetDirectory)
        }
        for (source, identity) in zip(sources, expectedSourceIdentities) {
            try identity.require(at: source, orThrow: FileManagerError.copySourceChanged(source))
        }
        try expectedTargetIdentity.require(
            at: targetDirectory, orThrow: FileManagerError.itemChangedSinceOperation(targetDirectory))
        return try await performCopy(sources, to: targetDirectory, quarantine: nil, progress: progress,
                              resolveConflict: resolveConflict,
                              expectedTargetIdentity: expectedTargetIdentity,
                              expectedSourceIdentities: expectedSourceIdentities,
                              destinationName: destinationName)
    }

    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL, destinationName: String?,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult] {
        try await performCopy(sources, to: targetDirectory, quarantine: nil, progress: progress,
                              resolveConflict: resolveConflict, destinationName: destinationName)
    }

    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL, quarantine: FileQuarantine?,
                   expectedSourceIdentities: [FileObjectIdentity]?, expectedTargetIdentity: FileObjectIdentity,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: CopyConflictResolver?) async throws -> [CopyItemResult] {
        try await copyAsync(sources, to: targetDirectory, quarantine: quarantine,
                            expectedSourceIdentities: expectedSourceIdentities,
                            expectedTargetIdentity: expectedTargetIdentity,
                            recordsUndo: true, progress: progress, resolveConflict: resolveConflict)
    }

    @discardableResult
    func copyAsync(_ sources: [URL], to targetDirectory: URL, quarantine: FileQuarantine?,
                   expectedSourceIdentities: [FileObjectIdentity]?, expectedTargetIdentity: FileObjectIdentity,
                   recordsUndo: Bool, progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: CopyConflictResolver?) async throws -> [CopyItemResult] {
        try await performCopy(sources, to: targetDirectory, quarantine: quarantine, progress: progress,
                              resolveConflict: resolveConflict,
                              expectedTargetIdentity: expectedTargetIdentity,
                              expectedSourceIdentities: expectedSourceIdentities,
                              recordsUndo: recordsUndo)
    }

    @discardableResult
    private func performCopy(_ sources: [URL], to targetDirectory: URL, quarantine: FileQuarantine?,
                             progress: @Sendable @escaping (FileOperationProgress) -> Void,
                             resolveConflict: CopyConflictResolver?,
                             expectedTargetIdentity: FileObjectIdentity? = nil,
                             expectedSourceIdentities: [FileObjectIdentity]? = nil,
                             destinationName: String? = nil,
                             recordsUndo: Bool = true) async throws -> [CopyItemResult] {
        let fault = copyFault, calls = calls
        let receipt = try await runLocalWorker {
            try await FileOperationEngine.copy(sources, to: targetDirectory, quarantine: quarantine,
                                               progress: progress, resolveConflict: resolveConflict,
                                               expectedTargetIdentity: expectedTargetIdentity,
                                               expectedSourceIdentities: expectedSourceIdentities,
                                               destinationName: destinationName, calls: calls, fault: fault)
        }
        // Replaced originals are already in the Trash, whether or not an Undo is recorded.
        if recordsUndo { record(receipt) }
        guard case .copy(_, let results) = receipt else { return [] }
        return results
    }

    func moveAsync(
        _ sources: [URL],
        to targetDirectory: URL,
        progress: @Sendable @escaping (FileOperationProgress) -> Void
    ) async throws {
        _ = try await performMove(sources, to: targetDirectory, progress: progress, resolveConflict: nil)
    }

    @discardableResult
    func moveAsync(_ sources: [URL], to targetDirectory: URL,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult] {
        try await performMove(sources, to: targetDirectory, progress: progress, resolveConflict: resolveConflict)
    }

    func moveAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedSourceIdentities: [FileObjectIdentity], expectedTargetIdentity: FileObjectIdentity,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws {
        _ = try await performMove(sources, to: targetDirectory, expectedSourceIdentities: expectedSourceIdentities,
                                  expectedTargetIdentity: expectedTargetIdentity, progress: progress, resolveConflict: nil)
    }

    @discardableResult
    func moveAsync(_ sources: [URL], to targetDirectory: URL,
                   expectedSourceIdentities: [FileObjectIdentity], expectedTargetIdentity: FileObjectIdentity,
                   progress: @Sendable @escaping (FileOperationProgress) -> Void,
                   resolveConflict: @escaping CopyConflictResolver) async throws -> [CopyItemResult] {
        try await performMove(sources, to: targetDirectory, expectedSourceIdentities: expectedSourceIdentities,
                              expectedTargetIdentity: expectedTargetIdentity, progress: progress, resolveConflict: resolveConflict)
    }

    private func performMove(_ sources: [URL], to targetDirectory: URL,
                             expectedSourceIdentities: [FileObjectIdentity], expectedTargetIdentity: FileObjectIdentity,
                             progress: @Sendable @escaping (FileOperationProgress) -> Void,
                             resolveConflict: CopyConflictResolver?) async throws -> [CopyItemResult] {
        guard sources.count == expectedSourceIdentities.count else {
            throw FileManagerError.itemChangedSinceOperation(sources.first ?? targetDirectory)
        }
        for (source, identity) in zip(sources, expectedSourceIdentities) {
            try identity.require(at: source, orThrow: FileManagerError.itemChangedSinceOperation(source))
        }
        try expectedTargetIdentity.require(
            at: targetDirectory, orThrow: FileManagerError.itemChangedSinceOperation(targetDirectory))
        return try await performMove(sources, to: targetDirectory, identities: (expectedSourceIdentities, expectedTargetIdentity),
                                     progress: progress, resolveConflict: resolveConflict)
    }

    private func performMove(_ sources: [URL], to targetDirectory: URL,
                             identities: (sources: [FileObjectIdentity], target: FileObjectIdentity)? = nil,
                             progress: @Sendable @escaping (FileOperationProgress) -> Void,
                             resolveConflict: CopyConflictResolver?) async throws -> [CopyItemResult] {
        let fault = copyFault, calls = calls
        let receipt = try await runLocalWorker {
            try await FileOperationEngine.move(sources, to: targetDirectory, progress: progress,
                                               resolveConflict: resolveConflict,
                                               expectedSourceIdentities: identities?.sources,
                                               expectedTargetIdentity: identities?.target, calls: calls, fault: fault)
        }
        record(receipt)
        guard case .move(_, let results) = receipt else { return [] }
        return results
    }

    func copyBatchAsync(
        _ plan: FolderCopyPlan,
        progress: @Sendable @escaping (FileOperationProgress) -> Void
    ) async throws {
        let worker = Task.detached(priority: .userInitiated) {
            try await FileOperationEngine.copyBatch(plan, progress: progress)
        }
        let receipt = try await withTaskCancellationHandler(operation: {
            try await worker.value
        }, onCancel: {
            worker.cancel()
        })
        record(receipt)
    }

    func copyBatchAsync(_ plan: FolderCopyPlan, progress: @Sendable @escaping (FileOperationProgress) -> Void,
                        resolveConflict: @escaping CopyConflictResolver) async throws {
        let calls = calls
        let worker = Task.detached(priority: .userInitiated) {
            try await FolderCopyReceipt.execute(plan, progress: progress, resolveConflict: resolveConflict, calls: calls)
        }
        let receipt = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
        record(.folderCopy(receipt))
    }

    func mirrorAsync(_ plan: FolderCopyPlan,
                     progress: @Sendable @escaping (FileOperationProgress) -> Void) async throws -> FolderMirrorQuarantine? {
        let calls = calls
        let worker = Task.detached(priority: .userInitiated) {
            try await FolderCopyReceipt.execute(plan, progress: progress, resolveConflict: nil, calls: calls)
        }
        let receipt = try await withTaskCancellationHandler(operation: { try await worker.value }, onCancel: { worker.cancel() })
        record(.folderCopy(receipt))
        return receipt.mirrorQuarantine
    }

    @discardableResult
    func createDirectory(named name: String, in parent: URL) throws -> URL {
        guard Self.isValidNewItemName(name) else {
            throw FileManagerError.invalidName
        }
        guard parent.isFileURL else {
            throw FileManagerError.notDirectory(parent)
        }
        let directory = parent.standardizedFileURL
        let destination = directory.appendingPathComponent(name, isDirectory: true).standardizedFileURL
        let directoryFD = directory.path.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard directoryFD >= 0 else {
            if errno == ENOTDIR {
                throw FileManagerError.notDirectory(directory)
            }
            throw Self.posixError()
        }
        defer { close(directoryFD) }
        guard let parentIdentity = Self.identity(ofDirectoryDescriptor: directoryFD) else {
            throw FileManagerError.notDirectory(directory)
        }
        let created = name.withCString { mkdirat(directoryFD, $0, mode_t(0o777)) }
        guard created == 0 else {
            if errno == EEXIST {
                throw FileManagerError.destinationExists(destination)
            }
            throw Self.posixError()
        }
        guard let identity = Self.identity(at: name, in: directoryFD),
              identity.kind == mode_t(S_IFDIR) else {
            throw FileManagerError.rollbackFailed(destination)
        }
        let snapshot: FileTreeSnapshot
        do {
            snapshot = try captureSnapshot(destination)
        } catch {
            // Never delete unexpected data that arrived in the new directory.
            guard Self.identity(at: name, in: directoryFD) == identity,
                  name.withCString({ unlinkat(directoryFD, $0, AT_REMOVEDIR) }) == 0 else {
                throw FileManagerError.rollbackFailed(destination)
            }
            throw error
        }
        history.record(L10n.string("undo.createDirectory", name), paths: [destination]) { [fileManager] in
            let undoDirectoryFD = directory.path.withCString {
                open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            }
            guard undoDirectoryFD >= 0 else { throw Self.posixError() }
            defer { close(undoDirectoryFD) }
            guard Self.identity(ofDirectoryDescriptor: undoDirectoryFD) == parentIdentity,
                  Self.identity(at: name, in: undoDirectoryFD) == identity,
                  snapshot.matchesCurrent(at: destination, fileManager: fileManager) else {
                throw FileManagerError.itemChangedSinceOperation(destination)
            }
            guard name.withCString({ unlinkat(undoDirectoryFD, $0, AT_REMOVEDIR) }) == 0 else {
                throw Self.posixError()
            }
        }
        return destination
    }

    @discardableResult
    func createFile(named name: String, in parent: URL, expectedParentIdentity: FileObjectIdentity? = nil) throws -> URL {
        guard Self.isValidNewItemName(name) else { throw FileManagerError.invalidName }
        guard parent.isFileURL else { throw FileManagerError.notDirectory(parent) }

        let directory = parent.standardizedFileURL
        let parentIdentity = try expectedParentIdentity ?? FileObjectIdentity.capture(at: directory)
        let directoryFD = directory.path.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard directoryFD >= 0 else { throw Self.posixError() }
        defer { close(directoryFD) }
        guard Self.identity(ofDirectoryDescriptor: directoryFD) == parentIdentity else {
            throw FileManagerError.itemChangedSinceOperation(directory)
        }

        let fileDescriptor = name.withCString {
            openat(directoryFD, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, mode_t(0o666))
        }
        guard fileDescriptor >= 0 else {
            if errno == EEXIST {
                throw FileManagerError.destinationExists(directory.appendingPathComponent(name))
            }
            throw Self.posixError()
        }

        var info = stat()
        guard fstat(fileDescriptor, &info) == 0 else {
            close(fileDescriptor)
            throw FileManagerError.rollbackFailed(directory.appendingPathComponent(name))
        }
        let destination = directory.appendingPathComponent(name, isDirectory: false).standardizedFileURL
        let identity = FileObjectIdentity(
            device: info.st_dev,
            inode: info.st_ino,
            kind: info.st_mode & S_IFMT,
            birthSeconds: Int64(info.st_birthtimespec.tv_sec),
            birthNanoseconds: Int64(info.st_birthtimespec.tv_nsec)
        )
        let closeResult = close(fileDescriptor)
        guard closeResult == 0 else {
            throw FileManagerError.rollbackFailed(destination)
        }

        let snapshot: FileTreeSnapshot
        do {
            snapshot = try captureSnapshot(destination)
            guard identity.matches(at: destination), snapshot.matchesCurrent(at: destination, fileManager: fileManager) else {
                throw FileManagerError.itemChangedSinceOperation(destination)
            }
        } catch {
            // Without a complete snapshot, do not risk deleting content that
            // another process may have written after the exclusive create.
            throw error
        }

        history.record(L10n.string("undo.createFile", name), paths: [destination]) { [fileManager] in
            let undoDirectoryFD = directory.path.withCString {
                open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            }
            guard undoDirectoryFD >= 0 else { throw Self.posixError() }
            defer { close(undoDirectoryFD) }
            guard Self.identity(ofDirectoryDescriptor: undoDirectoryFD) == parentIdentity,
                  Self.identity(at: name, in: undoDirectoryFD) == identity,
                  snapshot.matchesCurrent(at: destination, fileManager: fileManager) else {
                throw FileManagerError.itemChangedSinceOperation(destination)
            }
            guard name.withCString({ unlinkat(undoDirectoryFD, $0, 0) }) == 0 else {
                throw Self.posixError()
            }
        }
        return destination
    }

    /// #208: a symbolic link named `name` in `parent` that stores the absolute path of `target`.
    /// An existing name, even a dangling link or a case variant, is refused and never replaced.
    /// Undo removes the link only while it is still the created link with the same target; the
    /// target is never touched.
    @discardableResult
    func createSymbolicLink(named name: String, in parent: URL, pointingTo target: URL,
                            expectedParentIdentity: FileObjectIdentity? = nil) throws -> URL {
        guard Self.isValidNewItemName(name) else { throw FileManagerError.invalidName }
        guard parent.isFileURL else { throw FileManagerError.notDirectory(parent) }
        let targetPath = target.standardizedFileURL.path
        guard target.isFileURL, targetPath.hasPrefix("/") else { throw FileManagerError.unsafeDestination(target) }
        let targetBytes = Array(targetPath.utf8)

        let directory = parent.standardizedFileURL
        let destination = directory.appendingPathComponent(name, isDirectory: false).standardizedFileURL
        let parentIdentity = try expectedParentIdentity ?? FileObjectIdentity.capture(at: directory)
        let directoryFD = directory.path.withCString {
            open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
        }
        guard directoryFD >= 0 else {
            if errno == ENOTDIR || errno == ELOOP { throw FileManagerError.notDirectory(directory) }
            throw Self.posixError()
        }
        defer { close(directoryFD) }
        guard Self.identity(ofDirectoryDescriptor: directoryFD) == parentIdentity else {
            throw FileManagerError.itemChangedSinceOperation(directory)
        }

        // symlinkat never follows or replaces an existing entry; EEXIST also covers a name
        // that differs only in case on a case-insensitive volume.
        let created = targetPath.withCString { targetPointer in
            name.withCString { symlinkat(targetPointer, directoryFD, $0) }
        }
        guard created == 0 else {
            if errno == EEXIST { throw FileManagerError.destinationExists(destination) }
            throw Self.posixError()
        }
        // Without a verified identity Undo could not prove the link is ours: keep it unrecorded.
        guard let identity = Self.identity(at: name, in: directoryFD),
              identity.kind == mode_t(S_IFLNK),
              Self.linkContents(at: name, in: directoryFD) == targetBytes else {
            throw FileManagerError.itemChangedSinceOperation(destination)
        }

        history.record(L10n.string("undo.createSymbolicLink", name), paths: [destination]) {
            let undoDirectoryFD = directory.path.withCString {
                open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC | O_NOFOLLOW)
            }
            guard undoDirectoryFD >= 0 else { throw Self.posixError() }
            defer { close(undoDirectoryFD) }
            guard Self.identity(ofDirectoryDescriptor: undoDirectoryFD) == parentIdentity,
                  Self.identity(at: name, in: undoDirectoryFD) == identity,
                  Self.linkContents(at: name, in: undoDirectoryFD) == targetBytes else {
                throw FileManagerError.itemChangedSinceOperation(destination)
            }
            // unlinkat removes the link itself, never what it points to.
            guard name.withCString({ unlinkat(undoDirectoryFD, $0, 0) }) == 0 else {
                throw Self.posixError()
            }
        }
        return destination
    }

    /// The raw bytes a symbolic link stores, or nil when `name` is not a readable link.
    private static func linkContents(at name: String, in directoryFD: Int32) -> [UInt8]? {
        // macOS limits a link's contents to MAXPATHLEN; a full buffer means it is not ours.
        let capacity = Int(MAXPATHLEN) + 1
        var buffer = [CChar](repeating: 0, count: capacity)
        let count = name.withCString { namePointer in
            buffer.withUnsafeMutableBufferPointer { readlinkat(directoryFD, namePointer, $0.baseAddress, capacity) }
        }
        guard count >= 0, count < capacity else { return nil }
        return buffer.prefix(count).map { UInt8(bitPattern: $0) }
    }

    static func isValidNewItemName(_ name: String) -> Bool {
        !name.isEmpty && name != "." && name != ".."
            && !name.contains("/") && !name.contains("\\")
            && !name.unicodeScalars.contains(where: { $0.value == 0 })
    }

    private static func posixError() -> NSError {
        NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
    }

    private static func identity(ofDirectoryDescriptor descriptor: Int32) -> FileObjectIdentity? {
        var info = stat()
        guard fstat(descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        return FileObjectIdentity(
            device: info.st_dev,
            inode: info.st_ino,
            kind: info.st_mode & S_IFMT,
            birthSeconds: Int64(info.st_birthtimespec.tv_sec),
            birthNanoseconds: Int64(info.st_birthtimespec.tv_nsec)
        )
    }

    private static func identity(at name: String, in directoryFD: Int32) -> FileObjectIdentity? {
        var info = stat()
        guard name.withCString({ fstatat(directoryFD, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 else { return nil }
        return FileObjectIdentity(
            device: info.st_dev,
            inode: info.st_ino,
            kind: info.st_mode & S_IFMT,
            birthSeconds: Int64(info.st_birthtimespec.tv_sec),
            birthNanoseconds: Int64(info.st_birthtimespec.tv_nsec)
        )
    }

    /// One item in the Trash, and the identity it had in its original place.
    private struct TrashedItem: Sendable {
        let original: URL
        let trashed: URL
        let identity: FileObjectIdentity
    }

    func trash(_ sources: [URL]) throws {
        recordTrash(try Self.trashItems(sources, calls: calls, progress: { _ in }))
    }

    /// Moves the items to the Trash one at a time off the main actor. Cancellation is checked
    /// between items and, like a cancelled move, returns the items already in the Trash.
    /// `verify` checks each item's identity right before its Trash call and throws to refuse it.
    func trashAsync(_ sources: [URL], verify: (@Sendable (URL, FileObjectIdentity) throws -> Void)? = nil,
                    progress: @escaping @Sendable (Int) -> Void) async throws {
        let calls = calls
        let worker = Task.detached(priority: .userInitiated) {
            try Self.trashItems(sources, calls: calls, verify: verify, progress: progress)
        }
        recordTrash(try await withTaskCancellationHandler(operation: { try await worker.value },
                                                          onCancel: { worker.cancel() }))
    }

    private nonisolated static func trashItems(_ sources: [URL], calls: FileOperationCalls,
                                               verify: ((URL, FileObjectIdentity) throws -> Void)? = nil,
                                               progress: (Int) -> Void) throws -> [TrashedItem] {
        var items: [TrashedItem] = []
        do {
            for source in sources {
                try Task.checkCancellation()
                let source = try requireExisting(source)
                guard source.pathComponents.count > 1 else {
                    throw FileManagerError.unsafeDestination(source)
                }
                let identity = try FileObjectIdentity.capture(at: source)
                try verify?(source, identity)
                // exFAT and FAT give an empty file a new inode when it is renamed. The open file proves it is ours.
                let emptyFile = FileExchange.EmptyFile(at: source, identity: identity)
                guard let trashed = try calls.trash(source)?.standardizedFileURL else {
                    throw CocoaError(.fileNoSuchFile)
                }
                // Undo and rollback may only return the item that this call put there, so they check
                // the identity found here. If the volume re-numbers an empty file again later, they refuse.
                let trashedIdentity: FileObjectIdentity
                if identity.matches(at: trashed) {
                    trashedIdentity = identity
                } else if let renumbered = emptyFile?.newIdentity(at: trashed) {
                    trashedIdentity = renumbered
                } else {
                    throw FileManagerError.itemChangedSinceOperation(trashed)
                }
                items.append(TrashedItem(original: source, trashed: trashed, identity: trashedIdentity))
                progress(items.count)
            }
        } catch {
            var rollbackFailure: URL?
            for item in items.reversed() {
                // Anything else in the place of a trashed item stays where it is and is reported.
                guard item.identity.matches(at: item.trashed),
                      PathOccupancy.check(item.original) == .free else {
                    rollbackFailure = rollbackFailure ?? item.trashed
                    continue
                }
                do {
                    try FileOperationEngine.moveItem(at: item.trashed, to: item.original, calls: calls)
                } catch {
                    rollbackFailure = rollbackFailure ?? item.trashed
                }
            }
            if let rollbackFailure { throw FileManagerError.rollbackFailed(rollbackFailure) }
            throw error
        }
        return items
    }

    private func recordTrash(_ items: [TrashedItem]) {
        guard !items.isEmpty else { return }
        history.record(L10n.string("undo.trashItems", items.count), paths: items.map(\.trashed),
                       total: items.count) { [calls] progress in
            // Every item is checked before any of them moves back.
            for item in items.reversed() {
                guard PathOccupancy.check(item.trashed) == .occupied else {
                    throw FileManagerError.sourceMissing(item.trashed)
                }
                guard item.identity.matches(at: item.trashed) else {
                    throw FileManagerError.itemChangedSinceOperation(item.trashed)
                }
                guard PathOccupancy.check(item.original) == .free else {
                    throw FileManagerError.destinationExists(item.original)
                }
            }
            for item in items.reversed() {
                try progress.apply(item.trashed) {
                    try FileOperationEngine.moveItem(at: item.trashed, to: item.original, calls: calls)
                }
            }
        }
    }

    private func requireExisting(_ url: URL) throws -> URL {
        try Self.requireExisting(url)
    }

    private nonisolated static func requireExisting(_ url: URL) throws -> URL {
        guard url.isFileURL else { throw FileManagerError.unsafeDestination(url) }
        let normalized = url.standardizedFileURL
        guard PathOccupancy.check(normalized) == .occupied else {
            throw FileManagerError.sourceMissing(normalized)
        }
        return normalized
    }

    private func requireDirectory(_ url: URL) throws {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw FileManagerError.notDirectory(url)
        }
    }

    private func destination(for source: URL, in directory: URL) throws -> URL {
        guard !source.path.isEmpty else { throw FileManagerError.unsafeDestination(source) }
        return directory.appendingPathComponent(source.lastPathComponent).standardizedFileURL
    }

    private func requireDifferent(_ source: URL, _ destination: URL) throws {
        let sourcePath = source.resolvingSymlinksInPath().standardizedFileURL.path
        let destinationPath = destination.resolvingSymlinksInPath().standardizedFileURL.path

        guard sourcePath != destinationPath else { throw FileManagerError.unsafeDestination(destination) }
        if isDirectory(source) && destinationPath.isPath(below: sourcePath) {
            throw FileManagerError.unsafeDestination(destination)
        }
    }

    private func isDirectory(_ url: URL) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }

    private func record(_ receipt: FileOperationReceipt) {
        switch receipt {
        case .folderCopy(let receipt) where receipt.mirrorQuarantine != nil:
            guard receipt.count > 0, let destination = receipt.affectedURLs.first else { return }
            // A gone quarantine stops Undo before any change, and the Undo stays available.
            // Once the rollback starts, a failure leaves the destination uncertain, as before.
            history.record(L10n.string("undo.copyItems", receipt.count), paths: [destination], total: 1,
                           retainedEntryCount: max(1, receipt.count)) { progress in
                try receipt.requireMirrorUndoAvailable()
                try progress.apply(destination) { try receipt.undo() }
            }
        case .folderCopy(let receipt):
            guard receipt.count > 0 else { return }
            history.record(L10n.string("undo.copyItems", receipt.count), paths: receipt.affectedURLs,
                           retainedEntryCount: max(1, receipt.count)) { try receipt.undo() }
        case .copy(let items, _):
            guard !items.isEmpty else { return }
            let entryCost = max(1, items.reduce(0) { $0 + $1.snapshot.entryCount + ($1.originalSnapshot?.entryCount ?? 0) })
            history.record(L10n.string("undo.copyItems", items.count), paths: items.map(\.destination),
                           total: items.reduce(items.count) { $0 + 2 * ($1.snapshot.entryCount + ($1.originalSnapshot?.entryCount ?? 0)) },
                           retainedEntryCount: entryCost) { [fileManager, calls, copyFault] progress in
                for item in items.reversed() {
                    try item.snapshot.verifyCurrent(at: item.destination, fileManager: fileManager, onEntry: { try progress.advance() })
                    if let original = item.original {
                        guard let snapshot = item.originalSnapshot else {
                            throw FileManagerError.itemChangedSinceOperation(original)
                        }
                        try snapshot.verifyCurrent(at: original, fileManager: fileManager, onEntry: { try progress.advance() })
                    }
                }
                for item in items.reversed() {
                    try FileOperationEngine.restore(item, manager: fileManager, calls: calls, fault: copyFault,
                        onEntry: { try progress.advance() }, beforeMutation: { try progress.begin(item.destination) })
                    try progress.finish(item.destination)
                }
            }

        case .move(let items, _):
            guard !items.isEmpty else { return }
            let entryCost = max(1, items.reduce(0) { $0 + $1.entryCount })
            history.record(L10n.string("undo.moveItems", items.count), paths: items.map(\.destination),
                           total: items.reduce(items.count) { $0 + ($1.folders == nil || $1.isVolumeMove ? 1 : 2) * $1.entryCount },
                           retainedEntryCount: entryCost) { [fileManager, calls, copyFault] progress in
                var batch = MoveBatch()
                var prepared: [Int: FileOperationEngine.PreparedVolumeUndo] = [:]
                var neededSpace: [dev_t: (folder: FileExchange.Directory, firstSource: URL, bytes: Int64)] = [:]
                for (index, item) in items.enumerated().reversed() {
                    try PathOccupancy.requireOccupied(item.destination)
                    try PathOccupancy.requireFree(item.source)
                    try item.snapshot.verifyCurrent(at: item.destination, fileManager: fileManager, onEntry: { try progress.advance() })
                    if let original = item.original {
                        try original.snapshot.verifyCurrent(at: original.url, fileManager: fileManager,
                                                            onEntry: { try progress.advance() })
                    }
                    // A lock would stop Undo only after it had returned other items.
                    if item.folders != nil { try item.places.forEach(FileOperationEngine.requireUnlocked) }
                    if item.isVolumeMove {
                        let ready = try FileOperationEngine.prepareVolumeUndoItem(item, in: &batch)
                        prepared[index] = ready
                        let device = try ready.sourceFolder.identity().device
                        let added = ready.listedDestination.size
                        if let existing = neededSpace[device] {
                            let (sum, overflow) = existing.bytes.addingReportingOverflow(added)
                            neededSpace[device] = (existing.folder, existing.firstSource, overflow ? .max : sum)
                        } else {
                            neededSpace[device] = (ready.sourceFolder, item.source, added)
                        }
                    }
                }
                for entry in neededSpace.values {
                    try FileOperationEngine.requireSpace(entry.bytes, in: entry.folder, for: entry.firstSource)
                }
                for (index, item) in items.enumerated().reversed() {
                    if item.isVolumeMove {
                        guard let ready = prepared[index] else { throw FileManagerError.itemChangedSinceOperation(item.destination) }
                        try FileOperationEngine.undoVolumeMove(
                            item, prepared: ready, calls: calls, fault: copyFault,
                            beforeWrite: { try progress.begin(item.destination) }, onCleanDiscard: { progress.clearAttempted() })
                        try progress.finish(item.destination)
                        continue
                    }
                    guard item.folders == nil else {
                        try FileOperationEngine.returnMoved(
                            item, isUndo: true, calls: calls, fault: copyFault,
                            onEntry: { try progress.advance() }, beforeMutation: { try progress.begin(item.destination) })
                        try progress.finish(item.destination)
                        continue
                    }
                    try progress.apply(item.destination) {
                        do {
                            try FileOperationEngine.moveItem(at: item.destination, to: item.source, calls: calls)
                        } catch FileManagerError.moveFailed(let failedURL, EXDEV) {
                            throw FileOperationEngine.notReturned(
                                [item.snapshot.rootIdentity], [item.destination, item.source],
                                after: FileManagerError.moveFailed(failedURL, EXDEV))
                        }
                    }
                }
            }
        }
    }
}
