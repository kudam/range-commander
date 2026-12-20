import Foundation

extension FileOperationEngine {
    static func copy(
        _ sourceURLs: [URL],
        to targetURL: URL,
        quarantine: FileQuarantine?,
        progress: @escaping @Sendable (FileOperationProgress) -> Void,
        resolveConflict: CopyConflictResolver? = nil,
        expectedTargetIdentity: FileObjectIdentity? = nil,
        expectedSourceIdentities: [FileObjectIdentity]? = nil,
        destinationName: String? = nil,
        calls: FileOperationCalls = FileOperationCalls(),
        fault: FileOperationFault? = nil
    ) async throws -> FileOperationReceipt {
        do {
            return try await copyTransaction(
                sourceURLs,
                to: targetURL,
                quarantine: quarantine,
                progress: progress,
                resolveConflict: resolveConflict,
                expectedTargetIdentity: expectedTargetIdentity,
                expectedSourceIdentities: expectedSourceIdentities,
                destinationName: destinationName,
                calls: calls,
                fault: fault
            )
        } catch let failure as LocalCopyExecutionFailure {
            throw failure
        } catch {
            // Validation failures before the first write are clean. The transaction
            // path below wraps later failures with a conservative rollback disposition.
            throw LocalCopyExecutionFailure(error, disposition: .clean)
        }
    }

    private static func copyTransaction(
        _ sourceURLs: [URL],
        to targetURL: URL,
        quarantine: FileQuarantine?,
        progress: @escaping @Sendable (FileOperationProgress) -> Void,
        resolveConflict: CopyConflictResolver?,
        expectedTargetIdentity: FileObjectIdentity?,
        expectedSourceIdentities: [FileObjectIdentity]?,
        destinationName: String?,
        calls: FileOperationCalls,
        fault: FileOperationFault?
    ) async throws -> FileOperationReceipt {
        let sources = sourceURLs.map(FileDropPlanner.physicalSystemAliasURL)
        let targetDirectory = FileDropPlanner.physicalSystemAliasURL(targetURL)
        let manager = FileManager.default
        if expectedTargetIdentity != nil || expectedSourceIdentities != nil {
            try validateIdentityBoundPaths(
                sources,
                to: targetDirectory,
                expectedTargetIdentity: expectedTargetIdentity,
                expectedSourceIdentities: expectedSourceIdentities
            )
        }
        if destinationName != nil {
            _ = try copyDestinations(sources, to: targetDirectory, destinationName: destinationName)
        }
        try requireDirectory(targetDirectory, fileManager: manager)
        let targetChanged = FileManagerError.itemChangedSinceOperation(targetDirectory)
        let targetIdentity = try FileObjectIdentity.capture(at: targetDirectory, orThrow: targetChanged)
        // Bind publication to the directory confirmed before the worker started.
        if let expectedTargetIdentity, targetIdentity != expectedTargetIdentity { throw targetChanged }
        var copied: [CopiedFileOperationItem] = []
        var results: [CopyItemResult] = []
        var batchChoice: CopyConflictChoice?
        var unverifiedOutputPath: URL?
        var unverifiedPublicationPath: URL?
        var outputDirectoryIdentity = targetIdentity
        var created: [CreatedCopyItem] = []
        var unverifiedStagingDirectory: (url: URL, identity: FileObjectIdentity)?
        // While a copy is prepared in a hidden folder, errors name the place where it belongs.
        var prepared: PreparedCopy?
        // Only an empty folder can be removed like this, so nothing is left in it.
        var removedStagingPath: String?
        if let expectedSourceIdentities, expectedSourceIdentities.count != sources.count {
            throw FileManagerError.itemChangedSinceOperation(sources.first ?? targetDirectory)
        }
        let rollbackTargetDescriptor = try openIdentityBoundDirectory(
            targetDirectory,
            expectedIdentity: expectedTargetIdentity
        )
        defer { if let rollbackTargetDescriptor { close(rollbackTargetDescriptor) } }
        let sourceItemSizes = try sources.map { try itemSizes(in: $0) }
        let sourceKinds: [mode_t] = try sources.map { source in
            try FileObjectIdentity.capture(at: source, orThrow: FileManagerError.itemChangedSinceOperation(source)).kind
        }
        let regularSizes = sourceItemSizes.map { $0.values.reduce(0, +) }
        let totalRegularBytes = regularSizes.reduce(0, +)
        var remainingRegularBytes = totalRegularBytes
        func progressTotalBytes() -> Int64? {
            remainingRegularBytes > 0 ? remainingRegularBytes : nil
        }
        var byteOffset: Int64 = 0
        /// Marking creates more "._" files on some volumes, so a marked copy first lists the folder.
        func removeStagingDirectory(_ folder: URL) {
            if quarantine != nil {
                let opened = FileExchange.OpenFile(open(folder.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
                guard withExtendedLifetime(opened, { FileExchange.isEmpty(opened.descriptor) }) else { return }
            }
            if folder.path.withCString({ rmdir($0) }) == 0 { removedStagingPath = folder.path }
        }
        do {
            for (index, sourceURL) in sources.enumerated() {
                try LocalTransferControl.checkpoint()
                if expectedTargetIdentity != nil || expectedSourceIdentities != nil {
                    try validateIdentityBoundPaths(
                        sources,
                        to: targetDirectory,
                        expectedTargetIdentity: expectedTargetIdentity,
                        expectedSourceIdentities: expectedSourceIdentities
                    )
                }
                let source = try requireExisting(sourceURL, fileManager: manager)
                var destination = targetDirectory.appendingPathComponent(destinationName ?? source.lastPathComponent)
                try requireDifferent(source, destination, fileManager: manager)
                if expectedTargetIdentity != nil {
                    try validateIdentityBoundDestination(
                        destination,
                        in: targetDirectory,
                        expectedTargetIdentity: expectedTargetIdentity,
                        mustBeAbsent: false
                    )
                }
                var originalSnapshot: FileTreeSnapshot?
                var choice: CopyConflictChoice?
                if (try? FileObjectIdentity.capture(at: destination)) != nil {
                    guard let resolveConflict else { throw FileManagerError.destinationExists(destination) }
                    // Capture before asking: Replace authorizes only the item the user saw.
                    originalSnapshot = try FileTreeSnapshot.capture(at: destination)
                    let occupied = destination
                    let resolved = try await resolveCollision(
                        of: source, at: occupied, in: targetDirectory, resolveConflict, batchChoice: &batchChoice
                    ) {
                        guard expectedTargetIdentity != nil || expectedSourceIdentities != nil else { return }
                        try validateIdentityBoundPaths(
                            sources,
                            to: targetDirectory,
                            expectedTargetIdentity: expectedTargetIdentity,
                            expectedSourceIdentities: expectedSourceIdentities
                        )
                        try validateIdentityBoundDestination(
                            occupied,
                            in: targetDirectory,
                            expectedTargetIdentity: expectedTargetIdentity,
                            mustBeAbsent: false
                        )
                        try requireUnchanged(originalSnapshot, at: occupied)
                    }
                    choice = resolved.choice
                    destination = resolved.destination
                    if resolved.choice == .skip {
                        results.append(CopyItemResult(source: source, destination: destination, outcome: .skipped))
                        remainingRegularBytes -= regularSizes[index]
                        progress(FileOperationProgress(kind: .copy, completed: index + 1, total: sources.count,
                            completedBytes: progressTotalBytes() == nil ? nil : byteOffset,
                            totalBytes: progressTotalBytes()))
                        continue
                    }
                }
                if expectedTargetIdentity != nil || expectedSourceIdentities != nil {
                    try validateIdentityBoundPaths(
                        sources,
                        to: targetDirectory,
                        expectedTargetIdentity: expectedTargetIdentity,
                        expectedSourceIdentities: expectedSourceIdentities
                    )
                    try validateIdentityBoundDestination(
                        destination,
                        in: targetDirectory,
                        expectedTargetIdentity: expectedTargetIdentity,
                        mustBeAbsent: choice != .replace
                    )
                } else {
                    try targetIdentity.require(at: targetDirectory, orThrow: targetChanged)
                }
                func copyItem(_ source: URL, to output: URL) throws {
                    switch sourceKinds[index] {
                    case mode_t(S_IFREG):
                        try copyRegularFile(source, to: output, size: regularSizes[index],
                            index: index, count: sources.count,
                            byteOffset: byteOffset, totalBytes: progressTotalBytes(), quarantine: quarantine,
                            prepared: prepared, calls: calls, created: &created, progress: progress)
                    case mode_t(S_IFDIR):
                        try copyDirectory(source, to: output, index: index, count: sources.count,
                            byteOffset: byteOffset, totalBytes: progressTotalBytes(), itemSizes: sourceItemSizes[index],
                            quarantine: quarantine, prepared: prepared, calls: calls,
                            created: &created, progress: progress)
                    default:
                        // A link cannot be marked without following it.
                        guard quarantine == nil else { throw FileManagerError.unsupportedItem(source) }
                        try manager.copyItem(at: source, to: output)
                    }
                    byteOffset += regularSizes[index]
                }
                let replaces = choice == .replace
                // A marked item is always prepared in the hidden folder, even without a collision.
                if replaces || quarantine != nil {
                    let stagingDirectory = targetDirectory.appendingPathComponent(".range-commander-recovery-\(UUID().uuidString)")
                    if expectedTargetIdentity != nil {
                        try validateIdentityBoundPaths(
                            sources,
                            to: targetDirectory,
                            expectedTargetIdentity: expectedTargetIdentity,
                            expectedSourceIdentities: expectedSourceIdentities
                        )
                        try validateIdentityBoundDestination(
                            stagingDirectory,
                            in: targetDirectory,
                            expectedTargetIdentity: expectedTargetIdentity,
                            mustBeAbsent: true
                        )
                    }
                    let stagingError = stagingDirectory.path.withCString { mkdir($0, 0o777) == 0 ? 0 : errno }
                    guard stagingError == 0 else { throw FileManagerError.writeFailed(destination, stagingError) }
                    defer { removeStagingDirectory(stagingDirectory) }
                    let staging = stagingDirectory.appendingPathComponent(source.lastPathComponent)
                    prepared = (staging, destination)
                    let stagingChanged = FileManagerError.itemChangedSinceOperation(stagingDirectory)
                    let stagingDirectoryIdentity = try FileObjectIdentity.capture(at: stagingDirectory, orThrow: stagingChanged)
                    unverifiedStagingDirectory = (stagingDirectory, stagingDirectoryIdentity)
                    if expectedTargetIdentity != nil {
                        try validateIdentityBoundPaths(
                            sources,
                            to: targetDirectory,
                            expectedTargetIdentity: expectedTargetIdentity,
                            expectedSourceIdentities: expectedSourceIdentities
                        )
                        try stagingDirectoryIdentity.require(at: stagingDirectory, orThrow: stagingChanged)
                        try requireNoSymlinkPathComponents(stagingDirectory, orThrow: stagingChanged)
                        guard (try? FileObjectIdentity.capture(at: staging)) == nil else { throw stagingChanged }
                    }
                    unverifiedOutputPath = staging
                    outputDirectoryIdentity = stagingDirectoryIdentity
                    created = []
                    unverifiedPublicationPath = destination
                    try copyItem(source, to: staging)
                    try fault?("afterCopyData", source, staging)
                    // Files are already marked. Folders had to accept their contents first.
                    var marked: [String] = []
                    if let quarantine {
                        guard created.contains(where: { $0.path.utf8.elementsEqual(staging.path.utf8) }) else {
                            throw FileManagerError.itemChangedSinceOperation(staging)
                        }
                        let folder = try FileExchange.Directory(stagingDirectory, expected: stagingDirectoryIdentity)
                        marked = try withExtendedLifetime(folder) {
                            try quarantine.apply(to: created, below: stagingDirectory.path, in: folder.descriptor)
                        }
                    }
                    let stagedSnapshot = try FileTreeSnapshot.capture(at: staging)
                    do {
                        try fault?("stagingPrepared", staging, destination)
                        try LocalTransferControl.checkpoint()
                        if expectedTargetIdentity != nil {
                            try validateIdentityBoundPaths(
                                sources,
                                to: targetDirectory,
                                expectedTargetIdentity: expectedTargetIdentity,
                                expectedSourceIdentities: expectedSourceIdentities
                            )
                            try validateIdentityBoundDestination(
                                destination,
                                in: targetDirectory,
                                expectedTargetIdentity: expectedTargetIdentity,
                                mustBeAbsent: !replaces
                            )
                            try stagingDirectoryIdentity.require(at: stagingDirectory, orThrow: stagingChanged)
                            try requireNoSymlinkPathComponents(stagingDirectory, orThrow: stagingChanged)
                            try requireNoSymlinkPathComponents(staging, orThrow: stagingChanged)
                        }
                        func discardStaged() {
                            guard removeCreated(created, in: stagingDirectory, identity: stagingDirectoryIdentity,
                                                listsFolders: quarantine != nil),
                                  isAbsentWithoutFollowingSymlinks(staging) else { return }
                            created = []
                            unverifiedOutputPath = nil
                            unverifiedPublicationPath = nil
                        }
                        if replaces { try requireUnchanged(originalSnapshot, at: destination) }
                        // Atomic exchange never destroys the original. It becomes the undo backup.
                        let swapError = replaces ? calls.swap(staging, destination) : 0
                        if !replaces, let quarantine {
                            let parent = try FileExchange.Directory(targetDirectory, expected: targetIdentity)
                            let folder = try FileExchange.Directory(stagingDirectory, expected: stagingDirectoryIdentity)
                            let code = withExtendedLifetime((folder, parent)) {
                                calls.renameExclusively(folder.descriptor, staging.lastPathComponent,
                                                        parent.descriptor, destination.lastPathComponent)
                            }
                            if code == ENOTSUP {
                                let placed = try FileExchange.publish(staging, stagedSnapshot, to: destination, in: parent,
                                                                      quarantine: quarantine, calls: calls, fault: fault)
                                copied.append(CopiedFileOperationItem(destination: destination, snapshot: placed.published))
                                prepared = nil
                                if placed.source != nil {
                                    discardStaged()
                                    guard unverifiedOutputPath == nil else { throw FileManagerError.itemChangedSinceOperation(staging) }
                                } else {
                                    unverifiedOutputPath = nil
                                    unverifiedPublicationPath = nil
                                    try fault?("publishPlaced", staging, destination)
                                }
                            } else {
                                guard code == 0 else {
                                    throw code == EEXIST ? FileManagerError.destinationExists(destination)
                                        : FileManagerError.writeFailed(destination, code)
                                }
                                copied.append(CopiedFileOperationItem(destination: destination, snapshot: stagedSnapshot))
                                prepared = nil
                                unverifiedOutputPath = nil
                                unverifiedPublicationPath = nil
                                try fault?("renamePublished", staging, destination)
                            }
                        } else if swapError == ENOTSUP, let replacedSnapshot = originalSnapshot {
                            let replaced = try FileExchange.replace(
                                destination, replacedSnapshot, with: staging, stagedSnapshot,
                                expectedParent: expectedTargetIdentity, quarantine: quarantine, calls: calls,
                                fault: fault, discardStaged: discardStaged
                            )
                            // From here on, the rollback returns the original. The cleanup below can fail.
                            copied.append(CopiedFileOperationItem(
                                destination: destination, snapshot: replaced.published,
                                original: replaced.original.url, originalSnapshot: replaced.original.snapshot))
                            prepared = nil
                            if replaced.source != nil {
                                discardStaged()
                                guard unverifiedOutputPath == nil else { throw FileManagerError.itemChangedSinceOperation(staging) }
                            } else {
                                unverifiedOutputPath = nil
                                unverifiedPublicationPath = nil
                                try fault?("publishPlaced", staging, destination)
                            }
                            try requireUnchanged(replaced.published, at: destination)
                        } else {
                            guard swapError == 0 else { throw FileManagerError.writeFailed(destination, swapError) }
                            // From here on, the hidden folder holds the original.
                            prepared = nil
                            try fault?("exchangePublished", staging, destination)
                            guard originalSnapshot?.matchesCurrent(at: staging, fileManager: manager) == true else {
                                // A concurrent writer won the race. Put its item back and preserve staging.
                                _ = calls.swap(staging, destination)
                                throw FileManagerError.rollbackFailed(staging)
                            }
                            copied.append(CopiedFileOperationItem(destination: destination, snapshot: stagedSnapshot,
                                                                  original: staging, originalSnapshot: originalSnapshot))
                            unverifiedOutputPath = nil
                            unverifiedPublicationPath = nil
                        }
                        // The item is in `copied`, so a lost mark rolls it back and returns the original.
                        if let quarantine {
                            try requireUnchanged(copied.last?.snapshot, at: destination)
                            let prefix = staging.lastPathComponent.utf8.count
                            let paths = marked.map {
                                destination.lastPathComponent + String(decoding: $0.utf8.dropFirst(prefix), as: UTF8.self)
                            }
                            let folder = try FileExchange.Directory(targetDirectory, expected: targetIdentity)
                            try withExtendedLifetime(folder) { try quarantine.verify(paths, in: folder.descriptor) }
                        }
                    } catch {
                        // Only a link that FileManager copied is not in `created`.
                        if created.isEmpty, stagedSnapshot.matchesCurrent(at: staging, fileManager: manager) {
                            do {
                                try manager.removeItem(at: staging)
                                guard isAbsentWithoutFollowingSymlinks(staging) else {
                                    throw FileManagerError.rollbackFailed(staging)
                                }
                                unverifiedOutputPath = nil
                                unverifiedPublicationPath = nil
                            } catch {
                                // Keep the ownership marker: the stage was not verified gone.
                            }
                        }
                        throw error
                    }
                } else {
                    // FileManager's copy refuses an existing destination, including a late collision.
                    if expectedTargetIdentity != nil || expectedSourceIdentities != nil {
                        try validateIdentityBoundPaths(
                            sources,
                            to: targetDirectory,
                            expectedTargetIdentity: expectedTargetIdentity,
                            expectedSourceIdentities: expectedSourceIdentities
                        )
                        try validateIdentityBoundDestination(
                            destination,
                            in: targetDirectory,
                            expectedTargetIdentity: expectedTargetIdentity,
                            mustBeAbsent: true
                        )
                    }
                    unverifiedOutputPath = destination
                    outputDirectoryIdentity = targetIdentity
                    created = []
                    unverifiedPublicationPath = destination
                    try copyItem(source, to: destination)
                    try fault?("afterCopyData", source, destination)
                    let publishedSnapshot = try FileTreeSnapshot.capture(at: destination)
                    copied.append(CopiedFileOperationItem(destination: destination, snapshot: publishedSnapshot))
                    unverifiedOutputPath = nil
                    unverifiedPublicationPath = nil
                    if expectedTargetIdentity != nil {
                        try validateIdentityBoundPaths(
                            sources,
                            to: targetDirectory,
                            expectedTargetIdentity: expectedTargetIdentity,
                            expectedSourceIdentities: expectedSourceIdentities
                        )
                        try requireNoSymlinkPathComponents(
                            destination, orThrow: FileManagerError.itemChangedSinceOperation(destination))
                    }
                }
                results.append(CopyItemResult(source: source, destination: destination,
                    outcome: choice == .replace ? .replaced : (choice == .keepBoth ? .keptBoth : .copied)))
                progress(FileOperationProgress(kind: .copy, completed: index + 1, total: sources.count,
                    completedBytes: progressTotalBytes() == nil ? nil : byteOffset,
                    totalBytes: progressTotalBytes()))
            }
            try LocalTransferControl.checkpoint()
            // Explicitly replaced originals go to native Trash, retaining familiar recovery
            // after app exit. Undo owns their returned URLs while this session is alive.
            for index in copied.indices {
                if let original = copied[index].original {
                    if expectedTargetIdentity != nil {
                        try validateIdentityBoundPaths(
                            sources,
                            to: targetDirectory,
                            expectedTargetIdentity: expectedTargetIdentity,
                            expectedSourceIdentities: expectedSourceIdentities
                        )
                        try requireNoSymlinkPathComponents(
                            original, orThrow: FileManagerError.itemChangedSinceOperation(original))
                    }
                    try requireUnchanged(copied[index].originalSnapshot, at: original)
                    let emptyFile = FileExchange.EmptyFile(at: original, identity: copied[index].originalSnapshot?.rootIdentity)
                    guard let trashed = try calls.trash(original) else { throw FileManagerError.rollbackFailed(original) }
                    copied[index].original = trashed
                    copied[index].originalIsTrashed = true
                    if let snapshot = copied[index].originalSnapshot,
                       let moved = emptyFile?.snapshot(snapshot, movedTo: trashed) {
                        copied[index].originalSnapshot = moved
                    }
                    removeStagingDirectory(original.deletingLastPathComponent())
                    // Report the completed Replace cleanup before its cancellation boundary.
                    progress(FileOperationProgress(kind: .copy, completed: sources.count, total: sources.count))
                }
                try LocalTransferControl.checkpoint()
            }
            // Results leave the transaction only after publication and replacement cleanup commit.
            return .copy(copied, results: results)
        } catch let thrown {
            let error = prepared.map { withFinalPath(thrown, staging: $0.staging, destination: $0.destination) } ?? thrown
            // Only `FileExchange` and clones throw this type here. Its paths say where each item is now.
            let exchangeFailure = error as? LocalCopyExecutionFailure
            var rollbackFailures: [URL] = []
            var missingCopies: [URL] = []
            var leftovers: [URL] = []
            var uncertainPaths: [URL] = []
            // Only a clone that lost its final name says this. The item there is not ours.
            if exchangeFailure?.disposition == .clean { unverifiedOutputPath = nil }
            // The output may also contain items that other apps saved there, so it is never
            // removed recursively. Anything left behind is reported.
            if let outputPath = unverifiedOutputPath {
                let folder = outputPath.deletingLastPathComponent()
                let isRemoved = removeCreated(created, in: folder, identity: outputDirectoryIdentity,
                                              listsFolders: quarantine != nil)
                let leftover = Leftover(at: outputPath, in: folder, identity: outputDirectoryIdentity,
                                        isFolderRemoved: folder.path == removedStagingPath)
                if leftover.state != .absent { leftovers = [outputPath] }
                if leftover.state == .uncertain { uncertainPaths = [outputPath] }
                if isRemoved, leftover.code == ENOENT {
                    unverifiedOutputPath = nil
                    unverifiedPublicationPath = nil
                }
            }
            // The inner defer ran before rollback removed the partial file. Remove
            // only our still-identical, now-empty staging directory; never recurse.
            if let staging = unverifiedStagingDirectory,
               staging.identity.matches(at: staging.url), hasNoSymlinkPathComponents(staging.url) {
                removeStagingDirectory(staging.url)
            }
            for item in copied.reversed() {
                do {
                    try restore(
                        item,
                        manager: manager,
                        targetDirectory: targetDirectory,
                        expectedTargetIdentity: expectedTargetIdentity,
                        rollbackTargetDescriptor: rollbackTargetDescriptor,
                        calls: calls,
                        fault: fault
                    )
                }
                catch let failure as LocalCopyExecutionFailure {
                    rollbackFailures += failure.affectedPaths
                }
                catch {
                    if let original = item.original {
                        rollbackFailures += [item.destination, original]
                        continue
                    }
                    switch Leftover(at: item.destination, in: targetDirectory, identity: targetIdentity).state {
                    case .present: rollbackFailures.append(item.destination)
                    case .uncertain:
                        rollbackFailures.append(item.destination)
                        uncertainPaths.append(item.destination)
                    case .absent: missingCopies.append(item.destination)
                    }
                }
            }
            let explicitRollbackPath: URL?
            if let fileError = error as? FileManagerError,
               case .rollbackFailed(let path) = fileError {
                explicitRollbackPath = path
            } else if let exchangeFailure, exchangeFailure.disposition == .rollbackFailed {
                explicitRollbackPath = exchangeFailure.affectedPaths.first
            } else {
                explicitRollbackPath = nil
            }
            var recoveryPaths = rollbackFailures + (exchangeFailure?.affectedPaths ?? [])
            if let explicitRollbackPath {
                recoveryPaths.append(explicitRollbackPath)
                if let unverifiedOutputPath { recoveryPaths.append(unverifiedOutputPath) }
                if let stagingParent = unverifiedOutputPath?.deletingLastPathComponent(),
                   stagingParent.lastPathComponent.hasPrefix(".range-commander-recovery-") {
                    // Copy As may use a different basename from the source and stage.
                    if let unverifiedPublicationPath { recoveryPaths.append(unverifiedPublicationPath) }
                }
            }
            var uniquePaths = Set<URL>()
            recoveryPaths = recoveryPaths.map(\.standardizedFileURL).filter { uniquePaths.insert($0).inserted }
            let allUncertainPaths = uncertainPaths + (exchangeFailure?.uncertainPaths ?? [])
            if let path = explicitRollbackPath ?? recoveryPaths.first, explicitRollbackPath != nil || !rollbackFailures.isEmpty {
                throw LocalCopyExecutionFailure(FileManagerError.rollbackFailed(path), disposition: .rollbackFailed,
                                                affectedPaths: recoveryPaths, uncertainPaths: allUncertainPaths)
                    .addingAffectedPaths(leftovers).addingCause(error)
            }
            if let path = missingCopies.first {
                throw LocalCopyExecutionFailure(FileManagerError.rollbackItemMissing(path), disposition: .rollbackFailed,
                                                affectedPaths: recoveryPaths, uncertainPaths: allUncertainPaths)
                    .addingAffectedPaths(leftovers).addingCause(error)
            }
            if let exchangeFailure {
                throw exchangeFailure.addingAffectedPaths(leftovers, uncertainPaths: uncertainPaths)
            }
            let disposition: LocalCopyFailureDisposition = unverifiedOutputPath == nil ? .clean : .partialUncertain
            throw LocalCopyExecutionFailure(error, disposition: disposition,
                                            affectedPaths: leftovers, uncertainPaths: uncertainPaths)
        }
    }

    /// Asks what to do with an occupied destination, or uses the answer for all of them. `validate`
    /// runs after every answer. Keep Both returns a new name.
    static func resolveCollision(
        of source: URL, at occupied: URL, in targetDirectory: URL, _ resolveConflict: CopyConflictResolver,
        batchChoice: inout CopyConflictChoice?, validate: () throws -> Void
    ) async throws -> (choice: CopyConflictChoice, destination: URL) {
        let decision: CopyConflictDecision
        if let batchChoice { decision = CopyConflictDecision(choice: batchChoice) }
        else { decision = await resolveConflict(source, occupied) }
        try LocalTransferControl.checkpoint()
        try validate()
        if decision.applyToRemaining { batchChoice = decision.choice }
        switch decision.choice {
        case .cancel: throw CancellationError()
        case .skip, .replace: return (decision.choice, occupied)
        case .keepBoth:
            let extensionName = occupied.pathExtension
            let stem = extensionName.isEmpty ? occupied.lastPathComponent : occupied.deletingPathExtension().lastPathComponent
            var destination: URL
            var number = 2
            repeat {
                let name = "\(stem) (\(number))" + (extensionName.isEmpty ? "" : ".\(extensionName)")
                destination = targetDirectory.appendingPathComponent(name)
                number += 1
            } while (try? FileObjectIdentity.capture(at: destination)) != nil
            return (decision.choice, destination)
        }
    }

    /// What remains at the path of a failed copy. It decides only what the message says.
    private struct Leftover {
        enum State { case present, absent, uncertain }
        let state: State
        /// Zero, or errno of `lstat`, which counts a broken link as present too.
        let code: Int32

        /// A missing item proves nothing if the folder was moved or its volume disconnected.
        init(at url: URL, in folder: URL, identity: FileObjectIdentity, isFolderRemoved: Bool = false) {
            var info = stat()
            code = url.path.withCString { lstat($0, &info) == 0 ? 0 : errno }
            state = code == 0 ? .present
                : code == ENOENT && (isFolderRemoved || identity.matches(at: folder)) ? .absent : .uncertain
        }
    }

    /// Without a snapshot, nothing is known about the item, so it counts as changed.
    private static func requireUnchanged(_ snapshot: FileTreeSnapshot?, at item: URL) throws {
        guard let snapshot else { throw FileManagerError.itemChangedSinceOperation(item) }
        try snapshot.requireCurrent(at: item)
    }

    /// The same error, but about the final place of a copy that is still prepared in a hidden folder.
    private static func withFinalPath(_ error: Error, staging: URL, destination: URL) -> Error {
        switch error {
        case let error as FileManagerError: error.reported { $0.moved(from: staging, to: destination) }
        case let error as FileQuarantineError: error.reported { $0.moved(from: staging, to: destination) }
        default: error
        }
    }
}
