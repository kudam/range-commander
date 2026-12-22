import Foundation

/// Replaces and publishes items on volumes where the atomic call failed with ENOTSUP. HFS+ cannot
/// exchange two items. exFAT and FAT also have no exclusive rename and no hard links, so there a
/// file can take a free name safely only as a new, exclusively created copy.
///
/// Nothing here replaces or removes an item of another app. A name belongs to this operation only
/// while it leads to a file or folder that the operation holds open: FAT can give a new file the
/// inode and birth time of a removed one, but never while the removed one is still open.
enum FileExchange {
    /// Publishing can be cancelled. Returning an item cannot be cancelled or paused.
    enum Step: String { case publish, returnOriginal = "return", putBack }

    final class Directory {
        let url: URL
        let descriptor: Int32

        init(_ url: URL, expected: FileObjectIdentity?) throws {
            self.url = url
            let changed = FileManagerError.itemChangedSinceOperation(url)
            let (opened, code) = url.path.withCString {
                let opened = open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                return (opened, opened >= 0 ? 0 : errno)
            }
            descriptor = opened
            guard code == 0 else { throw FileManagerError.failedCheck(code, at: url, changed) }
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { throw FileManagerError.checkFailed(url, errno) }
            guard expected == nil || expected == FileObjectIdentity(info) else { throw changed }
        }

        /// Creates a hidden folder for one item that is set aside. Errors name that item.
        init(newIn parent: Directory, for item: URL) throws {
            let name = ".range-commander-recovery-\(UUID().uuidString)"
            url = parent.url.appendingPathComponent(name)
            guard mkdirat(parent.descriptor, name, 0o700) == 0 else { throw FileManagerError.writeFailed(item, errno) }
            descriptor = openat(parent.descriptor, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
            guard descriptor >= 0 else {
                let code = errno
                _ = unlinkat(parent.descriptor, name, AT_REMOVEDIR)
                throw FileManagerError.writeFailed(item, code)
            }
        }

        deinit { if descriptor >= 0 { close(descriptor) } }

        func identity() throws -> FileObjectIdentity {
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { throw FileManagerError.checkFailed(url, errno) }
            return FileObjectIdentity(info)
        }

        /// The path must still lead to this open folder.
        func requireCurrent() throws { _ = try Directory(url, expected: identity()) }

        /// The same item in the letter case that the volume stores.
        func stored(_ item: URL) throws -> URL {
            let name = name(of: item)
            let stored = listedName(of: name, identity: try FileObjectIdentity.capture(at: item), in: descriptor)
            return stored == name ? item : item.deletingLastPathComponent().appendingPathComponent(stored)
        }

        func requireUnchangedAndEmpty(in parent: Directory, for item: URL, orThrow finding: Error) throws {
            try requireLeads(name(of: url), in: parent.descriptor, to: descriptor, at: item, orThrow: finding)
            try requireEmpty(descriptor, at: item, orThrow: finding)
        }

        /// Returns false if the folder, and so maybe an item in it, can still exist.
        @discardableResult
        func removeIfEmpty(in parent: Directory) -> Bool {
            leads(name(of: url), in: parent.descriptor, to: descriptor)
                && unlinkat(parent.descriptor, name(of: url), AT_REMOVEDIR) == 0
        }

        /// The same, but only after a listing shows that nothing is left, not even a "._" file.
        func removeIfListedEmpty(in parent: Directory) -> Bool { isEmpty(descriptor) && removeIfEmpty(in: parent) }
    }

    /// exFAT and FAT give an empty file a new inode whenever it is renamed. The open file proves
    /// that a path still leads to the same one. Without this proof, a new inode means a new file.
    final class EmptyFile {
        private let descriptor: Int32
        private let identity: FileObjectIdentity

        init?(at url: URL, identity: FileObjectIdentity?) {
            var info = stat()
            guard let identity, identity.kind == mode_t(S_IFREG),
                  lstat(url.path, &info) == 0, FileObjectIdentity(info) == identity, info.st_size == 0 else { return nil }
            self.identity = identity
            descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
            guard fstat(descriptor, &info) == 0, FileObjectIdentity(info) == identity, info.st_size == 0 else { return nil }
        }

        deinit { if descriptor >= 0 { close(descriptor) } }

        /// Returns the new identity only if nothing but the inode has changed.
        func newIdentity(at url: URL) -> FileObjectIdentity? {
            var info = stat()
            guard fstat(descriptor, &info) == 0, info.st_size == 0, info.st_ino != identity.inode,
                  leads(url.path, in: AT_FDCWD, to: descriptor) else { return nil }
            let current = FileObjectIdentity(info)
            return current == identity.withInode(of: current) ? current : nil
        }

        func snapshot(_ snapshot: FileTreeSnapshot, movedTo url: URL) -> FileTreeSnapshot? {
            guard newIdentity(at: url) != nil, let current = snapshot.withNewRootInode(at: url),
                  current.rootIdentity == newIdentity(at: url) else { return nil }
            return current
        }
    }

    /// An item moved into its own hidden folder. `originalName` is its previous name in the letter
    /// case that the volume stores and in the Unicode form that it accepted.
    struct Aside {
        let folder: Directory
        let name: String
        let originalName: String
        let isExclusive: Bool
        var snapshot: FileTreeSnapshot

        var url: URL { folder.url.appendingPathComponent(name) }

        /// The places where the item can be now. A missing name counts only on a volume that still answers.
        func possiblePaths(or destination: URL) -> [URL] {
            var info = stat()
            let isGone = fstatat(folder.descriptor, name, &info, AT_SYMLINK_NOFOLLOW) != 0 && errno == ENOENT
                && fstat(folder.descriptor, &info) == 0
            return isGone ? [destination] : [url, destination]
        }
    }

    // MARK: Replace and its rollback or Undo

    /// Sets the original aside and publishes the prepared item. If that fails, the original is
    /// returned. `discardStaged` frees the space that a copy of the original may need.
    /// The quarantine belongs only to the new item, never to the original.
    /// A move publishes its only source, see `place`. The returned source of a copied file still exists.
    static func replace(
        _ destination: URL, _ originalSnapshot: FileTreeSnapshot, with staged: URL, _ stagedSnapshot: FileTreeSnapshot,
        isMove: Bool = false, expectedParent: FileObjectIdentity?, quarantine: FileQuarantine?, calls: FileOperationCalls,
        fault: FileOperationFault?, discardStaged: () -> Void
    ) throws -> (published: FileTreeSnapshot, source: OpenFile?, original: Aside) {
        try Task.checkCancellation()
        let parent = try Directory(destination.deletingLastPathComponent(), expected: expectedParent)
        let original = try setAside(destination, originalSnapshot, as: name(ofPath: fileSystemPath(destination)),
                                    in: parent, replacedBy: stagedSnapshot, event: "originalSetAside",
                                    record: calls.replacedOriginals, calls: calls, fault: fault)
        do {
            let placed = try place(staged.path, in: AT_FDCWD, from: staged, stagedSnapshot, to: original.originalName,
                                   at: destination, in: parent, exclusively: original.isExclusive, quarantine: quarantine,
                                   step: .publish, isMove: isMove, calls: calls, fault: fault)
            return (placed.snapshot, placed.source, original)
        } catch let cause {
            discardStaged()
            let leftovers: [URL]
            do {
                leftovers = try putBack(original, to: destination, in: parent, step: .returnOriginal, calls: calls, fault: fault)
            } catch {
                throw notRestored(original.possiblePaths(or: destination), after: cause)
            }
            throw leftovers.reduce(cause) { leftBehind($1, after: $0) }
        }
    }

    /// Publishes a prepared item at a free name after its exclusive rename failed with ENOTSUP.
    /// A copied file leaves the prepared one, which the caller removes. A move publishes its only source.
    static func publish(
        _ staged: URL, _ snapshot: FileTreeSnapshot, to destination: URL, in parent: Directory, isMove: Bool = false,
        quarantine: FileQuarantine?, calls: FileOperationCalls, fault: FileOperationFault?
    ) throws -> (published: FileTreeSnapshot, source: OpenFile?) {
        let placed = try place(staged.path, in: AT_FDCWD, from: staged, snapshot, to: name(of: destination),
                               at: destination, in: parent, exclusively: false, quarantine: quarantine,
                               step: .publish, isMove: isMove, calls: calls, fault: fault)
        return (placed.snapshot, placed.source)
    }

    /// Returns a moved item or its original to a free name. The returned source of a copied file still
    /// exists. `space` is the size of the largest file that the whole return can copy. `path` is the
    /// exact path of the item. FAT may move or remove it only by the form that created its name.
    static func moveBack(
        _ item: URL, path: String, _ snapshot: FileTreeSnapshot, to newName: String, at destination: URL,
        in parent: Directory, space: Int64, calls: FileOperationCalls, fault: FileOperationFault?
    ) throws -> (snapshot: FileTreeSnapshot, source: OpenFile?) {
        let code = calls.renameExclusively(AT_FDCWD, path, parent.descriptor, newName)
        if code == 0 { return (snapshot, nil) }
        guard code == ENOTSUP else { throw placementError(code, destination, from: item, isKnown: true) }
        guard isFileOrFolder(snapshot) else { throw FileManagerError.moveFailed(item, ENOTSUP) }
        try requireFreeSpace(space, in: parent, for: item)
        return try place(path, in: AT_FDCWD, from: item, snapshot, to: newName, at: destination, in: parent,
                         exclusively: false, quarantine: nil, step: .returnOriginal, calls: calls, fault: fault)
    }

    /// Finishes a move that had to copy a file. It removes the source only if nothing has changed it
    /// since it was opened for the copy.
    static func removeCopied(_ source: OpenFile, at item: URL, _ snapshot: FileTreeSnapshot) throws {
        let changed = FileManagerError.itemChangedSinceOperation(item)
        try snapshot.requireCurrent(at: item)
        var info = stat()
        guard fstat(source.descriptor, &info) == 0 else { throw FileManagerError.readFailed(item, errno) }
        guard let copied = source.copied, isSame(copied.info, info) else { throw changed }
        if remove(copied.path, in: AT_FDCWD, ifSameAs: source.descriptor) { return }
        let code = errno
        try requireLeads(copied.path, in: AT_FDCWD, to: source.descriptor, at: item, orThrow: changed)
        throw FileManagerError.moveFailed(item, code)
    }

    /// Returns the original of a finished Replace and then removes the verified copy.
    static func restore(
        _ original: URL, _ originalSnapshot: FileTreeSnapshot, isTrashed: Bool, over destination: URL,
        _ snapshot: FileTreeSnapshot, expectedParent: FileObjectIdentity?, calls: FileOperationCalls,
        fault: FileOperationFault?, removeCopy: ((Aside) throws -> Void)? = nil
    ) throws {
        let listsFolders = removeCopy != nil
        let parent = try Directory(destination.deletingLastPathComponent(), expected: expectedParent)
        let copy: Aside
        do {
            // A fixed ASCII name, because exFAT removes an item only by the form that created its name.
            copy = try setAside(destination, snapshot, as: "copy", in: parent, replacedBy: originalSnapshot,
                                event: "copySetAside", listsFolders: listsFolders, calls: calls, fault: fault)
        } catch let failure as LocalCopyExecutionFailure {
            // It only knows where the copy can be. The original has not moved yet.
            throw failure.addingAffectedPaths([original])
        }
        let path = fileSystemPath(original)
        let source: OpenFile?
        do {
            let placed = try place(path, in: AT_FDCWD, from: original, originalSnapshot, to: copy.originalName,
                                   at: destination, in: parent, exclusively: copy.isExclusive, quarantine: nil,
                                   step: .returnOriginal, calls: calls, fault: fault)
            source = placed.source
            if source == nil { try verifyMoved(placed.snapshot, to: destination, step: .returnOriginal, from: original, fault) }
        } catch let cause {
            // After a move the original can already be at the destination, where another app changed it.
            let originalPaths = originalSnapshot.rootIdentity?.matches(at: original) == true ? [original] : [original, destination]
            let copyPaths: [URL]
            do {
                copyPaths = try putBack(copy, to: destination, in: parent, step: .putBack,
                                        listsFolders: listsFolders, calls: calls, fault: fault)
            } catch {
                copyPaths = copy.possiblePaths(or: destination)
            }
            throw notRestored(originalPaths + copyPaths, after: cause)
        }
        var leftovers: [URL] = []
        var removalCause: Error?
        if let removeCopy {
            var isCopyRemoved = false
            do {
                try removeCopy(copy)
                isCopyRemoved = copy.folder.removeIfListedEmpty(in: parent)
            } catch {
                removalCause = error
            }
            if !isCopyRemoved {
                leftovers.append(FileOperationEngine.isAbsentWithoutFollowingSymlinks(copy.url) ? copy.folder.url : copy.url)
            }
        } else {
            let isCopyRemoved = copy.snapshot.matchesCurrent(at: copy.url)
                && (try? FileManager.default.removeItem(at: copy.url)) != nil && copy.folder.removeIfEmpty(in: parent)
            if !isCopyRemoved {
                leftovers.append(FileOperationEngine.isAbsentWithoutFollowingSymlinks(copy.url) ? copy.folder.url : copy.url)
            }
        }
        if let source, !remove(path, in: AT_FDCWD, ifSameAs: source.descriptor), !isTrashed { leftovers.append(original) }
        if removeCopy == nil {
            let folder = original.deletingLastPathComponent()
            if folder.lastPathComponent.hasPrefix(".range-commander-recovery-") { _ = folder.path.withCString { rmdir($0) } }
        }
        guard leftovers.isEmpty else { throw notRestored(leftovers, after: removalCause) }
    }

    /// Moves an item into a new hidden folder and verifies what really moved there. Only an original
    /// that is being replaced has a `record`, not a copy that makes room for a returning original.
    private static func setAside(
        _ item: URL, _ snapshot: FileTreeSnapshot, as newName: String, in parent: Directory,
        replacedBy replacement: FileTreeSnapshot, event: String, listsFolders: Bool = false,
        record: ReplacedOriginalsRecord? = nil, calls: FileOperationCalls, fault: FileOperationFault?
    ) throws -> Aside {
        let emptyFile = EmptyFile(at: item, identity: snapshot.rootIdentity)
        let folder = try Directory(newIn: parent, for: item)
        var itemName = name(of: item)
        var originalName = listedName(of: itemName, identity: snapshot.rootIdentity, in: parent.descriptor)
        var isExclusive = true
        do {
            if let record {
                try record.add(item, snapshot, as: newName, in: folder.url, folder.identity())
                try snapshot.requireCurrent(at: item)
            }
            var code = calls.renameExclusively(parent.descriptor, itemName, folder.descriptor, newName)
            if code == ENOTSUP {
                isExclusive = false
                // A symbolic link could not be returned here without the risk of replacing something.
                guard isFileOrFolder(snapshot), isFileOrFolder(replacement) else {
                    throw FileManagerError.moveFailed(item, ENOTSUP)
                }
                try requireNoOrdinaryAttributeFile(for: itemName, in: parent.descriptor, at: item)
                try requireFreeSpace(max(snapshot.rootFileSize, replacement.rootFileSize), in: parent, for: item)
                try snapshot.requireCurrent(at: item)
                try folder.requireUnchangedAndEmpty(
                    in: parent, for: item, orThrow: FileManagerError.itemChangedSinceOperation(item))
                code = rename(itemName, in: parent.descriptor, to: newName, in: folder.descriptor)
                if code == ENOENT, snapshot.rootIdentity?.matches(at: item) == true {
                    // FAT renames an item only by the form that created its name.
                    itemName = otherUnicodeForm(of: itemName)
                    originalName = otherUnicodeForm(of: originalName)
                    code = rename(itemName, in: parent.descriptor, to: newName, in: folder.descriptor)
                }
            }
            guard code == 0 else { throw FileManagerError.moveFailed(item, code) }
        } catch {
            // Only removing the empty folder proves that nothing was moved into it.
            let removed = listsFolders ? folder.removeIfListedEmpty(in: parent) : folder.removeIfEmpty(in: parent)
            guard removed else {
                throw notRestored([folder.url.appendingPathComponent(newName), item], after: error)
            }
            throw error
        }
        var aside = Aside(folder: folder, name: newName, originalName: originalName, isExclusive: isExclusive, snapshot: snapshot)
        do {
            try fault?(event, item, aside.url)
            do { try snapshot.requireCurrent(at: aside.url, reportedAs: item) } catch {
                guard let moved = emptyFile?.snapshot(snapshot, movedTo: aside.url) else { throw error }
                aside.snapshot = moved
            }
            return aside
        } catch {
            // Another app changed or replaced the item just before it moved.
            guard isExclusive,
                  calls.renameExclusively(folder.descriptor, newName, parent.descriptor, originalName) == 0 else {
                throw notRestored(aside.possiblePaths(or: item), after: error)
            }
            _ = listsFolders ? folder.removeIfListedEmpty(in: parent) : folder.removeIfEmpty(in: parent)
            throw error
        }
    }

    /// Returns a set-aside item to its free previous name. The result lists what could not be removed.
    private static func putBack(_ aside: Aside, to destination: URL, in parent: Directory, step: Step,
                                listsFolders: Bool = false, calls: FileOperationCalls, fault: FileOperationFault?) throws -> [URL] {
        let placed = try place(aside.name, in: aside.folder.descriptor, from: aside.url, aside.snapshot,
                               to: aside.originalName, at: destination, in: parent,
                               exclusively: aside.isExclusive, quarantine: nil,
                               step: step, calls: calls, fault: fault)
        if let source = placed.source {
            guard remove(aside.name, in: aside.folder.descriptor, ifSameAs: source.descriptor) else { return [aside.url] }
        } else {
            try verifyMoved(placed.snapshot, to: destination, step: step, from: aside.url, fault)
        }
        let removed = listsFolders ? aside.folder.removeIfListedEmpty(in: parent) : aside.folder.removeIfEmpty(in: parent)
        return removed ? [] : [aside.folder.url]
    }

    private static func verifyMoved(_ snapshot: FileTreeSnapshot, to destination: URL, step: Step, from item: URL,
                                    _ fault: FileOperationFault?) throws {
        try fault?(step.rawValue + "Placed", item, destination)
        try snapshot.requireCurrent(at: destination)
    }

    // MARK: Taking a free name

    final class OpenFile {
        let descriptor: Int32
        /// The path of a copied file and its state just before it was copied.
        fileprivate var copied: (path: String, info: stat)?
        init(_ descriptor: Int32) { self.descriptor = descriptor }
        deinit { if descriptor >= 0 { close(descriptor) } }
    }

    /// Puts an item at a name that must be free. A moved item keeps its snapshot and the caller
    /// verifies it. A copied file is already verified, and its open `source` still exists.
    /// The caller of a move removes that source, so its copy needs all its attributes.
    private static func place(
        _ path: String, in folder: Int32, from item: URL, _ snapshot: FileTreeSnapshot, to newName: String,
        at destination: URL, in parent: Directory, exclusively: Bool, quarantine: FileQuarantine?, step: Step,
        isMove: Bool = false, calls: FileOperationCalls, fault: FileOperationFault?
    ) throws -> (snapshot: FileTreeSnapshot, source: OpenFile?) {
        // The hidden prepared item has no name that the user knows.
        let isKnown = isMove || step != .publish
        try fault?(step.rawValue + "Starting", item, destination)
        if step == .publish { try Task.checkCancellation() }
        if exclusively {
            let code = calls.renameExclusively(folder, path, parent.descriptor, newName)
            guard code == 0 else { throw placementError(code, destination, from: item, isKnown: isKnown) }
            return (snapshot, nil)
        }
        try requireNoOrdinaryAttributeFile(for: newName, in: parent.descriptor, at: destination)
        if snapshot.rootIdentity?.kind == mode_t(S_IFDIR) {
            try moveDirectory(path, in: folder, from: item, to: newName, at: destination, in: parent,
                              listsFolders: isMove || quarantine != nil, step: step, isKnown: isKnown, fault: fault)
            return (snapshot, nil)
        }
        let reported = isKnown ? item : destination
        let changed = FileManagerError.itemChangedSinceOperation(item)
        let opened = openat(folder, path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        let code = opened >= 0 ? 0 : errno
        let source = OpenFile(opened)
        guard code == 0 else {
            throw FileManagerError.isFinding(code) ? changed : FileManagerError.readFailed(reported, code)
        }
        var info = stat()
        guard fstat(source.descriptor, &info) == 0 else { throw FileManagerError.readFailed(reported, errno) }
        guard FileObjectIdentity(info) == snapshot.rootIdentity else { throw changed }
        source.copied = (path, info)
        try snapshot.requireCurrent(at: item, reportedAs: isKnown ? nil : destination)
        // Published attributes are optional, as in every other copy. A moved item or a returned
        // original needs all of them.
        do {
            let published = try copyFile(source.descriptor, from: item, to: newName, in: parent.descriptor, at: destination,
                                         requiresAttributes: isKnown || info.st_size == 0, quarantine: quarantine,
                                         step: step, fault: fault)
            return (published, source)
        } catch FileManagerError.readFailed(_, let code) where isMove {
            throw FileManagerError.readFailed(item, code)
        } catch FileManagerError.copyFailed(_, let code) where isMove {
            throw FileManagerError.copyFailed(item, code)
        }
    }

    /// A rename can replace an empty folder but never a file or a folder with contents, so it goes
    /// over our own new folder. Only another app's empty folder could be lost, after the last check.
    private static func moveDirectory(
        _ path: String, in folder: Int32, from item: URL, to newName: String, at destination: URL,
        in parent: Directory, listsFolders: Bool, step: Step, isKnown: Bool, fault: FileOperationFault?
    ) throws {
        guard mkdirat(parent.descriptor, newName, 0o700) == 0 else { throw placementError(errno, destination) }
        let opened = openat(parent.descriptor, newName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        let openError = opened >= 0 ? 0 : errno
        let created = OpenFile(opened)
        do {
            try fault?(step.rawValue + "Copying", item, destination)
            // Another item at this name, or anything in our folder, is a collision.
            let occupied = FileManagerError.destinationExists(destination)
            guard openError == 0 else { throw FileManagerError.failedCheck(openError, at: destination, occupied) }
            try requireLeads(newName, in: parent.descriptor, to: created.descriptor, at: destination, orThrow: occupied)
            try requireEmpty(created.descriptor, at: destination, orThrow: occupied)
            let code = rename(path, in: folder, to: newName, in: parent.descriptor)
            guard code == 0 else { throw placementError(code, destination, from: item, isKnown: isKnown) }
        } catch {
            if leads(newName, in: parent.descriptor, to: created.descriptor),
               !listsFolders || isEmpty(created.descriptor) {
                _ = unlinkat(parent.descriptor, newName, AT_REMOVEDIR)
            }
            throw error
        }
    }

    /// Copies a complete open file to a free name. It returns only after the new file is verified.
    /// After a failure it removes the new file, or reports its path if that is not certain.
    /// With a quarantine, the new file never has any contents without one. `fcopyfile` changes the
    /// value, but it keeps its flags and identifier, and the exact value is set again after it.
    static func copyFile(
        _ source: Int32, from item: URL, to newName: String, in directory: Int32, at destination: URL,
        requiresAttributes: Bool, quarantine: FileQuarantine?, step: Step, fault: FileOperationFault?
    ) throws -> FileTreeSnapshot {
        // A hidden prepared item or download has no name that the user knows.
        let reported = step == .publish ? destination : item
        func writeFailure(_ code: Int32) -> Error { FileManagerError.writeFailed(destination, code) }
        var sourceInfo = stat()
        guard fstat(source, &sourceInfo) == 0, lseek(source, 0, SEEK_SET) == 0 else {
            throw FileManagerError.readFailed(reported, errno)
        }
        let created = openat(directory, newName, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC,
                             mode_t(sourceInfo.st_mode & 0o777))
        guard created >= 0 else {
            let code = errno
            throw code == EEXIST ? FileManagerError.destinationExists(destination) : writeFailure(code)
        }
        let snapshot: FileTreeSnapshot
        do {
            _ = try quarantine?.mark(created, destination.path)
            try FileOperationEngine.copyContents(
                from: source, to: created, requiresAttributes: requiresAttributes, isCancellable: step == .publish,
                failure: { FileManagerError.copying(reported, to: destination, $0) }
            ) { _ in try fault?(step.rawValue + "Copying", item, destination) }
            let isMarked = try quarantine?.mark(created, destination.path)
            try fault?(step.rawValue + "Placed", item, destination)
            if step == .publish { try Task.checkCancellation() }
            // After a volume is disconnected, fsync can still succeed. Only fstat reports it.
            var info = stat(), found = stat(), finalSource = stat()
            guard fsync(created) == 0, fstat(created, &info) == 0 else { throw writeFailure(errno) }
            guard fstat(source, &finalSource) == 0 else { throw FileManagerError.readFailed(reported, errno) }
            snapshot = try FileTreeSnapshot.capture(at: destination)
            let changed = FileManagerError.itemChangedSinceOperation(destination)
            guard info.st_size == sourceInfo.st_size, isSame(sourceInfo, finalSource),
                  snapshot.rootIdentity == FileObjectIdentity(info) else { throw changed }
            try requireLeads(newName, in: directory, to: created, at: destination, orThrow: changed)
            let code = lstat(destination.path, &found) == 0 ? 0 : errno
            guard code == 0 else { throw FileManagerError.failedCheck(code, at: destination, changed) }
            guard isSame(info, found) else { throw changed }
            if isMarked == true { try quarantine?.verify(created, destination.path) }
        } catch {
            // The file stays open until here. See the comment at the top.
            let isRemoved = remove(newName, in: directory, ifSameAs: created, unlocking: true)
            close(created)
            throw isRemoved ? error : leftBehind(destination, after: error)
        }
        guard close(created) == 0 else { throw leftBehind(destination, after: writeFailure(errno)) }
        return snapshot
    }

    /// Publishes a complete download from its open hidden file. It never replaces anything,
    /// including a dangling symlink. The caller removes the hidden file. It is marked here, after
    /// its last byte and before it gets its final name.
    static func publishDownload(_ descriptor: Int32, named temporaryName: String, in directory: Int32,
                                to destination: URL, quarantine: FileQuarantine, hook: FileOperationFault?) async throws {
        let newName = name(of: destination)
        _ = try quarantine.mark(descriptor, destination.path)
        guard fsync(descriptor) == 0 else { throw FileManagerError.writeFailed(destination, errno) }
        try requireLeads(temporaryName, in: directory, to: descriptor, at: destination,
                         orThrow: FileManagerError.itemChangedSinceOperation(destination))
        let code = linkat(directory, temporaryName, directory, newName, 0) == 0 ? 0 : errno
        if code == 0 { return }
        guard code == ENOTSUP else {
            throw code == EEXIST ? FileManagerError.destinationExists(destination)
                : FileManagerError.writeFailed(destination, code)
        }
        // This can take long, so it must not block an actor.
        let worker = Task.detached(priority: .userInitiated) {
            try hook?(Step.publish.rawValue + "Starting", destination, destination)
            try requireNoOrdinaryAttributeFile(for: newName, in: directory, at: destination)
            _ = try copyFile(descriptor, from: destination, to: newName, in: directory, at: destination,
                             requiresAttributes: false, quarantine: quarantine, step: .publish, fault: hook)
        }
        try await withTaskCancellationHandler { try await worker.value } onCancel: { worker.cancel() }
    }

    /// Reports an item that could not be safely removed. This must not look like a plain cancellation.
    static func leftBehind(_ url: URL, after error: Error) -> LocalCopyExecutionFailure {
        if let failure = error as? LocalCopyExecutionFailure { return failure.addingAffectedPaths([url]) }
        let isCancellation = error is CancellationError || (error as? FTPConnectionError) == .cancelled
        return LocalCopyExecutionFailure(isCancellation ? FileManagerError.rollbackFailed(url) : error,
                                         disposition: .partialUncertain, affectedPaths: [url])
    }

    /// Removes a file only while its name leads to the open `descriptor`. A missing name proves
    /// nothing: the file may have been moved, or its volume disconnected.
    static func remove(_ path: String, in directory: Int32, ifSameAs descriptor: Int32, unlocking: Bool = false) -> Bool {
        guard leads(path, in: directory, to: descriptor) else { return false }
        if unlinkat(directory, path, 0) == 0 { return true }
        // The new file may have a lock or an access list from its source.
        guard unlocking, errno == EPERM || errno == EACCES else { return false }
        FileOperationEngine.unlock(descriptor, isDirectory: false)
        return leads(path, in: directory, to: descriptor) && unlinkat(directory, path, 0) == 0
    }

    // MARK: Checks

    /// Without an exclusive rename, nothing else can take a free name safely.
    static func isFileOrFolder(_ snapshot: FileTreeSnapshot) -> Bool {
        [mode_t(S_IFREG), mode_t(S_IFDIR)].contains(snapshot.rootIdentity?.kind)
    }

    private static func notRestored(_ paths: [URL], after cause: Error? = nil) -> LocalCopyExecutionFailure {
        let failure = LocalCopyExecutionFailure(
            FileManagerError.rollbackFailed(paths[0]), disposition: .rollbackFailed, affectedPaths: paths)
        return cause.map(failure.addingCause) ?? failure
    }

    /// A known item moves from another folder, so its rename does not tell which side failed.
    private static func placementError(_ code: Int32, _ destination: URL, from item: URL, isKnown: Bool) -> Error {
        let error = placementError(code, destination)
        if isKnown, case .writeFailed = error { return FileManagerError.moveFailed(item, code) }
        return error
    }

    private static func placementError(_ code: Int32, _ destination: URL) -> FileManagerError {
        [EEXIST, ENOTEMPTY, ENOTDIR].contains(code) ? .destinationExists(destination) : .writeFailed(destination, code)
    }

    private static func isSame(_ first: stat, _ second: stat) -> Bool {
        FileObjectIdentity(first) == FileObjectIdentity(second)
            && first.st_mode == second.st_mode && first.st_size == second.st_size
            && first.st_mtimespec.tv_sec == second.st_mtimespec.tv_sec && first.st_mtimespec.tv_nsec == second.st_mtimespec.tv_nsec
            && first.st_ctimespec.tv_sec == second.st_ctimespec.tv_sec && first.st_ctimespec.tv_nsec == second.st_ctimespec.tv_nsec
    }

    fileprivate static func leads(_ path: String, in directory: Int32, to descriptor: Int32) -> Bool {
        checkLeads(path, in: directory, to: descriptor).result
    }

    static func requireLeads(_ path: String, in directory: Int32, to descriptor: Int32,
                             at item: URL, orThrow finding: Error) throws {
        try require(checkLeads(path, in: directory, to: descriptor), at: item, orThrow: finding)
    }

    static func isEmpty(_ directory: Int32) -> Bool { checkEmpty(directory).result }

    private static func requireEmpty(_ directory: Int32, at item: URL, orThrow finding: Error) throws {
        try require(checkEmpty(directory), at: item, orThrow: finding)
    }

    /// The code is zero, or errno if the check could not be done.
    private typealias Check = (result: Bool, code: Int32)

    private static func require(_ check: Check, at item: URL, orThrow finding: Error) throws {
        guard check.code == 0 else { throw FileManagerError.failedCheck(check.code, at: item, finding) }
        guard check.result else { throw finding }
    }

    private static func checkLeads(_ path: String, in directory: Int32, to descriptor: Int32) -> Check {
        var opened = stat(), found = stat()
        guard fstat(descriptor, &opened) == 0 else { return (false, errno) }
        guard fstatat(directory, path, &found, AT_SYMLINK_NOFOLLOW) == 0 else { return (false, errno) }
        return (isSame(opened, found), 0)
    }

    private static func checkEmpty(_ directory: Int32) -> Check {
        let copy = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0 else { return (false, errno) }
        guard let stream = fdopendir(copy) else {
            let code = errno
            close(copy)
            return (false, code)
        }
        defer { closedir(stream) }
        errno = 0
        while let entry = readdir(stream) {
            // Only "." and ".." have names of one or two dots.
            let isDots = entry.pointee.d_name.0 == 0x2E
                && (entry.pointee.d_namlen == 1 || (entry.pointee.d_namlen == 2 && entry.pointee.d_name.1 == 0x2E))
            if !isDots { return (false, 0) }
        }
        let code = errno
        return (code == 0, code)
    }

    /// When exFAT or FAT stores attributes of an item, it can overwrite an ordinary file "._name".
    static func requireNoOrdinaryAttributeFile(for name: String, in directory: Int32, at item: URL) throws {
        let attributeName = "._" + name
        var info = stat()
        guard fstatat(directory, attributeName, &info, AT_SYMLINK_NOFOLLOW) == 0 else {
            let code = errno
            if code == ENOENT || code == ENAMETOOLONG { return }
            // For example, the volume was disconnected. This is not a name collision.
            throw FileManagerError.checkFailed(item, code)
        }
        let file = OpenFile(openat(directory, attributeName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
        var header = [UInt8](repeating: 0, count: 4)
        guard fstat(file.descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG,
              read(file.descriptor, &header, 4) == 4, header == [0x00, 0x05, 0x16, 0x07] else {
            throw FileManagerError.destinationExists(item.deletingLastPathComponent().appendingPathComponent(attributeName))
        }
    }

    /// Publishing needs space for a second copy of the new file. Returning the original needs
    /// space for a copy of it, after the unfinished new file and the prepared one are removed.
    static func requireFreeSpace(_ bytes: Int64, in directory: Directory, for item: URL) throws {
        var volume = statfs()
        guard fstatfs(directory.descriptor, &volume) == 0 else { throw FileManagerError.checkFailed(item, errno) }
        // A network volume can report any number.
        let free = volume.f_bavail.multipliedReportingOverflow(by: UInt64(volume.f_bsize))
        guard free.overflow || free.partialValue >= UInt64(bytes) + 1_024 * 1_024 else {
            throw FileManagerError.writeFailed(item, ENOSPC)
        }
    }

    private static func rename(_ path: String, in folder: Int32, to newName: String, in directory: Int32) -> Int32 {
        renameatx_np(folder, path, directory, newName, 0) == 0 ? 0 : errno
    }

    // Swift strings passed to these system calls keep their exact bytes.
    fileprivate static func name(of url: URL) -> String { name(ofPath: url.path) }
    static func name(ofPath path: String) -> String { (path as NSString).lastPathComponent }

    /// The form that Foundation uses, so that the Trash finds an item with this name.
    static func fileSystemPath(_ url: URL) -> String {
        url.withUnsafeFileSystemRepresentation { $0.map { String(cString: $0) } } ?? url.path
    }

    /// The name in the letter case that the volume stores. On exFAT and FAT only a listing has it:
    /// other calls can return the name that was used to find the item. Canonically equal names stay
    /// as they are, because a listing can change the Unicode form.
    private static func listedName(of name: String, identity: FileObjectIdentity?, in directory: Int32) -> String {
        let copy = openat(directory, ".", O_RDONLY | O_DIRECTORY | O_CLOEXEC)
        guard copy >= 0 else { return name }
        guard let stream = fdopendir(copy) else { close(copy); return name }
        defer { closedir(stream) }
        var result = name
        while let entry = readdir(stream) {
            let listed = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            if listed == name { return name }
            var info = stat()
            if listed.compare(name, options: .caseInsensitive) == .orderedSame,
               fstatat(directory, listed, &info, AT_SYMLINK_NOFOLLOW) == 0, FileObjectIdentity(info) == identity {
                result = listed
            }
        }
        return result
    }

    static func otherUnicodeForm(of name: String) -> String {
        let decomposed = name.decomposedStringWithCanonicalMapping
        return decomposed.utf8.elementsEqual(name.utf8) ? name.precomposedStringWithCanonicalMapping : decomposed
    }
}
