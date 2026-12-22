import Foundation

/// An item that a running move has already moved.
struct MoveRecord {
    let source: URL
    let destination: URL
    /// What the move found at the destination.
    var identity: FileObjectIdentity?
    /// Verified identity of a plain rename; never overwritten.
    var renamedIdentity: FileObjectIdentity?
    /// Real destination path and parent identities for safe rollback in a cross-volume batch.
    var realDestination: URL?
    var sourceParentIdentity: FileObjectIdentity?
    var targetRealIdentity: FileObjectIdentity?
    /// What Replace or Keep Both did. Nil if the destination was free.
    var resolved: MovedFileOperationItem?
    /// Set while the source of a copied file still exists.
    var copiedSource: FileExchange.OpenFile?
    /// Set for a cross-volume move: the listed source and its verified copy.
    var volumeMove: (source: VerifiedTree, copy: VerifiedTree)?
}

struct MoveBatch {
    var records: [MoveRecord] = []
    var choice: CopyConflictChoice?
    /// True as soon as Replace or Keep Both was chosen.
    var resolvesConflicts = false
    /// True once overlapping sources have been checked before the first cross-volume path.
    var hasCheckedSeparate = false
    /// True as soon as any item entered the cross-volume path.
    var hasVolumeMove = false
    /// Held once per real parent folder (by identity), never once per source.
    var heldFolders: [FileObjectIdentity: FileExchange.Directory] = [:]
    var volumes: [dev_t: VerifiedTree.Volume] = [:]

    mutating func heldFolder(_ url: URL, expected: FileObjectIdentity? = nil) throws -> FileExchange.Directory {
        let changed = FileManagerError.itemChangedSinceOperation(url)
        var info = stat()
        guard url.path.withCString({ stat($0, &info) == 0 }) else {
            let code = errno
            throw FileManagerError.failedCheck(code, at: url, changed)
        }
        let id = FileObjectIdentity(info)
        if let expected, id != expected { throw changed }
        if let existing = heldFolders[id] { return existing }
        let openURL: URL
        if FileOperationEngine.hasNoSymlinkPathComponents(url) {
            openURL = url
        } else {
            guard let resolved = url.path.withCString({ realpath($0, nil) }) else {
                let code = errno
                throw FileManagerError.failedCheck(code, at: url, changed)
            }
            defer { free(resolved) }
            openURL = URL(exactPath: String(cString: resolved))
        }
        let folder = try FileExchange.Directory(openURL, expected: id)
        heldFolders[id] = folder
        return folder
    }

    mutating func volume(of folder: FileExchange.Directory) throws -> VerifiedTree.Volume {
        let device = try folder.identity().device
        if let existing = volumes[device] { return existing }
        let volume = try VerifiedTree.Volume(of: folder)
        volumes[device] = volume
        return volume
    }
}

/// Moves to an occupied name. The moved item is the only copy of its data. So it never goes to a hidden
/// folder or the Trash, and only a verified copy in its new place allows removing it.
extension FileOperationEngine {
    private typealias Folder = FileExchange.Directory
    private typealias Placed = (item: MovedFileOperationItem, copiedSource: FileExchange.OpenFile?)

    enum OccupiedMove: Sendable {
        case finished(CopyItemResult)
        case volumeMove(MovedFileOperationItem, replacing: FileTreeSnapshot?)
    }

    /// Asks and does what was chosen. `batch` has a record as soon as the item has moved.
    static func moveToOccupied(
        _ source: URL, _ identity: FileObjectIdentity, to occupied: URL, in targetDirectory: URL,
        expectedTargetIdentity: FileObjectIdentity?, batch: inout MoveBatch, resolveConflict: CopyConflictResolver,
        calls: FileOperationCalls, fault: FileOperationFault?, checkPaths: () throws -> Void
    ) async throws -> OccupiedMove {
        let sourceFolder = try Folder(source.deletingLastPathComponent(), expected: nil)
        let targetFolder = try Folder(targetDirectory, expected: expectedTargetIdentity)
        // Capture before asking: the answer is only about the items that the user saw.
        let snapshot = try FileTreeSnapshot.capture(at: source)
        guard snapshot.rootIdentity == identity else { throw FileManagerError.itemChangedSinceOperation(source) }
        // A snapshot of a folder works only with its stored name. Keep Both uses the name of the source.
        let original = try targetFolder.stored(occupied)
        let originalSnapshot = try FileTreeSnapshot.capture(at: original)
        func check() throws {
            try checkPaths()
            try sourceFolder.requireCurrent()
            try targetFolder.requireCurrent()
            try snapshot.requireCurrent(at: source)
            try originalSnapshot.requireCurrent(at: original)
        }
        let (choice, newDestination) = try await resolveCollision(
            of: source, at: occupied, in: targetDirectory, resolveConflict, batchChoice: &batch.choice, validate: check)
        if choice == .skip { return .finished(CopyItemResult(source: source, destination: newDestination, outcome: .skipped)) }
        batch.resolvesConflicts = true
        let destination = choice == .replace ? original : newDestination

        let item = MovedFileOperationItem(
            source: source, destination: destination, snapshot: snapshot,
            folders: (source: try sourceFolder.identity(), target: try targetFolder.identity()))
        let placed: Placed
        do {
            if choice == .replace {
                guard let replaced = originalSnapshot.rootIdentity, replaced != identity,
                      try !isItem(source, inside: replaced), try !isItem(occupied, inside: identity),
                      // Otherwise the only copy of an earlier source would go to the Trash.
                      !batch.records.contains(where: {
                          replaced == $0.identity || replaced.matches(at: $0.destination)
                      }) else { throw FileManagerError.unsafeDestination(destination) }
                placed = try replace(item, originalSnapshot, from: sourceFolder, in: targetFolder,
                                     hasVolumeMove: &batch.hasVolumeMove, calls: calls, fault: fault, check: check)
            } else {
                placed = try keepBoth(item, from: sourceFolder, in: targetFolder,
                                      hasVolumeMove: &batch.hasVolumeMove, calls: calls, fault: fault)
            }
        } catch FileManagerError.moveFailed(_, EXDEV) {
            batch.hasVolumeMove = true
            try LocalTransferControl.checkpoint()
            try check()
            return .volumeMove(item, replacing: choice == .replace ? originalSnapshot : nil)
        }
        batch.records.append(MoveRecord(source: source, destination: destination, identity: placed.item.snapshot.rootIdentity,
                                        resolved: placed.item, copiedSource: placed.copiedSource))
        if let copied = placed.copiedSource {
            try fault?("sourceCopied", source, destination)
            try FileExchange.removeCopied(copied, at: source, snapshot)
            batch.records[batch.records.count - 1].copiedSource = nil
        } else if placed.item.original?.isExchanged != true {
            try fault?("publishPlaced", source, destination)
            try placed.item.snapshot.requireCurrent(at: destination)
        }
        return .finished(CopyItemResult(source: source, destination: destination, outcome: choice == .replace ? .replaced : .keptBoth))
    }

    /// Compares the real folders above an item. Their paths can be spelled in different ways.
    private static func isItem(_ item: URL, inside folder: FileObjectIdentity) throws -> Bool {
        guard let parent = realpath(item.deletingLastPathComponent().path, nil) else {
            throw FileManagerError.checkFailed(item, errno)
        }
        defer { free(parent) }
        var current = URL(exactPath: String(cString: parent))
        while true {
            let changed = FileManagerError.itemChangedSinceOperation(item)
            if try FileObjectIdentity.capture(at: current, orThrow: changed) == folder { return true }
            if current.path == "/" { return false }
            current.deleteLastPathComponent()
        }
    }

    private static func isDifferentDevice(_ item: MovedFileOperationItem) -> Bool {
        guard let sourceDevice = item.snapshot.rootIdentity?.device,
              let targetDevice = item.folders?.target.device else { return false }
        return sourceDevice != targetDevice
    }

    private static func keepBoth(
        _ item: MovedFileOperationItem, from sourceFolder: Folder, in targetFolder: Folder,
        hasVolumeMove: inout Bool, calls: FileOperationCalls, fault: FileOperationFault?
    ) throws -> Placed {
        let source = item.source, destination = item.destination
        // The form that Foundation uses, because it removes a copy that cannot replace its source.
        let path = FileExchange.fileSystemPath(destination), name = FileExchange.name(ofPath: path)
        try PathOccupancy.requireFree(destination)
        let code = calls.renameExclusively(sourceFolder.descriptor, fileSystemName(source), targetFolder.descriptor, name)
        if code == EXDEV || (code == ENOTSUP && isDifferentDevice(item)) {
            hasVolumeMove = true
            let error = FileManagerError.moveFailed(source, EXDEV)
            guard item.snapshot.rootIdentity?.matches(at: source) == true else {
                throw unclear([
                    currentPlaces(of: name, in: targetFolder),
                    currentPlaces(of: fileSystemName(source), in: sourceFolder)
                ], after: FileManagerError.moveFailed(source, code))
            }
            throw error
        }
        switch code {
        case 0: return (item.with(item.snapshot, name: name), nil)
        case EEXIST: throw FileManagerError.destinationExists(destination)
        case ENOTSUP:
            guard FileExchange.isFileOrFolder(item.snapshot) else { throw FileManagerError.moveFailed(source, ENOTSUP) }
            try requireUnlocked(source)
            let published = try FileExchange.publish(source, item.snapshot, to: URL(exactPath: path), in: targetFolder,
                                                     isMove: true, quarantine: nil, calls: calls, fault: fault)
            return (item.with(published.published, name: name), published.source)
        default:
            let error = FileManagerError.moveFailed(source, code)
            guard item.snapshot.rootIdentity?.matches(at: source) == true else {
                throw notReturned([nil], [source, destination], after: error)
            }
            throw error
        }
    }

    /// Exchanges the source and the original, and then sets the original aside in a hidden folder.
    private static func replace(
        _ item: MovedFileOperationItem, _ originalSnapshot: FileTreeSnapshot, from sourceFolder: Folder,
        in targetFolder: Folder, hasVolumeMove: inout Bool, calls: FileOperationCalls, fault: FileOperationFault?,
        check: () throws -> Void
    ) throws -> Placed {
        let source = item.source, destination = item.destination, snapshot = item.snapshot
        let hidden = try Folder(newIn: targetFolder, for: destination)
        defer { withExtendedLifetime(hidden) {} }
        let sourceName = fileSystemName(source), name = fileSystemName(destination)
        let aside = hidden.url.appendingPathComponent(name)
        func removingHidden(_ error: Error) -> Error {
            hidden.removeIfListedEmpty(in: targetFolder) ? error : FileExchange.leftBehind(hidden.url, after: error)
        }
        do {
            try fault?("exchangeStarting", source, destination)
            try LocalTransferControl.checkpoint()
            try calls.replacedOriginals?.add(destination, originalSnapshot, as: name, in: hidden.url, hidden.identity(),
                                             exchangedWith: (sourceFolder.descriptor, sourceName))
            try check()
        } catch { throw removingHidden(error) }

        let code = calls.swap(source, destination)
        if code == EXDEV || (code == ENOTSUP && isDifferentDevice(item)) {
            hasVolumeMove = true
            let error = FileManagerError.moveFailed(source, EXDEV)
            let hiddenRemoved = hidden.removeIfListedEmpty(in: targetFolder)
            guard snapshot.rootIdentity?.matches(at: source) == true,
                  originalSnapshot.rootIdentity?.matches(at: destination) == true else {
                var found = [
                    currentPlaces(of: name, in: targetFolder),
                    currentPlaces(of: sourceName, in: sourceFolder)
                ]
                if !hiddenRemoved {
                    found.append(currentPlaces(of: FileExchange.name(ofPath: hidden.url.path), in: targetFolder))
                }
                throw unclear(found, after: FileManagerError.moveFailed(source, code))
            }
            guard hiddenRemoved else {
                let hiddenPlaces = currentPlaces(of: FileExchange.name(ofPath: hidden.url.path), in: targetFolder)
                throw FileExchange.leftBehind(hiddenPlaces.places[0], after: error)
                    .addingAffectedPaths(hiddenPlaces.places, uncertainPaths: hiddenPlaces.uncertain)
            }
            throw error
        }
        if code == ENOTSUP {
            // Nothing has changed yet.
            guard hidden.removeIfListedEmpty(in: targetFolder) else {
                throw FileExchange.leftBehind(hidden.url, after: FileManagerError.itemChangedSinceOperation(hidden.url))
            }
            return try replaceWithoutExchange(item, originalSnapshot, calls: calls, fault: fault)
        }
        let moved = FileManagerError.moveFailed(source, code)
        guard code == 0 else {
            guard snapshot.rootIdentity?.matches(at: source) == true,
                  originalSnapshot.rootIdentity?.matches(at: destination) == true else {
                let hiddenPaths = hidden.removeIfListedEmpty(in: targetFolder) ? [] : [hidden.url]
                throw notReturned([nil], [source, destination] + hiddenPaths, after: moved)
            }
            throw removingHidden(moved)
        }
        // From here until the caller records the item, the move cannot be cancelled or paused.
        // Another app can replace an item after the last check, so these can be different items.
        let exchanged = (try? FileObjectIdentity.capture(at: destination), try? FileObjectIdentity.capture(at: source))
        var isAside = false
        do {
            try fault?("exchangePublished", source, destination)
            try snapshot.requireCurrent(at: destination, reportedAs: source)
            try originalSnapshot.requireCurrent(at: source, reportedAs: destination)
            let code = calls.renameExclusively(sourceFolder.descriptor, sourceName, hidden.descriptor, name)
            guard code == 0 else { throw FileManagerError.moveFailed(destination, code) }
            isAside = true
            try fault?("exchangeSetAside", source, aside)
            try originalSnapshot.requireCurrent(at: aside, reportedAs: destination)
        } catch {
            // Exchange both items back, once. It is a clean failure only if both really are back.
            if !isAside || calls.renameExclusively(hidden.descriptor, name, sourceFolder.descriptor, sourceName) == 0,
               calls.swap(source, destination) == 0,
               exchanged.0?.matches(at: source) == true, exchanged.1?.matches(at: destination) == true {
                throw removingHidden(error)
            }
            let last = PathOccupancy.check(aside) == .free ? hidden.url : aside
            throw notReturned([nil], [source, destination, last], after: error)
        }
        var result = item
        result.original = .init(url: aside, snapshot: originalSnapshot, isExchanged: true)
        return (result, nil)
    }

    private static func replaceWithoutExchange(
        _ item: MovedFileOperationItem, _ originalSnapshot: FileTreeSnapshot,
        calls: FileOperationCalls, fault: FileOperationFault?
    ) throws -> Placed {
        try requireUnlocked(item.source)
        do {
            let replaced = try FileExchange.replace(
                item.destination, originalSnapshot, with: item.source, item.snapshot, isMove: true,
                expectedParent: item.folders?.target, quarantine: nil, calls: calls, fault: fault, discardStaged: {})
            var result = item.with(replaced.published, name: replaced.original.originalName)
            result.original = .init(url: replaced.original.url, snapshot: replaced.original.snapshot)
            return (result, replaced.source)
        } catch FileManagerError.moveFailed(_, ENOTSUP) {
            throw FileManagerError.moveFailed(item.source, ENOTSUP)
        } catch let failure as LocalCopyExecutionFailure where failure.disposition == .rollbackFailed {
            // It says only where the original can be.
            let paths = [item.source, item.destination]
            throw failure.addingAffectedPaths(paths, uncertainPaths: paths.filter { PathOccupancy.check($0) != .occupied })
        }
    }

    /// A locked item cannot be moved. A copy would also get the lock, so neither could be removed.
    static func requireUnlocked(_ item: URL) throws {
        var info = stat()
        guard lstat(item.path, &info) == 0 else { throw FileManagerError.checkFailed(item, errno) }
        guard info.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND) == 0 else {
            throw FileManagerError.moveFailed(item, EPERM)
        }
    }

    // MARK: Trash

    /// Moves the original to the Trash. `item` stays as it was until the Trash returns its new place.
    static func trashOriginal(of item: inout MovedFileOperationItem, calls: FileOperationCalls) throws {
        guard let original = item.original else { return }
        try item.snapshot.requireCurrent(at: item.destination)
        try original.snapshot.requireCurrent(at: original.url, reportedAs: item.destination)
        let emptyFile = FileExchange.EmptyFile(at: original.url, identity: original.snapshot.rootIdentity)
        guard let trashed = try calls.trash(original.url) else { throw CocoaError(.fileNoSuchFile) }
        item.original?.url = trashed
        item.original?.isTrashed = true
        if let moved = emptyFile?.snapshot(original.snapshot, movedTo: trashed) { item.original?.snapshot = moved }
        _ = removeHiddenFolder(original.url.deletingLastPathComponent())
    }

    /// Returns false if the folder can still exist.
    static func removeHiddenFolder(_ url: URL) -> Bool {
        if isAbsentWithoutFollowingSymlinks(url) { return true }
        let folder = FileExchange.OpenFile(open(url.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        guard withExtendedLifetime(folder, { FileExchange.isEmpty(folder.descriptor) }) else { return false }
        return url.path.withCString { rmdir($0) } == 0
    }

    // MARK: Rollback and Undo

    /// Returns what could not be removed. Every item is back in its place.
    static func rollBack(_ item: MovedFileOperationItem, copiedSource: FileExchange.OpenFile?,
                         calls: FileOperationCalls, fault: FileOperationFault?) throws -> [URL] {
        if let copiedSource {
            // The source still exists, so only our unchanged copy is removed, and only while it does.
            do {
                let copy = CopiedFileOperationItem(destination: item.destination, snapshot: item.snapshot,
                                                   original: item.original?.url, originalSnapshot: item.original?.snapshot)
                try restore(copy, manager: .default, expectedTargetIdentity: item.folders?.target,
                            calls: calls, fault: fault, beforeMutation: {
                    try FileExchange.requireLeads(item.source.path, in: AT_FDCWD, to: copiedSource.descriptor, at: item.source,
                                                  orThrow: FileManagerError.itemChangedSinceOperation(item.source))
                })
            } catch { throw notReturned([nil], [item.source] + item.places, after: error) }
        } else {
            do { try returnMoved(item, isUndo: false, calls: calls, fault: fault) } catch {
                guard !(error is LocalCopyExecutionFailure) else { throw error }
                // Nothing has moved yet. After an unclear result of the Trash, the original can be anywhere.
                throw notReturned([item.snapshot.rootIdentity, item.original?.snapshot.rootIdentity].compactMap { $0 },
                                  item.places, after: error)
            }
        }
        guard let original = item.original, !original.isTrashed else { return [] }
        let hidden = original.url.deletingLastPathComponent()
        return removeHiddenFolder(hidden) ? [] : [PathOccupancy.check(original.url) == .free ? hidden : original.url]
    }

    /// Returns an item of Replace or Keep Both to its free source, and its original to the destination.
    /// It can be cancelled only before the first change. After that, every error says where both items are.
    static func returnMoved(_ item: MovedFileOperationItem, isUndo: Bool, calls: FileOperationCalls, fault: FileOperationFault?,
                            onEntry: (() throws -> Void)? = nil, beforeMutation: (() throws -> Void)? = nil) throws {
        let sourceFolder = try Folder(item.source.deletingLastPathComponent(), expected: item.folders?.source)
        let targetFolder = try Folder(item.destination.deletingLastPathComponent(), expected: item.folders?.target)
        try item.snapshot.requireCurrent(at: item.destination, onEntry: onEntry)
        try item.original?.snapshot.requireCurrent(at: item.original!.url, onEntry: onEntry)
        try PathOccupancy.requireFree(item.source)
        if item.original?.isExchanged != true { try requireUnlocked(item.destination) }
        try beforeMutation?()
        if let original = item.original, original.isExchanged {
            try returnExchanged(item, original, in: sourceFolder, calls: calls, fault: fault)
        } else {
            try returnPlaced(item, in: sourceFolder, targetFolder, isUndo: isUndo, calls: calls, fault: fault)
        }
    }

    /// The destination is never empty, so the original also gets its exact name back.
    private static func returnExchanged(_ item: MovedFileOperationItem, _ original: MovedFileOperationItem.Original,
                                        in sourceFolder: Folder, calls: FileOperationCalls, fault: FileOperationFault?) throws {
        let source = item.source, destination = item.destination
        let name = fileSystemName(source), path = FileExchange.fileSystemPath(original.url)
        var failure: Error
        let code = calls.renameExclusively(AT_FDCWD, path, sourceFolder.descriptor, name)
        if code == 0 {
            // Another app can replace the original after the last check, so this can be another item.
            let returned = try? FileObjectIdentity.capture(at: source)
            var isExchanged = false
            let code = calls.swap(source, destination)
            failure = FileManagerError.moveFailed(destination, code)
            if code == 0 {
                isExchanged = true
                do {
                    try fault?("exchangeReturned", source, destination)
                    try item.snapshot.requireCurrent(at: source, reportedAs: destination)
                    try original.snapshot.requireCurrent(at: destination)
                    return
                } catch {
                    failure = error
                    isExchanged = calls.swap(source, destination) != 0
                }
            }
            if !isExchanged, returned?.matches(at: source) == true {
                _ = calls.renameExclusively(sourceFolder.descriptor, name, AT_FDCWD, path)
            }
        } else {
            failure = code == EEXIST ? FileManagerError.destinationExists(source)
                : FileManagerError.moveFailed(original.url, code)
        }
        let isUnchanged = item.snapshot.rootIdentity?.matches(at: destination) == true
            && original.snapshot.rootIdentity?.matches(at: original.url) == true
        throw notReturned([isUnchanged ? item.snapshot.rootIdentity : nil, original.snapshot.rootIdentity],
                          isUnchanged ? item.places : [source] + item.places, after: failure)
    }

    /// Without an exchange, the item goes back first and its original second.
    private static func returnPlaced(_ item: MovedFileOperationItem, in sourceFolder: Folder, _ targetFolder: Folder,
                                     isUndo: Bool, calls: FileOperationCalls, fault: FileOperationFault?) throws {
        let source = item.source, destination = item.destination, snapshot = item.snapshot
        let space = max(snapshot.rootFileSize, item.original?.snapshot.rootFileSize ?? 0)
        let identity = snapshot.rootIdentity, originalIdentity = item.original?.snapshot.rootIdentity
        let name = item.name ?? fileSystemName(destination)
        var found = [identity]
        do {
            let returned = try FileExchange.moveBack(
                destination, path: FileExchange.fileSystemPath(targetFolder.url) + "/" + name, snapshot,
                to: fileSystemName(source), at: source, in: sourceFolder, space: space, calls: calls, fault: fault)
            let returnedSnapshot = returned.snapshot
            if let copied = returned.source {
                found.append(returnedSnapshot.rootIdentity)
                try FileExchange.removeCopied(copied, at: destination, snapshot)
                found.removeFirst()
            } else {
                try returnedSnapshot.requireCurrent(at: source)
            }
            guard let original = item.original else { return }
            do {
                let placed = try FileExchange.moveBack(
                    original.url, path: FileExchange.fileSystemPath(original.url), original.snapshot,
                    to: name, at: destination, in: targetFolder, space: space, calls: calls, fault: fault)
                if let copied = placed.source {
                    // Both are complete, so the return has succeeded. Its caller reports what is left
                    // in a hidden folder, and the Trash may keep its item.
                    _ = FileExchange.remove(FileExchange.fileSystemPath(original.url), in: AT_FDCWD, ifSameAs: copied.descriptor)
                } else {
                    try placed.snapshot.requireCurrent(at: destination)
                }
            } catch {
                // Undo tries once to keep the state before it. A rollback keeps the item at its source.
                if isUndo, returnedSnapshot.matchesCurrent(at: source),
                   let placed = try? FileExchange.moveBack(
                       source, path: FileExchange.fileSystemPath(source), returnedSnapshot,
                       to: name, at: destination, in: targetFolder, space: space, calls: calls, fault: fault) {
                    if let copied = placed.source {
                        found.append(placed.snapshot.rootIdentity)
                        if (try? FileExchange.removeCopied(copied, at: source, returnedSnapshot)) != nil { found.removeFirst() }
                    }
                }
                throw error
            }
        } catch {
            throw notReturned(found + (item.original == nil ? [] : [originalIdentity]), [source] + item.places, after: error)
        }
    }

    /// The error if items did not get back. If all of them are found, it reports only where they are.
    /// Otherwise one of them can be at any of these places. An unknown item (nil) is never found.
    static func notReturned(_ items: [FileObjectIdentity?], _ places: [URL], after cause: Error) -> LocalCopyExecutionFailure {
        let found = places.filter { place in items.contains { $0?.matches(at: place) == true } }
        let areAllFound = items.allSatisfy { item in found.contains { item?.matches(at: $0) == true } }
        let paths = areAllFound ? found : places
        let known = cause as? LocalCopyExecutionFailure
        return LocalCopyExecutionFailure(
            FileManagerError.rollbackFailed(paths[0]), disposition: .rollbackFailed, affectedPaths: paths,
            uncertainPaths: paths.filter { PathOccupancy.check($0) != .occupied }
        ).addingAffectedPaths(known?.affectedPaths ?? [], uncertainPaths: known?.uncertainPaths ?? []).addingCause(cause)
    }

    private static func fileSystemName(_ url: URL) -> String { FileExchange.name(ofPath: FileExchange.fileSystemPath(url)) }
}

private extension MovedFileOperationItem {
    /// A copied file has its own identity and times.
    func with(_ snapshot: FileTreeSnapshot, name: String) -> Self {
        Self(source: source, destination: destination, snapshot: snapshot, folders: folders, name: name, original: original)
    }
}
