import Foundation

struct CopiedFileOperationItem: Sendable {
    let destination: URL
    let snapshot: FileTreeSnapshot
    var original: URL? = nil
    var originalSnapshot: FileTreeSnapshot? = nil
    var originalIsTrashed = false
}

struct MovedFileOperationItem: Sendable {
    /// What Replace put aside.
    struct Original: Sendable {
        var url: URL
        var snapshot: FileTreeSnapshot
        var isTrashed = false
        /// It was exchanged with the source, so it has to be returned in the same way.
        var isExchanged = false
    }

    var source: URL
    var destination: URL
    let snapshot: FileTreeSnapshot
    /// Set if the destination was occupied, so this is Replace or Keep Both.
    var folders: (source: FileObjectIdentity, target: FileObjectIdentity)?
    /// The exact name that it got, unless it was exchanged. The original had the same one.
    /// A URL could change its Unicode form.
    var name: String?
    var original: Original?
    /// True if the item was copied across volumes.
    var isVolumeMove = false

    var entryCount: Int { snapshot.entryCount + (original?.snapshot.entryCount ?? 0) }
    /// Where the item and its original are after the move.
    var places: [URL] { [destination] + (original.map { [$0.url] } ?? []) }
}

enum FileOperationReceipt: Sendable {
    case copy([CopiedFileOperationItem], results: [CopyItemResult])
    case folderCopy(FolderCopyReceipt)
    case move([MovedFileOperationItem], results: [CopyItemResult])
}

typealias FileOperationFault = @Sendable (String, URL, URL) throws -> Void

/// System calls that tests replace. The defaults are the real ones.
struct FileOperationCalls: Sendable {
    /// Where mirror journals and records of replaced originals are kept; nil means the app's own
    /// store. Tests use their own folder.
    var mirrorJournalDirectory: URL? = nil
    /// The record of the running batch. Only `copy` and `move` set it, so Undo has none.
    var replacedOriginals: ReplacedOriginalsRecord? = nil
    /// Returns zero or errno.
    var swap: @Sendable (URL, URL) -> Int32 = { FileOperationEngine.swap($0, $1) }
    /// Renames a path in one open folder to a name in another one, and never replaces anything.
    /// Returns zero or errno.
    var renameExclusively: @Sendable (Int32, String, Int32, String) -> Int32 = {
        renameatx_np($0, $1, $2, $3, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
    }
    /// Renames a path in one open folder to a name in another one, without flags.
    /// Returns zero or errno.
    var rename: @Sendable (Int32, String, Int32, String) -> Int32 = {
        renameatx_np($0, $1, $2, $3, 0) == 0 ? 0 : errno
    }
    /// Clones an open file to a name in an open folder. Returns zero or errno. Without CLONE_NOFOLLOW
    /// it would follow a broken link at that name and create its target.
    var clone: @Sendable (Int32, Int32, String) -> Int32 = {
        fclonefileat($0, $1, $2, UInt32(CLONE_NOFOLLOW | CLONE_ACL)) == 0 ? 0 : errno
    }
    var trash: @Sendable (URL) throws -> URL? = { item in
        var trashed: NSURL?
        try FileManager.default.trashItem(at: item, resultingItemURL: &trashed)
        return trashed as URL?
    }
    /// Removes a name in an open folder. The flags are zero, or AT_REMOVEDIR for a folder.
    /// Returns zero or errno. Only a move to another volume uses this and `flush`.
    var remove: @Sendable (Int32, String, Int32) -> Int32 = { unlinkat($0, $1, $2) == 0 ? 0 : errno }
    /// Writes an open file or folder to its disk. With true, the disk also writes its own cache.
    /// Returns zero or errno.
    var flush: @Sendable (Int32, Bool) -> Int32 = {
        ($1 ? fcntl($0, F_FULLFSYNC) : fsync($0)) == -1 ? errno : 0
    }
    /// Called for every source that `validateIdentityBoundPaths` checks. Only tests set it, to count them.
    var sourceChecked: (@Sendable (URL) -> Void)? = nil

    /// The calls of one batch that can replace items in `target`.
    func recordingOriginals(in target: URL) -> Self {
        var calls = self
        calls.replacedOriginals = ReplacedOriginalsRecord(target: target, directory: mirrorJournalDirectory)
        return calls
    }
}

/// Why a status callback stopped `copyfile`. The first reason wins. `copyfile` may change errno
/// after a stop, so neither that errno nor a later cancellation may replace the reason.
private final class CopyfileStop {
    private(set) var reason: Error?

    func stop(_ error: Error) -> Int32 {
        if reason == nil { reason = error }
        return COPYFILE_QUIT
    }
}

/// Asks `copyContents` to keep the holes of a sparse file where that is safe.
struct SparseCopy {
    /// The planned size. Progress never reports more, because the file may have grown since then.
    let size: Int64
    let readFailure: (Int32) -> Error
}

/// A sparse copy can also use the last free space of an APFS volume, which an ordinary copy leaves
/// there. Then nothing on the volume can be deleted. So a sparse copy needs room for the complete
/// file and a reserve, and it stops before other writes use up the reserve.
private final class SparseCopyMonitor {
    private let destination: Int32
    private let size: Int64
    private var checked: Int64?
    private var reported: Int64 = 0

    /// Returns nil if the copy must be an ordinary one.
    init?(_ copy: SparseCopy, from source: Int32, to destination: Int32) throws {
        var info = stat()
        guard fstat(source, &info) == 0, info.st_flags & UInt32(UF_COMPRESSED) == 0 else { return nil }
        let hole = lseek(source, 0, SEEK_HOLE)
        let start = lseek(source, 0, SEEK_SET)
        guard start == 0 else { throw copy.readFailure(start < 0 ? errno : EIO) }
        let space = Self.space(on: destination)
        let needed = UInt64(info.st_size).addingReportingOverflow(space.reserve)
        guard hole >= 0, hole < info.st_size,
              fpathconf(source, _PC_MIN_HOLE_SIZE) > 0, fpathconf(destination, _PC_MIN_HOLE_SIZE) > 0,
              space.code == 0, !needed.overflow, space.free >= needed.partialValue else { return nil }
        self.destination = destination
        size = min(Int64(info.st_size), copy.size)
    }

    /// `copied` counts only data, not holes.
    func requireSpace(after copied: Int64, failure: (Int32) -> Error) throws {
        if let checked, copied - checked < 64 * 1_024 { return }
        checked = copied
        let space = Self.space(on: destination)
        guard space.code == 0 else { throw failure(space.code) }
        guard space.free >= space.reserve / 2 else { throw failure(ENOSPC) }
    }

    /// Returns what to report now, if anything. The system calls back after every 4 KB of data.
    func report(_ copied: Int64) -> Int64? {
        let bytes = min(copied, size)
        guard bytes > reported, bytes == size || bytes - reported >= 1_024 * 1_024 else { return nil }
        reported = bytes
        return bytes
    }

    /// The code is zero, or errno if the space is not known.
    private static func space(on descriptor: Int32) -> (free: UInt64, reserve: UInt64, code: Int32) {
        var volume = statfs()
        guard fstatfs(descriptor, &volume) == 0 else { return (0, 0, errno) }
        let free = volume.f_bavail.multipliedReportingOverflow(by: UInt64(volume.f_bsize))
        let total = volume.f_blocks.multipliedReportingOverflow(by: UInt64(volume.f_bsize))
        guard !free.overflow, !total.overflow else { return (0, 0, EOVERFLOW) }
        return (free.partialValue, max(64 * 1_024 * 1_024, total.partialValue / 100), 0)
    }
}

private final class FileContentsCopyContext {
    let stop = CopyfileStop()
    let requiresAttributes: Bool
    let isMove: Bool
    let isCancellable: Bool
    let sparse: SparseCopyMonitor?
    let failure: (Int32) -> Error
    private let progress: (Int64) throws -> Void

    init(requiresAttributes: Bool, isMove: Bool, isCancellable: Bool, sparse: SparseCopyMonitor?,
         failure: @escaping (Int32) -> Error, progress: @escaping (Int64) throws -> Void) {
        self.requiresAttributes = requiresAttributes
        self.isMove = isMove
        self.isCancellable = isCancellable
        self.sparse = sparse
        self.failure = failure
        self.progress = progress
    }

    func handle(_ copied: Int64) throws {
        guard let sparse else { return try progress(copied) }
        try sparse.requireSpace(after: copied, failure: failure)
        if let bytes = sparse.report(copied) { try progress(bytes) }
    }
}

/// Whether a callback is about an attribute that a move may leave out. An unknown name is never one.
private func isSystemAttribute(_ state: copyfile_state_t?) -> Bool {
    var name: UnsafePointer<CChar>?
    guard copyfile_state_get(state, UInt32(COPYFILE_STATE_XATTRNAME), &name) == 0, let name else { return false }
    return VerifiedTree.systemAttributes.contains(Array(String(cString: name).utf8))
}

private let fileContentsCopyCallback: copyfile_callback_t = { what, stage, state, _, _, opaque in
    let code = errno // anything below may change it
    guard let opaque else { return COPYFILE_CONTINUE }
    let context = Unmanaged<FileContentsCopyContext>.fromOpaque(opaque).takeUnretainedValue()
    if stage == COPYFILE_ERR {
        // Not every volume can store every attribute. After a data error, COPYFILE_CONTINUE would
        // repeat the failed write forever or skip it.
        if what == COPYFILE_COPY_XATTR,
           !context.requiresAttributes || (context.isMove && isSystemAttribute(state)) { return COPYFILE_CONTINUE }
        return context.stop.stop(context.failure(code))
    }
    guard what == COPYFILE_COPY_DATA, stage == COPYFILE_PROGRESS else { return COPYFILE_CONTINUE }
    if context.isCancellable, Task<Never, Never>.isCancelled { return context.stop.stop(CancellationError()) }
    var copied: off_t = 0
    guard copyfile_state_get(state, UInt32(COPYFILE_STATE_COPIED), &copied) == 0 else { return COPYFILE_CONTINUE }
    do { try context.handle(Int64(copied)) } catch { return context.stop.stop(error) }
    return COPYFILE_CONTINUE
}

/// A copy in a hidden folder, and the place where it belongs.
typealias PreparedCopy = (staging: URL, destination: URL)

/// Another app took the final name first. The clone was removed, so nothing there is ours.
private struct CloneCollision: Error { let error: FileManagerError }

/// An item that a copy created, with everything needed to recognise it before removing it.
struct CreatedCopyItem {
    let path: String
    private let identity: FileObjectIdentity
    private let size: Int64
    private let modificationSeconds: Int64
    private let isFinished: Bool
    /// Nil if it was not marked yet. False if its volume cannot store a quarantine.
    let isMarked: Bool?

    /// Take `info` from the descriptor that created the item, never from its path, and only after
    /// the last write: FAT and exFAT change the inode of a file that gets its first data.
    init(path: String, info: stat, isFinished: Bool = true, isMarked: Bool? = nil) {
        self.path = path
        self.isMarked = isMarked
        identity = FileObjectIdentity(info)
        size = Int64(info.st_size)
        modificationSeconds = Int64(info.st_mtimespec.tv_sec)
        self.isFinished = isFinished
    }

    var isDirectory: Bool { identity.kind == mode_t(S_IFDIR) }

    /// False if another app replaced the item or, once it was finished, changed its contents.
    func matches(_ info: stat, ignoringInode: Bool = false) -> Bool {
        let found = FileObjectIdentity(info)
        let current = ignoringInode ? found.withInode(of: identity) : found
        if isDirectory {
            // Setting an older modification time also changes the birth time. This is safe
            // because a directory is removed only when it is empty.
            return current.device == identity.device && current.inode == identity.inode && current.kind == identity.kind
        }
        guard current == identity else { return false }
        guard isFinished, identity.kind == mode_t(S_IFREG) else { return true }
        // Some volumes round times, FAT to two seconds.
        return Int64(info.st_size) == size && abs(Int64(info.st_mtimespec.tv_sec) - modificationSeconds) <= 2
    }
}

/// Follows one recursive `copyfile` and records everything it creates.
private final class RecursiveCopyContext {
    let stop = CopyfileStop()
    private(set) var created: [CreatedCopyItem] = []
    private let destination: URL
    private let fileSizes: [String: Int64]
    private let requiresAttributes: Bool
    private let quarantine: FileQuarantine?
    private let prepared: PreparedCopy?
    private let moved: VerifiedTree?
    private let calls: FileOperationCalls
    private let progress: (Int64) throws -> Void
    private var hasStarted = false
    private var copiedBytes: Int64 = 0
    private var copiedLinks: Set<String> = []

    init(destination: URL, fileSizes: [String: Int64], requiresAttributes: Bool, quarantine: FileQuarantine?,
         prepared: PreparedCopy?, moved: VerifiedTree?, calls: FileOperationCalls,
         progress: @escaping (Int64) throws -> Void) {
        self.destination = destination
        self.quarantine = quarantine
        self.prepared = prepared
        self.moved = moved
        self.calls = calls
        self.fileSizes = fileSizes
        self.requiresAttributes = requiresAttributes
        self.progress = progress
    }

    func handle(_ what: Int32, _ stage: Int32, _ state: copyfile_state_t?,
                _ source: String, _ destination: String, _ code: Int32) -> Int32 {
        if stop.reason != nil { return COPYFILE_QUIT }
        switch (what, stage) {
        case (COPYFILE_RECURSE_DIR, COPYFILE_START), (COPYFILE_RECURSE_FILE, COPYFILE_START):
            // `copyfile` copies into a directory that already exists, even with COPYFILE_EXCL.
            guard hasStarted || destination == self.destination.path else {
                return stop.stop(FileManagerError.destinationExists(self.destination))
            }
            hasStarted = true
            do { try LocalTransferControl.checkpoint() } catch { return stop.stop(error) }
            if what == COPYFILE_RECURSE_DIR, let moved {
                guard moved.item(at: source)?.kind == mode_t(S_IFDIR) else {
                    return stop.stop(FileManagerError.copySourceChanged(URL(exactPath: source)))
                }
                // `copyfile` refuses an existing item too, but first it changes when that was last changed.
                do { try PathOccupancy.requireFree(URL(exactPath: destination)) } catch { return stop.stop(error) }
            }
            return what == COPYFILE_RECURSE_FILE ? copyFile(source, to: destination) : COPYFILE_CONTINUE
        case (COPYFILE_RECURSE_DIR_CLEANUP, COPYFILE_START):
            return copyLinks(in: source, to: destination)
        case (COPYFILE_RECURSE_DIR, COPYFILE_FINISH), (COPYFILE_RECURSE_FILE, COPYFILE_FINISH):
            _ = record(destination, state)
            if let moved {
                // Its attributes were read from this open folder.
                var descriptor: Int32 = -1
                _ = copyfile_state_get(state, UInt32(COPYFILE_STATE_SRC_FD), &descriptor)
                do { try moved.requireUnchanged(descriptor, at: source) } catch { return stop.stop(error) }
            }
        case (COPYFILE_RECURSE_DIR, COPYFILE_ERR), (COPYFILE_RECURSE_FILE, COPYFILE_ERR):
            // A directory or link with a descriptor exists, so only its attributes failed.
            let kind = record(destination, state)
            if !requiresAttributes, kind == mode_t(S_IFDIR) || kind == mode_t(S_IFLNK) { return COPYFILE_CONTINUE }
            // `copyfile` opens the source folder first. If only that worked, creating the folder failed.
            var descriptor: Int32 = -1
            if what == COPYFILE_RECURSE_DIR, kind == nil, code != ENOMEM, code != EEXIST,
               copyfile_state_get(state, UInt32(COPYFILE_STATE_SRC_FD), &descriptor) == 0, descriptor >= 0 {
                return stop.stop(FileManagerError.writeFailed(URL(exactPath: destination), code))
            }
            return fail(source, destination, code)
        case (COPYFILE_RECURSE_ERROR, _):
            // This error comes from reading the source tree.
            return failReading(source, code)
        case (COPYFILE_COPY_DATA, COPYFILE_ERR):
            return fail(source, destination, code)
        case (COPYFILE_COPY_XATTR, COPYFILE_ERR):
            if moved != nil {
                if isSystemAttribute(state) { return COPYFILE_CONTINUE }
                // There is no other callback about this new folder, and it must not be left behind.
                _ = record(destination, state)
            }
            return requiresAttributes ? fail(source, destination, code) : COPYFILE_CONTINUE
        default:
            // This includes errors of RECURSE_DIR_CLEANUP: a volume may refuse a folder's permissions.
            break
        }
        return COPYFILE_CONTINUE
    }

    private func fail(_ source: String, _ destination: String, _ code: Int32) -> Int32 {
        stop.stop(code == EEXIST ? FileManagerError.destinationExists(URL(exactPath: destination))
            : FileManagerError.copying(URL(exactPath: source), to: URL(exactPath: destination), code))
    }

    private func failReading(_ source: String, _ code: Int32) -> Int32 {
        stop.stop(FileOperationEngine.readingFailed(URL(exactPath: source), code))
    }

    /// Returns the kind of the recorded item, or nil if `copyfile` has no descriptor of it.
    private func record(_ path: String, _ state: copyfile_state_t?) -> mode_t? {
        var descriptor: Int32 = -1, info = stat()
        guard copyfile_state_get(state, UInt32(COPYFILE_STATE_DST_FD), &descriptor) == 0, descriptor >= 0,
              fstat(descriptor, &info) == 0 else { return nil }
        created.append(CreatedCopyItem(path: path, info: info))
        return info.st_mode & S_IFMT
    }

    /// After an error, `copyfile` deletes its output by path, even if another app has replaced
    /// it. So regular files are copied here through descriptors, and `copyfile` skips them.
    private func copyFile(_ source: String, to destination: String) -> Int32 {
        let movedItem = moved?.item(at: source)
        if let moved {
            guard let movedItem else {
                return moved.volume.storage != .supported && Self.isAttributeFile(source) ? COPYFILE_SKIP
                    : stop.stop(FileManagerError.copySourceChanged(URL(exactPath: source)))
            }
            // Links are copied with their folder. Anything that is no longer a file is refused below.
            if movedItem.kind == mode_t(S_IFLNK) { return COPYFILE_SKIP }
        } else {
            if copiedLinks.contains(source) { return COPYFILE_SKIP }
            var info = stat()
            guard lstat(source, &info) == 0 else { return failReading(source, errno) }
            // `copyfile` copies links and refuses special files without opening them.
            guard (info.st_mode & S_IFMT) == S_IFREG else { return COPYFILE_CONTINUE }
        }
        if let quarantine, Self.isAttributeFile(source) {
            // The system refuses to mark its own files "._name". Copying "name" creates another one.
            let file = FileExchange.OpenFile(open(source, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC))
            if withExtendedLifetime(file, { quarantine.isAttributeFile(file.descriptor) }) { return COPYFILE_SKIP }
        }
        let size = moved == nil ? fileSizes[URL(fileURLWithPath: source, isDirectory: false).standardizedFileURL.path]
            : movedItem?.state.size
        let offset = copiedBytes
        var copied: Int64 = 0
        do {
            try FileOperationEngine.copyFile(
                source, to: destination, size: size ?? .max, requiresAttributes: requiresAttributes,
                quarantine: quarantine, flush: false, prepared: prepared, moved: moved, calls: calls, created: &created
            ) { [progress] bytes in
                guard let size else { return try LocalTransferControl.checkpoint() }
                copied = max(copied, min(bytes, size))
                try progress(offset + copied)
            }
        } catch let collision as CloneCollision {
            return Self.isAttributeFile(source) ? COPYFILE_SKIP : stop.stop(collision.error)
        } catch FileManagerError.destinationExists(let url)
            where moved == nil && url.path.utf8.elementsEqual(URL(exactPath: destination).path.utf8)
                && Self.isAttributeFile(source) {
            // A collision at the hidden name of a clone says nothing about this name.
            return COPYFILE_SKIP
        } catch {
            return stop.stop(error)
        }
        copiedBytes = offset + copied
        return COPYFILE_SKIP
    }

    /// Volumes without native extended attributes keep them in an AppleDouble file "._name". The
    /// system creates it together with the item, so the copy of the item already has one.
    static func isAttributeFile(_ path: String) -> Bool {
        // Scalars, because a combining mark after "._" or "/" is a part of the same Character.
        let name = (path as NSString).lastPathComponent.unicodeScalars
        var info = stat()
        guard name.starts(with: "._".unicodeScalars), name.count > 2,
              lstat((path as NSString).deletingLastPathComponent + "/" + String(name.dropFirst(2)), &info) == 0 else {
            return false
        }
        let descriptor = open(path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard descriptor >= 0 else { return false }
        defer { close(descriptor) }
        var header = [UInt8](repeating: 0, count: 4)
        return read(descriptor, &header, 4) == 4 && header == [0x00, 0x05, 0x16, 0x07]
    }

    /// `copyfile` creates links last, when a read-only or locked folder no longer accepts them.
    /// Here everything below the folder is finished, but its final permissions are not set yet.
    private func copyLinks(in folder: String, to destination: String) -> Int32 {
        if let moved {
            do {
                try FileOperationEngine.copyMovedLinks(of: moved, in: folder, to: destination, created: &created)
            } catch { return stop.stop(error) }
            return COPYFILE_CONTINUE
        }
        guard let directory = opendir(folder) else { return failReading(folder, errno) }
        defer { closedir(directory) }
        errno = 0
        while let entry = readdir(directory) {
            let name = withUnsafePointer(to: &entry.pointee.d_name) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
            }
            let source = folder + "/" + name, destination = destination + "/" + name
            var info = stat()
            guard entry.pointee.d_type == DT_LNK || entry.pointee.d_type == DT_UNKNOWN,
                  lstat(source, &info) == 0, (info.st_mode & S_IFMT) == S_IFLNK else { errno = 0; continue }
            let result = copyLink(source, to: destination)
            guard result == COPYFILE_CONTINUE else { return result }
            copiedLinks.insert(source)
            errno = 0
        }
        // An error here means that a part of the folder could not be read.
        return errno == 0 ? COPYFILE_CONTINUE : failReading(folder, errno)
    }

    private func copyLink(_ source: String, to destination: String) -> Int32 {
        guard let state = copyfile_state_alloc() else { return fail(source, destination, ENOMEM) }
        defer { copyfile_state_free(state) }
        guard FileOperationEngine.setCallback(recursiveCopyCallback, context: Unmanaged.passUnretained(self).toOpaque(),
                                              in: state) else { return fail(source, destination, EINVAL) }
        let result = copyfile(source, destination, state,
            copyfile_flags_t(COPYFILE_ALL | COPYFILE_EXCL | COPYFILE_NOFOLLOW_SRC | COPYFILE_NOFOLLOW_DST))
        let code = errno
        let kind = record(destination, state)
        if stop.reason != nil { return COPYFILE_QUIT }
        guard result == 0 || (!requiresAttributes && kind == mode_t(S_IFLNK)) else { return fail(source, destination, code) }
        return COPYFILE_CONTINUE
    }
}

private let recursiveCopyCallback: copyfile_callback_t = { what, stage, state, source, destination, opaque in
    let code = errno // anything below may change it
    guard let opaque else { return COPYFILE_CONTINUE }
    return Unmanaged<RecursiveCopyContext>.fromOpaque(opaque).takeUnretainedValue()
        .handle(what, stage, state, source.map { String(cString: $0) } ?? "",
                destination.map { String(cString: $0) } ?? "", code)
}

/// Performs long-running file work outside the main actor. The engine owns
/// rollback while an operation is in flight; the main actor only records the
/// completed receipt in the undo history.
enum FileOperationEngine {
    /// A source that is missing when a copy reads it has changed.
    fileprivate static func readingFailed(_ source: URL, _ code: Int32) -> FileManagerError {
        FileManagerError.isFinding(code) ? .copySourceChanged(source) : .readFailed(source, code)
    }

    /// Every item below a folder, or the file itself. Only regular files have a size above zero.
    static func itemSizes(in source: URL, onEntry: (() throws -> Void)? = nil) throws -> [String: Int64] {
        func inspect(_ item: URL) throws -> stat {
            var info = stat()
            let code = item.path.withCString { lstat($0, &info) == 0 ? 0 : errno }
            guard code == 0 else { throw readingFailed(item, code) }
            return info
        }
        let rootInfo = try inspect(source)
        if (rootInfo.st_mode & S_IFMT) == S_IFREG {
            return [source.standardizedFileURL.path: Int64(rootInfo.st_size)]
        }
        guard (rootInfo.st_mode & S_IFMT) == S_IFDIR else {
            if (rootInfo.st_mode & S_IFMT) == S_IFLNK { return [:] }
            throw FileManagerError.unsupportedItem(source)
        }

        var sizes: [String: Int64] = [:]
        var enumerationError: Error?
        guard let enumerator = FileManager.default.enumerator(
            at: source,
            includingPropertiesForKeys: nil,
            options: [],
            errorHandler: { item, error in
                enumerationError = FileManagerError.posixCode(of: error).map { readingFailed(item, $0) } ?? error
                return false
            }
        ) else {
            throw CocoaError(.fileReadUnknown, userInfo: [NSFilePathErrorKey: source.path])
        }
        for case let item as URL in enumerator {
            try onEntry?()
            let info = try inspect(item)
            let kind = info.st_mode & S_IFMT
            sizes[item.standardizedFileURL.path] = kind == mode_t(S_IFREG) ? Int64(info.st_size) : 0
            if kind == mode_t(S_IFLNK) { enumerator.skipDescendants() }
        }
        if let enumerationError { throw enumerationError }
        return sizes
    }

    /// Copies a folder. Without `totalBytes` it contains no data, so a failed attribute is an
    /// error: an empty file can have all its contents in its resource fork.
    /// With `moved`, it copies exactly the listed items, and `copyMoved` verifies the copy.
    static func copyDirectory(_ source: URL, to destination: URL,
                                      index: Int, count: Int, byteOffset: Int64, totalBytes: Int64?,
                                      itemSizes: [String: Int64], quarantine: FileQuarantine?,
                                      prepared: PreparedCopy? = nil, moved: VerifiedTree? = nil,
                                      calls: FileOperationCalls = FileOperationCalls(),
                                      created: inout [CreatedCopyItem],
                                      progress: @escaping @Sendable (FileOperationProgress) -> Void) throws {
        let state = copyfile_state_alloc()
        guard let state else { throw FileManagerError.copyFailed(source, ENOMEM) }
        defer { copyfile_state_free(state) }
        let context = RecursiveCopyContext(destination: destination, fileSizes: itemSizes,
            requiresAttributes: totalBytes == nil || moved != nil, quarantine: quarantine, prepared: prepared,
            moved: moved, calls: calls,
            progress: byteProgress(index: index, count: count, byteOffset: byteOffset, totalBytes: totalBytes, progress))
        let retained = Unmanaged.passRetained(context)
        defer { retained.release() }
        defer { created += context.created }
        guard setCallback(recursiveCopyCallback, context: retained.toOpaque(), in: state) else {
            throw FileManagerError.copyFailed(source, EINVAL)
        }
        let result = source.path.withCString { sourcePath in
            destination.path.withCString { destinationPath in
                copyfile(sourcePath, destinationPath, state,
                    copyfile_flags_t(COPYFILE_ALL | COPYFILE_RECURSIVE | COPYFILE_EXCL | COPYFILE_NOFOLLOW_SRC | COPYFILE_NOFOLLOW_DST))
            }
        }
        let code = errno
        if let reason = context.stop.reason { throw reason }
        guard result == 0 else { throw FileManagerError.copying(source, to: destination, code) }
        guard moved == nil else { return }

        // `copyfile` also returns success when reading the source folder ends early. Foundation may
        // list a name in another Unicode form, so look up only the exact paths that were created.
        // Comparing strings ignores the form.
        let copied = Set(context.created.lazy.filter { item in
            var info = stat()
            return lstat(item.path, &info) == 0 || errno != ENOENT
        }.map { $0.path.dropFirst(destination.path.count) })
        let root = source.standardizedFileURL.path
        for path in itemSizes.keys where path.isPath(below: root) && !copied.contains(path.dropFirst(root.count)) {
            var info = stat()
            guard lstat(path, &info) == 0, !RecursiveCopyContext.isAttributeFile(path) else { continue }
            throw FileManagerError.copyIncomplete(URL(exactPath: path))
        }
    }

    static func copyRegularFile(_ source: URL, to destination: URL, size: Int64,
                                        index: Int, count: Int, byteOffset: Int64, totalBytes: Int64?,
                                        quarantine: FileQuarantine?, prepared: PreparedCopy?,
                                        moved: VerifiedTree? = nil, calls: FileOperationCalls,
                                        created: inout [CreatedCopyItem],
                                        progress: @escaping @Sendable (FileOperationProgress) -> Void) throws {
        do {
            try copyFile(source.path, to: destination.path, size: size, requiresAttributes: totalBytes == nil,
                quarantine: quarantine, flush: true, prepared: prepared, moved: moved, calls: calls, created: &created,
                progress: byteProgress(index: index, count: count, byteOffset: byteOffset, totalBytes: totalBytes, progress))
        } catch let collision as CloneCollision {
            // The hidden folder of a replacement still holds the other item.
            guard prepared == nil else { throw collision.error }
            throw LocalCopyExecutionFailure(collision.error, disposition: .clean)
        }
    }

    private static func byteProgress(
        index: Int, count: Int, byteOffset: Int64, totalBytes: Int64?,
        _ progress: @escaping @Sendable (FileOperationProgress) -> Void
    ) -> (Int64) throws -> Void {
        { copied in
            if let totalBytes {
                progress(FileOperationProgress(kind: .copy, completed: index, total: count,
                    completedBytes: byteOffset + copied, totalBytes: totalBytes))
            }
            try LocalTransferControl.checkpoint()
        }
    }

    /// Copies one regular file through descriptors and records it as soon as it exists.
    /// It opens the given paths, because a URL may change the Unicode form of a name.
    /// `size` is the planned size. Clones and sparse copies never report more.
    /// With `moved`, the open source must be exactly the listed file, its copy is never a clone, and
    /// it gets all attributes and the exact quarantine, and is always flushed.
    fileprivate static func copyFile(_ sourcePath: String, to destinationPath: String, size: Int64,
                                     requiresAttributes: Bool, quarantine: FileQuarantine?, flush: Bool,
                                     prepared: PreparedCopy?, moved: VerifiedTree?, calls: FileOperationCalls,
                                     created: inout [CreatedCopyItem],
                                     progress: @escaping (Int64) throws -> Void) throws {
        let source = URL(exactPath: sourcePath), destination = URL(exactPath: destinationPath)
        let changed = FileManagerError.itemChangedSinceOperation(source)
        // Without O_NONBLOCK, opening a pipe that replaced the file would wait for a writer.
        let sourceDescriptor = open(sourcePath, O_RDONLY | O_NOFOLLOW | O_NONBLOCK)
        guard sourceDescriptor >= 0 else {
            let code = errno
            throw FileManagerError.isFinding(code) ? changed : FileManagerError.readFailed(source, code)
        }
        defer { close(sourceDescriptor) }
        var sourceInfo = stat()
        guard fstat(sourceDescriptor, &sourceInfo) == 0 else { throw FileManagerError.readFailed(source, errno) }
        guard (sourceInfo.st_mode & S_IFMT) == S_IFREG else { throw changed }
        try moved?.requireUnchanged(sourceDescriptor, at: sourcePath)
        if quarantine == nil, moved == nil {
            try LocalTransferControl.checkpoint()
            if let cloned = try cloneFile(sourceDescriptor, from: source, to: destinationPath, flush: flush,
                                          prepared: prepared, calls: calls, created: &created) {
                // The system reports no progress while it clones.
                try LocalTransferControl.checkpoint()
                return try progress(min(cloned, size))
            }
        }
        let destinationDescriptor = open(destinationPath, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW,
                                         mode_t(sourceInfo.st_mode & 0o777))
        guard destinationDescriptor >= 0 else {
            let code = errno
            throw code == EEXIST ? FileManagerError.destinationExists(destination)
                : FileManagerError.writeFailed(destination, code)
        }
        var isMarked: Bool?
        // Bind cleanup to the descriptor we created, even if the path is swapped.
        func record(isFinished: Bool) {
            var info = stat()
            guard fstat(destinationDescriptor, &info) == 0 else { return }
            created.append(CreatedCopyItem(path: destinationPath, info: info, isFinished: isFinished, isMarked: isMarked))
        }
        do {
            let sparse = SparseCopy(size: size) { FileManagerError.readFailed(source, $0) }
            try copyContents(from: sourceDescriptor, to: destinationDescriptor,
                             requiresAttributes: requiresAttributes || moved != nil, isMove: moved != nil,
                             sparse: quarantine == nil ? sparse : nil,
                             failure: { FileManagerError.copying(source, to: destination, $0) }, progress: progress)
            if let moved {
                try moved.requireUnchanged(sourceDescriptor, at: sourcePath)
                try requireSize(sourceInfo.st_size, of: destinationDescriptor, at: destination)
                // The system reports nothing for a compressed file. This is also the last point where
                // this file can be cancelled.
                try progress(Int64(sourceInfo.st_size))
                try setQuarantine(try FileQuarantine(of: sourceDescriptor, at: source),
                                  of: destinationDescriptor, at: destination)
            }
            // `fcopyfile` changed the value. Marking an empty file can change its inode, so the
            // file is recorded after that.
            isMarked = try quarantine?.mark(destinationDescriptor, destinationPath)
            if flush || moved != nil, fsync(destinationDescriptor) != 0 {
                throw FileManagerError.writeFailed(destination, errno)
            }
        } catch {
            record(isFinished: false)
            close(destinationDescriptor)
            throw error
        }
        record(isFinished: true)
        // Some volumes report a failed write only now.
        guard close(destinationDescriptor) == 0 else { throw FileManagerError.writeFailed(destination, errno) }
    }

    /// A file and its clone ID, which all clones of a file share. The ID can stay the same after one
    /// of them changes, so it counts only together with the other values.
    private struct CloneState: Equatable {
        let info: stat
        let cloneID: UInt64

        /// The code is zero, or errno if there is no state. Only regular files have an ID above zero.
        static func read(_ descriptor: Int32) -> (state: Self?, code: Int32) {
            var info = stat()
            guard fstat(descriptor, &info) == 0 else { return (nil, errno) }
            guard (info.st_mode & S_IFMT) == S_IFREG else { return (Self(info: info, cloneID: 0), 0) }
            var request = attrlist()
            request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
            request.forkattr = attrgroup_t(ATTR_CMNEXT_CLONEID)
            // The length of the reply and the ID, which is not aligned.
            var reply = [UInt32](repeating: 0, count: 3)
            guard fgetattrlist(descriptor, &request, &reply, reply.count * MemoryLayout<UInt32>.size,
                               UInt32(FSOPT_ATTR_CMN_EXTENDED)) == 0 else { return (nil, errno) }
            let cloneID = reply.withUnsafeBytes { $0.loadUnaligned(fromByteOffset: 4, as: UInt64.self) }
            return (Self(info: info, cloneID: cloneID), 0)
        }

        static func == (first: Self, second: Self) -> Bool {
            func isEqual(_ first: timespec, _ second: timespec) -> Bool {
                first.tv_sec == second.tv_sec && first.tv_nsec == second.tv_nsec
            }
            return first.cloneID == second.cloneID && first.info.st_mode == second.info.st_mode
                && first.info.st_size == second.info.st_size && first.info.st_flags == second.info.st_flags
                && isEqual(first.info.st_mtimespec, second.info.st_mtimespec)
                && isEqual(first.info.st_birthtimespec, second.info.st_birthtimespec)
        }

        /// A clone would lose some of these values, or it could not be opened, renamed or removed.
        func canBeCloned(into folder: stat) -> Bool {
            (info.st_mode & S_IFMT) == S_IFREG && info.st_size > 0 && cloneID != 0 && info.st_gid == folder.st_gid
                && info.st_mode & (S_ISUID | S_ISGID) == 0 && info.st_mode & S_IRUSR != 0
                && info.st_flags & ~UInt32(UF_HIDDEN | UF_NODUMP | UF_COMPRESSED) == 0
                // Another app may still be writing. A clone made between two writes matches neither
                // state of its source, so it could not be checked, but an ordinary copy can succeed.
                && info.st_mtimespec.tv_sec < time(nil) - 2
        }
    }

    /// True if there is no access list, or it has only such entries. False if it cannot be read.
    private static func accessList(of descriptor: Int32, hasOnly isAllowed: (acl_entry_t) -> Bool) -> Bool {
        guard let list = acl_get_fd_np(descriptor, ACL_TYPE_EXTENDED) else { return errno == ENOENT }
        defer { acl_free(UnsafeMutableRawPointer(list)) }
        var entry: acl_entry_t?, position = ACL_FIRST_ENTRY
        // Unlike POSIX, this returns zero for an entry and -1 after the last one.
        while acl_get_entry(list, position.rawValue, &entry) == 0 {
            guard let entry, isAllowed(entry) else { return false }
            position = ACL_NEXT_ENTRY
        }
        return true
    }

    /// Whether a new file in the folder can be opened, renamed and removed.
    private static func allowsClones(_ folder: Int32, _ info: stat) -> Bool {
        info.st_flags & UInt32(UF_IMMUTABLE | UF_APPEND | SF_IMMUTABLE | SF_APPEND) == 0
            && faccessat(folder, ".", W_OK | X_OK, AT_EACCESS) == 0
            && accessList(of: folder) { entry in
                var tag = ACL_UNDEFINED_TAG, permissions: acl_permset_t?, flags: acl_flagset_t?
                guard acl_get_tag_type(entry, &tag) == 0, acl_get_permset(entry, &permissions) == 0,
                      acl_get_flagset_np(UnsafeMutableRawPointer(entry), &flags) == 0 else { return false }
                return acl_get_flag_np(flags, ACL_ENTRY_FILE_INHERIT) == 0
                    && (tag != ACL_EXTENDED_DENY || acl_get_perm_np(permissions, ACL_DELETE_CHILD) == 0)
            }
    }

    /// Clones an open file and records it. Returns its size, or nil if nothing was created and the
    /// file must be copied in the ordinary way.
    ///
    /// No call returns a descriptor of a new clone, and another clone of the same source looks the
    /// same. So the clone gets a random hidden name first, and the final name only after the open
    /// clone was checked. Before that, nothing is removed. If another app finds the hidden name and
    /// puts its own complete clone there before it is opened, nobody can tell the difference.
    private static func cloneFile(_ source: Int32, from sourceURL: URL, to destinationPath: String, flush: Bool,
                                  prepared: PreparedCopy?, calls: FileOperationCalls,
                                  created: inout [CreatedCopyItem]) throws -> Int64? {
        let folderPath = (destinationPath as NSString).deletingLastPathComponent
        let name = FileExchange.name(ofPath: destinationPath)
        let folder = FileExchange.OpenFile(open(folderPath, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        defer { withExtendedLifetime(folder) {} }
        var folderInfo = stat()
        guard fstat(folder.descriptor, &folderInfo) == 0, allowsClones(folder.descriptor, folderInfo),
              accessList(of: source, hasOnly: { _ in false }),
              let before = CloneState.read(source).state, before.canBeCloned(into: folderInfo) else { return nil }

        let hiddenName = ".range-commander-copy-\(UUID().uuidString)"
        let hidden = URL(exactPath: folderPath + "/" + hiddenName), destination = URL(exactPath: destinationPath)
        // The text of an uncertain failure is final. Its paths say where the item really is.
        let reported = prepared.flatMap { destination.moved(from: $0.staging, to: $0.destination) } ?? destination
        func uncertain(_ cause: Error, _ paths: [URL]) -> LocalCopyExecutionFailure {
            LocalCopyExecutionFailure(cause, disposition: .partialUncertain, affectedPaths: paths, uncertainPaths: paths)
        }

        let code = calls.clone(source, folder.descriptor, hiddenName)
        guard code == 0 else {
            if code == EEXIST { throw FileManagerError.destinationExists(hidden) }
            // The source is open, so only the folder can be missing.
            let cause = code == ENOENT || code == ENOTDIR ? FileManagerError.writeFailed(reported, code)
                : FileManagerError.copying(sourceURL, to: reported, code)
            var info = stat()
            let found = fstatat(folder.descriptor, hiddenName, &info, AT_SYMLINK_NOFOLLOW) == 0 ? 0 : errno
            guard found == ENOENT else { throw uncertain(cause, [hidden]) }
            if code == ENOTSUP || code == EXDEV { return nil }
            throw cause
        }

        // Until the clone is recorded or removed, the copy cannot be cancelled or paused.
        let after = CloneState.read(source)
        let opened = openat(folder.descriptor, hiddenName, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        let openCode = opened >= 0 ? 0 : errno
        let clone = FileExchange.OpenFile(opened)
        defer { withExtendedLifetime(clone) {} }
        let changed = FileManagerError.itemChangedSinceOperation(reported)
        /// After a failed check, the item at `url` may not be ours, so it is never removed.
        func requireOurs(at url: URL, _ check: () throws -> Void) throws {
            do { try check() } catch {
                let isSourceChanged = after.state.map { $0 != before } ?? false
                throw uncertain(isSourceChanged ? FileManagerError.copySourceChanged(sourceURL) : error, [url])
            }
        }
        try requireOurs(at: hidden) {
            guard openCode == 0 else { throw FileManagerError.failedCheck(openCode, at: reported, changed) }
            let (state, code) = CloneState.read(clone.descriptor)
            guard let state else { throw FileManagerError.checkFailed(reported, code) }
            try FileExchange.requireLeads(hiddenName, in: folder.descriptor, to: clone.descriptor,
                                          at: reported, orThrow: changed)
            guard (state.info.st_mode & S_IFMT) == S_IFREG, state.cloneID != 0, state.info.st_nlink == 1,
                  state.info.st_dev == folderInfo.st_dev, state.info.st_dev == before.info.st_dev,
                  state.info.st_ino != before.info.st_ino, state.info.st_gid == folderInfo.st_gid else { throw changed }
            // Another app may write to the source, so its state after the clone is allowed too.
            if state == before { return }
            guard let after = after.state else { throw FileManagerError.readFailed(sourceURL, after.code) }
            guard state == after else { throw changed }
        }

        // The open clone is ours, so it can be removed while the hidden name leads to it.
        func discard(_ error: (URL) -> FileManagerError, orReport paths: [URL]) -> Error {
            FileExchange.remove(hiddenName, in: folder.descriptor, ifSameAs: clone.descriptor, unlocking: true)
                ? error(destination) : uncertain(error(reported), paths)
        }
        if flush, fsync(clone.descriptor) != 0 {
            let code = errno
            throw discard({ .writeFailed($0, code) }, orReport: [hidden])
        }
        let renameCode = calls.renameExclusively(folder.descriptor, hiddenName, folder.descriptor, name)
        guard renameCode == 0 else {
            let error = discard({ renameCode == EEXIST ? .destinationExists($0) : .writeFailed($0, renameCode) },
                                orReport: [hidden, destination])
            guard renameCode == EEXIST, let collision = error as? FileManagerError else { throw error }
            throw CloneCollision(error: collision)
        }
        var info = stat()
        try requireOurs(at: destination) {
            guard fstat(clone.descriptor, &info) == 0 else { throw FileManagerError.checkFailed(reported, errno) }
            try FileExchange.requireLeads(name, in: folder.descriptor, to: clone.descriptor,
                                          at: reported, orThrow: changed)
        }
        created.append(CreatedCopyItem(path: destinationPath, info: info))
        return Int64(info.st_size)
    }

    /// Copies between open files. The error is never guessed from a cancelled task: it is either
    /// the reason for which a callback stopped the copy, or errno of the failed call.
    /// A copy that returns an original must finish even in a cancelled task.
    /// A move may leave out only the required attributes that the system controls, and links have no data.
    static func copyContents(from source: Int32, to destination: Int32, requiresAttributes: Bool = false,
                             isMove: Bool = false, copiesData: Bool = true,
                             isCancellable: Bool = true, sparse: SparseCopy? = nil,
                             failure: @escaping (Int32) -> Error,
                             progress: @escaping (Int64) throws -> Void) throws {
        let state = copyfile_state_alloc()
        guard let state else { throw failure(ENOMEM) }
        defer { copyfile_state_free(state) }
        let monitor = try sparse.flatMap { try SparseCopyMonitor($0, from: source, to: destination) }
        let context = FileContentsCopyContext(requiresAttributes: requiresAttributes, isMove: isMove,
                                              isCancellable: isCancellable, sparse: monitor,
                                              failure: failure, progress: progress)
        let retained = Unmanaged.passRetained(context)
        defer { retained.release() }
        guard setCallback(fileContentsCopyCallback, context: retained.toOpaque(), in: state) else { throw failure(EINVAL) }
        let all = copiesData ? COPYFILE_ALL : COPYFILE_METADATA
        let flags = monitor == nil ? all : all | COPYFILE_DATA_SPARSE
        let result = fcopyfile(source, destination, state, copyfile_flags_t(flags))
        let code = errno
        if let reason = context.stop.reason { throw reason }
        // exFAT can return a full disk only here, without any error callback.
        guard result == 0 else { throw failure(code) }
        // Holes have no progress of their own.
        if let bytes = monitor?.report(.max) {
            if isCancellable { try Task.checkCancellation() }
            try progress(bytes)
        }
    }

    fileprivate static func setCallback(_ callback: copyfile_callback_t, context: UnsafeMutableRawPointer,
                                        in state: copyfile_state_t) -> Bool {
        copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CB), unsafeBitCast(callback, to: UnsafeRawPointer.self)) == 0
            && copyfile_state_set(state, UInt32(COPYFILE_STATE_STATUS_CTX), context) == 0
    }

    /// Removes exactly the recorded items, newest first and never recursively. Items that another
    /// app replaced, changed or added stay in place. Returns true only if every item was removed.
    /// With `listsFolders`, a folder is removed only if a listing shows nothing in it, not even "._" files.
    static func removeCreated(_ items: [CreatedCopyItem], in directory: URL, identity: FileObjectIdentity,
                              listsFolders: Bool = false) -> Bool {
        guard !items.isEmpty else { return true }
        let root = directory.path.withCString { open($0, O_SEARCH | O_DIRECTORY | O_NOFOLLOW) }
        guard root >= 0 else { return false }
        defer { close(root) }
        guard identityOfDirectoryDescriptor(root) == identity else { return false }

        let directories = Dictionary(items.filter(\.isDirectory).map { ($0.path, $0) }, uniquingKeysWith: { first, _ in first })
        var parent = (path: directory.path, descriptor: root)
        defer { if parent.descriptor != root { close(parent.descriptor) } }
        // Opens a parent below `directory` only through directories that this copy created.
        func openParent(_ path: String) -> Bool {
            if path == parent.path { return true }
            guard path == directory.path || path.isPath(below: directory.path) else { return false }
            var current = (path: directory.path, descriptor: root)
            // Scalars keep every "/" a separator, so that O_NOFOLLOW applies to each component.
            for scalars in path.dropFirst(directory.path.count).unicodeScalars.split(separator: "/") {
                let component = String(scalars)
                let next = component.withCString { openat(current.descriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) }
                if current.descriptor != root { close(current.descriptor) }
                guard next >= 0 else { return false }
                current = (current.path + "/" + component, next)
                var info = stat()
                guard fstat(next, &info) == 0, directories[current.path]?.matches(info) == true else {
                    close(next)
                    return false
                }
            }
            if parent.descriptor != root { close(parent.descriptor) }
            parent = current
            return true
        }

        var removedEverything = true
        for item in items.reversed() {
            let path = item.path as NSString
            guard openParent(path.deletingLastPathComponent),
                  remove(item, named: path.lastPathComponent, in: parent.descriptor,
                         ownsParent: parent.descriptor != root, listsFolders: listsFolders) else {
                removedEverything = false
                continue
            }
        }
        return removedEverything
    }

    private static func remove(_ item: CreatedCopyItem, named name: String, in parent: Int32, ownsParent: Bool,
                               listsFolders: Bool) -> Bool {
        /// Returns zero, or errno of the failed call. A changed item counts as ESTALE.
        func removeIfUnchanged() -> Int32 {
            var info = stat()
            guard name.withCString({ fstatat(parent, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 else { return errno }
            guard item.matches(info) else { return ESTALE }
            if listsFolders, item.isDirectory {
                let folder = FileExchange.OpenFile(openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
                guard folder.descriptor >= 0 else { return errno }
                guard withExtendedLifetime(folder, { FileExchange.isEmpty(folder.descriptor) }) else { return ENOTEMPTY }
            }
            return name.withCString({ unlinkat(parent, $0, item.isDirectory ? AT_REMOVEDIR : 0) }) == 0 ? 0 : errno
        }
        var code = removeIfUnchanged()
        if code == EACCES || code == EPERM {
            // Permissions, locks and access lists copied from the source can also block this cleanup.
            let descriptor = name.withCString { openat(parent, $0, O_RDONLY | O_NONBLOCK | O_SYMLINK) }
            if descriptor >= 0 {
                var info = stat()
                if fstat(descriptor, &info) == 0, item.matches(info) { unlock(descriptor, isDirectory: item.isDirectory) }
                close(descriptor)
            }
            if ownsParent { unlock(parent, isDirectory: true) }
            code = removeIfUnchanged()
        }
        // The system removes an attribute file together with its item, see `isAttributeFile`.
        return code == 0 || (code == ENOENT && name.unicodeScalars.starts(with: "._".unicodeScalars))
    }

    /// Only for a descriptor of an item that this copy created.
    static func unlock(_ descriptor: Int32, isDirectory: Bool) {
        _ = fchflags(descriptor, 0)
        if let accessList = acl_init(1) {
            _ = acl_set_fd_np(descriptor, accessList, ACL_TYPE_EXTENDED)
            acl_free(UnsafeMutableRawPointer(accessList))
        }
        if isDirectory { _ = fchmod(descriptor, 0o700) }
    }

    static func hasNoSymlinkPathComponents(_ url: URL) -> Bool {
        (try? requireNoSymlinkPathComponents(url, orThrow: FileManagerError.unsafeDestination(url))) != nil
    }

    /// Throws `finding` if a part of the path is missing, a link or not a folder, or the cause if the
    /// path cannot be checked.
    static func requireNoSymlinkPathComponents(_ url: URL, orThrow finding: Error) throws {
        guard url.isFileURL else { throw finding }
        let physical = FileDropPlanner.physicalSystemAliasURL(url)
        guard physical.path.hasPrefix("/") else { throw finding }
        var current = URL(fileURLWithPath: "/", isDirectory: true)
        let components = physical.pathComponents.dropFirst()
        for (index, component) in components.enumerated() {
            current.appendPathComponent(component)
            var info = stat()
            let code = current.path.withCString { lstat($0, &info) == 0 ? 0 : errno }
            guard code == 0 else { throw FileManagerError.failedCheck(code, at: url, finding) }
            guard (info.st_mode & S_IFMT) != S_IFLNK else { throw finding }
            if index < components.count - 1, (info.st_mode & S_IFMT) != S_IFDIR { throw finding }
        }
    }

    static func validateIdentityBoundPaths(
        _ sources: [URL],
        to targetDirectory: URL,
        expectedTargetIdentity: FileObjectIdentity?,
        expectedSourceIdentities: [FileObjectIdentity]?,
        sourceChecked: ((URL) -> Void)? = nil
    ) throws {
        let targetDirectory = FileDropPlanner.physicalSystemAliasURL(targetDirectory)
        let sources = sources.map(FileDropPlanner.physicalSystemAliasURL)
        let targetChanged = FileManagerError.itemChangedSinceOperation(targetDirectory)
        try requireNoSymlinkPathComponents(targetDirectory, orThrow: targetChanged)
        guard try FileObjectIdentity.capture(at: targetDirectory, orThrow: targetChanged).kind == mode_t(S_IFDIR) else {
            throw targetChanged
        }
        try expectedTargetIdentity?.require(at: targetDirectory, orThrow: targetChanged)
        if let expectedSourceIdentities, expectedSourceIdentities.count != sources.count {
            throw FileManagerError.itemChangedSinceOperation(sources.first ?? targetDirectory)
        }
        for (index, source) in sources.enumerated() {
            sourceChecked?(source)
            let changed = FileManagerError.itemChangedSinceOperation(source)
            try requireNoSymlinkPathComponents(source, orThrow: changed)
            let identity = try FileObjectIdentity.capture(at: source, orThrow: changed)
            let expected = expectedSourceIdentities?[index]
            guard [mode_t(S_IFREG), mode_t(S_IFDIR)].contains(identity.kind) else {
                throw identity == expected ? FileManagerError.unsupportedItem(source) : changed
            }
            if let expected, identity != expected { throw changed }
        }
    }

    static func validateIdentityBoundDestination(
        _ destination: URL,
        in targetDirectory: URL,
        expectedTargetIdentity: FileObjectIdentity?,
        mustBeAbsent: Bool
    ) throws {
        let normalized = FileDropPlanner.physicalSystemAliasURL(destination)
        let target = FileDropPlanner.physicalSystemAliasURL(targetDirectory)
        let unsafe = FileManagerError.unsafeDestination(destination)
        guard normalized.deletingLastPathComponent().path == target.path else { throw unsafe }
        try requireNoSymlinkPathComponents(target, orThrow: unsafe)
        try requireNoSymlinkPathComponents(normalized.deletingLastPathComponent(), orThrow: unsafe)
        try expectedTargetIdentity?.require(
            at: targetDirectory, orThrow: FileManagerError.itemChangedSinceOperation(targetDirectory))
        if mustBeAbsent, (try? FileObjectIdentity.capture(at: normalized)) != nil {
            throw FileManagerError.destinationExists(normalized)
        }
    }

    static func openIdentityBoundDirectory(
        _ url: URL,
        expectedIdentity: FileObjectIdentity?
    ) throws -> Int32? {
        guard expectedIdentity != nil else { return nil }
        let url = FileDropPlanner.physicalSystemAliasURL(url)
        let changed = FileManagerError.itemChangedSinceOperation(url)
        let descriptor = openAbsoluteDirectoryNoFollow(url)
        guard descriptor >= 0 else { throw FileManagerError.failedCheck(-descriptor, at: url, changed) }
        var info = stat()
        let code = fstat(descriptor, &info) == 0 ? 0 : errno
        guard code == 0, expectedIdentity == FileObjectIdentity(info) else {
            close(descriptor)
            throw code == 0 ? changed : FileManagerError.checkFailed(url, code)
        }
        return descriptor
    }

    static func pathOfDirectory(_ descriptor: Int32) -> URL? {
        var path = [CChar](repeating: 0, count: Int(PATH_MAX))
        let result = path.withUnsafeMutableBufferPointer { buffer in
            fcntl(descriptor, F_GETPATH, buffer.baseAddress!)
        }
        guard result == 0 else { return nil }
        return FileDropPlanner.physicalSystemAliasURL(URL(fileURLWithPath: String(cString: path), isDirectory: true))
    }

    private static func identityOfDirectoryDescriptor(_ descriptor: Int32) -> FileObjectIdentity? {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { return nil }
        return FileObjectIdentity(
            device: info.st_dev,
            inode: info.st_ino,
            kind: info.st_mode & S_IFMT,
            birthSeconds: Int64(info.st_birthtimespec.tv_sec),
            birthNanoseconds: Int64(info.st_birthtimespec.tv_nsec)
        )
    }

    static func isAbsentWithoutFollowingSymlinks(_ url: URL) -> Bool {
        var info = stat()
        let result = url.path.withCString { lstat($0, &info) }
        return result != 0 && errno == ENOENT
    }

    static func copyBatch(
        _ plan: FolderCopyPlan,
        progress: @Sendable (FileOperationProgress) -> Void
    ) async throws -> FileOperationReceipt {
        guard !plan.files.isEmpty else { throw FolderCopyError.noCopyableFiles }
        var copied: [(FolderCopyFileSnapshot, dev_t, ino_t)] = []
        do {
            let currentComparison = try await FolderComparisonService().compare(plan.comparisonSnapshot)
            guard currentComparison.leftTree == plan.leftTreeSnapshot,
                  currentComparison.rightTree == plan.rightTreeSnapshot else {
                throw FolderCopyError.planChanged(plan.destinationRoot)
            }
            var currentPlan = try FolderCopyService().makePlan(from: currentComparison, direction: plan.direction)
            if let relativePath = plan.selectedRelativePath {
                currentPlan = try currentPlan.selecting(relativePath: relativePath)
            }
            guard currentPlan == plan else { throw FolderCopyError.planChanged(plan.destinationRoot) }
            try FolderCopyService().validate(plan)
            for (index, item) in plan.files.enumerated() {
                try Task.checkCancellation()
                let sourceParent = try openVerifiedDirectoryChain(
                    root: plan.sourceRoot,
                    rootIdentity: plan.sourceRootIdentity,
                    parents: item.sourceParents,
                    sourceSide: true
                )
                defer { close(sourceParent) }
                let destinationParent = try openVerifiedDirectoryChain(
                    root: plan.destinationRoot,
                    rootIdentity: plan.destinationRootIdentity,
                    parents: item.destinationParents,
                    sourceSide: false
                )
                defer { close(destinationParent) }
                let name = item.relativePath.split(separator: "/").last.map(String.init) ?? item.relativePath
                let sourceFD = name.withCString { openat(sourceParent, $0, O_RDONLY | O_NOFOLLOW) }
                guard sourceFD >= 0 else { throw FolderCopyError.sourceChanged(item.sourceURL) }
                defer { close(sourceFD) }
                var sourceStat = stat()
                guard fstat(sourceFD, &sourceStat) == 0,
                      (sourceStat.st_mode & S_IFMT) == S_IFREG,
                      FolderCopyService.fingerprint(sourceStat) == item.sourceFingerprint else {
                    throw FolderCopyError.sourceChanged(item.sourceURL)
                }
                // The directory descriptor anchors the destination after preflight;
                // exclusive creation rejects a file inserted by another process.
                let destinationFD = name.withCString {
                    openat(destinationParent, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, mode_t(sourceStat.st_mode & 0o777))
                }
                guard destinationFD >= 0 else {
                    if errno == EEXIST { throw FolderCopyError.destinationCollision(item.destinationURL) }
                    throw FolderCopyError.destinationChanged(item.destinationURL)
                }
                defer { close(destinationFD) }
                var destinationStat = stat()
                guard fstat(destinationFD, &destinationStat) == 0 else {
                    throw FolderCopyError.destinationChanged(item.destinationURL)
                }
                copied.append((item, destinationStat.st_dev, destinationStat.st_ino))
                guard fcopyfile(sourceFD, destinationFD, nil, copyfile_flags_t(COPYFILE_ALL)) == 0 else {
                    if errno == EEXIST { throw FolderCopyError.destinationCollision(item.destinationURL) }
                    throw FolderCopyError.destinationChanged(item.destinationURL)
                }
                var sourceAfterCopy = stat()
                guard fstat(sourceFD, &sourceAfterCopy) == 0,
                      FolderCopyService.fingerprint(sourceAfterCopy) == item.sourceFingerprint else {
                    throw FolderCopyError.sourceChanged(item.sourceURL)
                }
                progress(FileOperationProgress(kind: .copy, completed: index + 1, total: plan.files.count))
            }
            try Task.checkCancellation()
            let items = try copied.map {
                CopiedFileOperationItem(
                    destination: $0.0.destinationURL,
                    snapshot: try FileTreeSnapshot.capture(at: $0.0.destinationURL, fileManager: .default)
                )
            }
            return .copy(items, results: [])
        } catch {
            var rollbackFailed: URL?
            for (item, device, inode) in copied.reversed() {
                guard let descriptor = try? openVerifiedDirectoryChain(
                    root: plan.destinationRoot,
                    rootIdentity: plan.destinationRootIdentity,
                    parents: item.destinationParents,
                    sourceSide: false
                ) else { rollbackFailed = rollbackFailed ?? item.destinationURL; continue }
                defer { close(descriptor) }
                var info = stat()
                let name = item.destinationURL.lastPathComponent
                let found = name.withCString { fstatat(descriptor, $0, &info, AT_SYMLINK_NOFOLLOW) }
                guard found == 0, info.st_dev == device, info.st_ino == inode else {
                    rollbackFailed = rollbackFailed ?? item.destinationURL
                    continue
                }
                if name.withCString({ unlinkat(descriptor, $0, 0) }) != 0 { rollbackFailed = rollbackFailed ?? item.destinationURL }
            }
            if let rollbackFailed { throw FolderCopyError.rollbackFailed(rollbackFailed) }
            throw error
        }
    }

    private static func openVerifiedDirectoryChain(
        root: URL,
        rootIdentity: FolderCopyDirectoryIdentity,
        parents: [FolderCopyDirectorySnapshot],
        sourceSide: Bool
    ) throws -> Int32 {
        let descriptor = openAbsoluteDirectoryNoFollow(root)
        guard descriptor >= 0 else {
            throw sourceSide ? FolderCopyError.sourceChanged(root) : FolderCopyError.destinationChanged(root)
        }
        var current = descriptor
        var expected = rootIdentity
        do {
            var rootStat = stat()
            guard fstat(current, &rootStat) == 0,
                  FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(rootStat)) == expected else {
                throw sourceSide ? FolderCopyError.sourceChanged(root) : FolderCopyError.destinationChanged(root)
            }
            for directory in parents {
                let next = directory.url.lastPathComponent.withCString {
                    openat(current, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                }
                guard next >= 0 else {
                    throw sourceSide ? FolderCopyError.sourceChanged(directory.url) : FolderCopyError.destinationChanged(directory.url)
                }
                close(current)
                current = next
                expected = directory.identity
                var info = stat()
                guard fstat(current, &info) == 0,
                      FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(info)) == expected else {
                    throw sourceSide ? FolderCopyError.sourceChanged(directory.url) : FolderCopyError.destinationChanged(directory.url)
                }
            }
            return current
        } catch {
            close(current)
            throw error
        }
    }

    /// Returns a descriptor, or a negative errno.
    private static func openAbsoluteDirectoryNoFollow(_ url: URL) -> Int32 {
        let url = FileDropPlanner.physicalSystemAliasURL(url)
        let initial = open("/", O_RDONLY | O_DIRECTORY)
        guard initial >= 0 else { return -errno }
        var current = initial
        for component in url.pathComponents.dropFirst() {
            let next = component.withCString {
                let next = openat(current, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                return next >= 0 ? next : -errno
            }
            guard next >= 0 else { close(current); return next }
            close(current)
            current = next
        }
        return current
    }

    /// Returns zero or errno, which is read before anything else can change it.
    static func swap(_ first: URL, _ second: URL) -> Int32 {
        first.path.withCString { a in
            second.path.withCString { b in renamex_np(a, b, UInt32(RENAME_SWAP)) == 0 ? 0 : errno }
        }
    }

    static func restore(
        _ item: CopiedFileOperationItem,
        manager: FileManager,
        targetDirectory: URL? = nil,
        expectedTargetIdentity: FileObjectIdentity? = nil,
        rollbackTargetDescriptor: Int32? = nil,
        calls: FileOperationCalls = FileOperationCalls(),
        fault: FileOperationFault? = nil,
        onEntry: (() throws -> Void)? = nil,
        beforeMutation: (() throws -> Void)? = nil
    ) throws {
        var destination = item.destination
        var original = item.original
        if let rollbackTargetDescriptor, let targetDirectory, let expectedTargetIdentity {
            guard let anchoredRoot = pathOfDirectory(rollbackTargetDescriptor),
                  hasNoSymlinkPathComponents(anchoredRoot),
                  expectedTargetIdentity.matches(at: anchoredRoot) else {
                throw FileManagerError.rollbackFailed(item.destination)
            }
            destination = anchoredRoot.appendingPathComponent(item.destination.lastPathComponent)
            if let oldOriginal = item.original, !item.originalIsTrashed {
                let oldRootPath = FileDropPlanner.physicalSystemAliasURL(targetDirectory).path
                let oldOriginalPath = FileDropPlanner.physicalSystemAliasURL(oldOriginal).path
                guard let relative = oldOriginalPath.pathBelow(oldRootPath) else {
                    throw FileManagerError.rollbackFailed(oldOriginal)
                }
                original = relative.unicodeScalars.split(separator: "/").reduce(anchoredRoot) { partial, component in
                    partial.appendingPathComponent(String(component))
                }
            }
        }
        let identityBound = rollbackTargetDescriptor != nil && expectedTargetIdentity != nil
        guard !identityBound || hasNoSymlinkPathComponents(destination) else {
            throw FileManagerError.itemChangedSinceOperation(destination)
        }
        try item.snapshot.requireCurrent(at: destination, fileManager: manager, onEntry: onEntry)
        if let original {
            guard (!identityBound || hasNoSymlinkPathComponents(original)), let originalSnapshot = item.originalSnapshot else {
                throw FileManagerError.itemChangedSinceOperation(original)
            }
            try originalSnapshot.requireCurrent(at: original, fileManager: manager, onEntry: onEntry)
            try beforeMutation?()
            let swapError = calls.swap(original, destination)
            if swapError == ENOTSUP {
                return try FileExchange.restore(original, originalSnapshot, isTrashed: item.originalIsTrashed,
                                                over: destination, item.snapshot,
                                                expectedParent: expectedTargetIdentity, calls: calls, fault: fault)
            }
            guard swapError == 0 else { throw FileManagerError.rollbackFailed(original) }
            // The copied item is now at the backup path; only remove our unchanged copy.
            guard (!identityBound || hasNoSymlinkPathComponents(original)),
                  item.snapshot.matchesCurrent(at: original, fileManager: manager) else { throw FileManagerError.rollbackFailed(original) }
            try manager.removeItem(at: original)
            let parent = original.deletingLastPathComponent()
            if parent.lastPathComponent.hasPrefix(".range-commander-recovery-") {
                _ = parent.path.withCString { rmdir($0) }
            }
        } else {
            try beforeMutation?()
            try manager.removeItem(at: destination)
        }
    }

    /// Where the volume can do it, nothing is ever replaced. Otherwise it checks that the
    /// destination is free and calls `rename` without flags. Never calls Foundation.
    /// EXDEV always becomes `moveFailed(source, EXDEV)`; only `FileOperationEngine.move` reacts to it.
    static func moveItem(at source: URL, to destination: URL, calls: FileOperationCalls) throws {
        let from = FileExchange.fileSystemPath(source), to = FileExchange.fileSystemPath(destination)
        switch calls.renameExclusively(AT_FDCWD, from, AT_FDCWD, to) {
        case 0: return
        case EEXIST: throw FileManagerError.destinationExists(destination)
        case EXDEV: throw FileManagerError.moveFailed(source, EXDEV)
        default: break
        }
        try PathOccupancy.requireFree(destination)
        let code = calls.rename(AT_FDCWD, from, AT_FDCWD, to)
        switch code {
        case 0: return
        case EEXIST, ENOTEMPTY: throw FileManagerError.destinationExists(destination)
        case ENOENT:
            throw CocoaError(.fileNoSuchFile, userInfo: [
                NSFilePathErrorKey: source.path,
                NSUnderlyingErrorKey: POSIXError(.ENOENT)
            ])
        default: throw FileManagerError.moveFailed(source, code)
        }
    }

    private static func captureFollowedIdentity(at url: URL) -> FileObjectIdentity? {
        var info = stat()
        return url.path.withCString { stat($0, &info) == 0 } ? FileObjectIdentity(info) : nil
    }

    static func move(
        _ sourceURLs: [URL],
        to targetURL: URL,
        progress: @escaping @Sendable (FileOperationProgress) -> Void,
        resolveConflict: CopyConflictResolver? = nil,
        expectedSourceIdentities: [FileObjectIdentity]? = nil,
        expectedTargetIdentity: FileObjectIdentity? = nil,
        calls: FileOperationCalls = FileOperationCalls(),
        fault: FileOperationFault? = nil
    ) async throws -> FileOperationReceipt {
        let sources = sourceURLs.map(FileDropPlanner.physicalSystemAliasURL)
        let targetDirectory = FileDropPlanner.physicalSystemAliasURL(targetURL)
        let calls = calls.recordingOriginals(in: targetDirectory)
        defer { calls.replacedOriginals?.finish() }
        let fileManager = FileManager.default
        let isIdentityBound = expectedTargetIdentity != nil || expectedSourceIdentities != nil
        if isIdentityBound {
            try validateIdentityBoundPaths(
                sources,
                to: targetDirectory,
                expectedTargetIdentity: expectedTargetIdentity,
                expectedSourceIdentities: expectedSourceIdentities,
                sourceChecked: calls.sourceChecked
            )
        }
        /// The target folder and one source. All sources were checked above; checking the remaining
        /// ones again for every item would cost the square of their number (#278).
        func requireUnchangedPaths(_ index: Int) throws {
            guard isIdentityBound else { return }
            try validateIdentityBoundPaths(
                [sources[index]],
                to: targetDirectory,
                expectedTargetIdentity: expectedTargetIdentity,
                expectedSourceIdentities: expectedSourceIdentities.map { [$0[index]] },
                sourceChecked: calls.sourceChecked
            )
        }
        try requireDirectory(targetDirectory, fileManager: fileManager)
        let targetChanged = FileManagerError.itemChangedSinceOperation(targetDirectory)
        try expectedTargetIdentity?.require(at: targetDirectory, orThrow: targetChanged)
        if let expectedSourceIdentities, expectedSourceIdentities.count != sources.count {
            throw FileManagerError.itemChangedSinceOperation(sources.first ?? targetDirectory)
        }
        // While a question is open, anything can change. So these are always known before one.
        var targetIdentity = expectedTargetIdentity, sourceIdentities = expectedSourceIdentities
        if resolveConflict != nil {
            targetIdentity = try targetIdentity ?? .capture(at: targetDirectory, orThrow: targetChanged)
            sourceIdentities = try sourceIdentities ?? sources.map {
                try .capture(at: $0, orThrow: FileManagerError.sourceMissing($0))
            }
        }
        // Non-throwing captures for cross-volume moves; missing values fail only if EXDEV occurs.
        let initialTargetLinkIdentity: FileObjectIdentity? = targetIdentity ?? (try? FileObjectIdentity.capture(at: targetDirectory))
        let initialTargetRealIdentity: FileObjectIdentity? = captureFollowedIdentity(at: targetDirectory)
        let initialTargetRealPath: URL? = targetDirectory.path.withCString { path -> URL? in
            guard let resolved = realpath(path, nil) else { return nil }
            defer { free(resolved) }
            return URL(exactPath: String(cString: resolved))
        }
        func requireTargetPathUnchanged() throws {
            guard let expectedLink = initialTargetLinkIdentity, let expectedReal = initialTargetRealIdentity else {
                throw targetChanged
            }
            try expectedLink.require(at: targetDirectory, orThrow: targetChanged)
            var info = stat()
            guard targetDirectory.path.withCString({ stat($0, &info) == 0 }) else {
                let code = errno
                throw FileManagerError.failedCheck(code, at: targetDirectory, targetChanged)
            }
            guard FileObjectIdentity(info) == expectedReal else { throw targetChanged }
        }
        func requireParentPath(_ parentURL: URL, matches expected: FileObjectIdentity?) throws {
            let changed = FileManagerError.itemChangedSinceOperation(parentURL)
            guard let expected else { throw changed }
            var info = stat()
            guard parentURL.path.withCString({ stat($0, &info) == 0 }) else {
                let code = errno
                throw FileManagerError.failedCheck(code, at: parentURL, changed)
            }
            guard FileObjectIdentity(info) == expected else { throw changed }
        }

        let targetDirectoryDescriptor = try openIdentityBoundDirectory(targetDirectory, expectedIdentity: expectedTargetIdentity)
        defer { if let targetDirectoryDescriptor { close(targetDirectoryDescriptor) } }
        var sourceParentDescriptors: [String: Int32] = [:]
        if expectedSourceIdentities != nil {
            for source in sources {
                let parent = source.deletingLastPathComponent().standardizedFileURL
                if sourceParentDescriptors[parent.path] == nil {
                    let changed = FileManagerError.itemChangedSinceOperation(parent)
                    let descriptor = openAbsoluteDirectoryNoFollow(parent)
                    guard descriptor >= 0 else { throw FileManagerError.failedCheck(-descriptor, at: parent, changed) }
                    do { try requireNoSymlinkPathComponents(parent, orThrow: changed) } catch {
                        close(descriptor)
                        throw error
                    }
                    sourceParentDescriptors[parent.path] = descriptor
                }
            }
        }
        defer { for descriptor in sourceParentDescriptors.values { close(descriptor) } }
        var batch = MoveBatch()
        if let initialTargetRealIdentity {
            _ = try? batch.heldFolder(targetDirectory, expected: initialTargetRealIdentity)
        }
        var results: [CopyItemResult] = []
        var allowsRollback = true
        do {
            let moveProgress = MoveProgress(totalItems: sources.count)
            try moveProgress.planInitial(sources: sources, targetDevice: initialTargetRealIdentity?.device)
            for (index, sourceURL) in sources.enumerated() {
                try LocalTransferControl.checkpoint()
                if batch.hasVolumeMove {
                    try requireTargetPathUnchanged()
                }
                try requireUnchangedPaths(index)
                try targetIdentity?.require(at: targetDirectory, orThrow: targetChanged)
                try sourceIdentities?[index].require(
                    at: sourceURL, orThrow: FileManagerError.itemChangedSinceOperation(sourceURL))
                let source = try requireExisting(sourceURL, fileManager: fileManager)
                let destination = try destination(for: source, in: targetDirectory)
                try requireDifferent(source, destination, fileManager: fileManager)
                func prepareVolumeMove(
                    sourceIdentity moveSourceIdentity: FileObjectIdentity?,
                    sourceParentIdentity moveSourceParentIdentity: FileObjectIdentity?,
                    destination: URL,
                    mustBeAbsent: Bool,
                    batch: inout MoveBatch
                ) throws -> (source: VerifiedTree, targetFolder: FileExchange.Directory, targetVolume: VerifiedTree.Volume) {
                    guard let moveSourceIdentity else { throw FileManagerError.itemChangedSinceOperation(source) }
                    try moveSourceIdentity.require(at: source, orThrow: FileManagerError.itemChangedSinceOperation(source))
                    try requireTargetPathUnchanged()
                    let sourceParentURL = source.deletingLastPathComponent()
                    try requireParentPath(sourceParentURL, matches: moveSourceParentIdentity)
                    if isIdentityBound {
                        try requireUnchangedPaths(index)
                        try validateIdentityBoundDestination(
                            destination, in: targetDirectory,
                            expectedTargetIdentity: expectedTargetIdentity, mustBeAbsent: mustBeAbsent)
                    }
                    if !batch.hasCheckedSeparate {
                        let currentDevice = moveSourceIdentity.device
                        let sameDeviceSources = sources[index...].filter { candidate in
                            var info = stat()
                            return candidate.path.withCString { lstat($0, &info) == 0 } && info.st_dev == currentDevice
                        }
                        try requireSeparate(sameDeviceSources)
                        batch.hasCheckedSeparate = true
                    }
                    let sourceFolder = try batch.heldFolder(sourceParentURL, expected: moveSourceParentIdentity)
                    let targetFolder = try batch.heldFolder(targetDirectory, expected: initialTargetRealIdentity)
                    try requireParentPath(sourceParentURL, matches: try sourceFolder.identity())
                    let sourceVolume = try batch.volume(of: sourceFolder)
                    let targetVolume = try batch.volume(of: targetFolder)
                    let sourceName = FileExchange.name(ofPath: source.path)
                    let listedSource = try VerifiedTree(
                        sourceName, in: sourceFolder, on: sourceVolume, requiresRemoval: true,
                        onEntry: { try LocalTransferControl.checkpoint() })
                    guard listedSource.root.state.identity == moveSourceIdentity else {
                        throw FileManagerError.itemChangedSinceOperation(source)
                    }
                    try moveProgress.planOnUnexpectedEXDEV(at: index, listedSize: listedSource.size, sources: sources)
                    return (listedSource, targetFolder, targetVolume)
                }
                func copyVolumeMove(
                    _ listedSource: VerifiedTree,
                    to destName: String,
                    in targetFolder: FileExchange.Directory,
                    on targetVolume: VerifiedTree.Volume,
                    destination: URL
                ) throws -> VerifiedTree {
                    var created: [CreatedCopyItem] = []
                    let copied: VerifiedTree
                    do {
                        try fault?("beforeVolumeCopy", source, destination)
                        let itemBytes = listedSource.size > 0 ? listedSource.size : nil
                        copied = try copyMoved(
                            listedSource, to: destName, in: targetFolder, on: targetVolume,
                            index: index, count: sources.count, byteOffset: 0, totalBytes: itemBytes,
                            calls: calls, created: &created,
                            onEntry: { try LocalTransferControl.checkpoint() },
                            progress: { report in
                                if let copied = report.completedBytes {
                                    progress(moveProgress.reportCopied(copied, for: index))
                                }
                            })
                    } catch {
                        let cleaned = created.isEmpty || (try? targetFolder.identity()).map {
                            removeCreated(created, in: targetFolder.url, identity: $0, listsFolders: true)
                        } == true
                        if !cleaned {
                            let copyPlaces = currentPlaces(of: destName, in: targetFolder)
                            if let existing = error as? LocalCopyExecutionFailure {
                                throw existing.addingAffectedPaths(copyPlaces.places, uncertainPaths: copyPlaces.uncertain)
                            }
                            throw FileExchange.leftBehind(copyPlaces.places[0], after: error)
                                .addingAffectedPaths(copyPlaces.places, uncertainPaths: copyPlaces.uncertain)
                        }
                        if let existing = error as? LocalCopyExecutionFailure, (try? targetFolder.requireCurrent()) == nil {
                            let copyPlaces = currentPlaces(of: destName, in: targetFolder)
                            throw existing.addingAffectedPaths(copyPlaces.places, uncertainPaths: copyPlaces.uncertain)
                        }
                        throw error
                    }
                    return copied
                }
                if let resolveConflict, let sourceIdentity = sourceIdentities?[index] {
                    func checkPaths() throws {
                        try targetIdentity?.require(at: targetDirectory, orThrow: targetChanged)
                        guard expectedTargetIdentity != nil || expectedSourceIdentities != nil else { return }
                        try requireUnchangedPaths(index)
                        try validateIdentityBoundDestination(
                            destination,
                            in: targetDirectory,
                            expectedTargetIdentity: expectedTargetIdentity,
                            mustBeAbsent: false
                        )
                    }
                    if expectedTargetIdentity != nil {
                        try validateIdentityBoundDestination(
                            destination,
                            in: targetDirectory,
                            expectedTargetIdentity: expectedTargetIdentity,
                            mustBeAbsent: false
                        )
                    }
                    if PathOccupancy.check(destination) == .occupied {
                        switch try await moveToOccupied(
                            source, sourceIdentity, to: destination, in: targetDirectory,
                            expectedTargetIdentity: expectedTargetIdentity, batch: &batch,
                            resolveConflict: resolveConflict, calls: calls, fault: fault, checkPaths: checkPaths) {
                        case .finished(let result):
                            results.append(result)
                            progress(moveProgress.finishWithoutCopy(at: index))
                        case .volumeMove(let item, replacing: nil):
                            let prepared = try prepareVolumeMove(
                                sourceIdentity: sourceIdentity,
                                sourceParentIdentity: item.folders?.source,
                                destination: item.destination,
                                mustBeAbsent: true,
                                batch: &batch)
                            let destName = FileExchange.name(ofPath: item.destination.path)
                            let copied = try copyVolumeMove(
                                prepared.source, to: destName, in: prepared.targetFolder,
                                on: prepared.targetVolume, destination: item.destination)
                            // Record immediately after publishing; no cancellation or path check in between.
                            batch.records.append(MoveRecord(
                                source: source, destination: item.destination,
                                identity: copied.root.state.identity,
                                realDestination: copied.url,
                                sourceParentIdentity: item.folders?.source,
                                targetRealIdentity: initialTargetRealIdentity,
                                volumeMove: (prepared.source, copied)))
                            results.append(CopyItemResult(source: source, destination: item.destination, outcome: .keptBoth))
                            progress(moveProgress.finishCopy(at: index))
                        case .volumeMove(let item, replacing: let originalSnapshot?):
                            let prepared = try prepareVolumeMove(
                                sourceIdentity: sourceIdentity,
                                sourceParentIdentity: item.folders?.source,
                                destination: item.destination,
                                mustBeAbsent: false,
                                batch: &batch)
                            let replaced = try replaceWithCopy(
                                item, originalSnapshot,
                                source: prepared.source,
                                targetFolder: prepared.targetFolder,
                                targetVolume: prepared.targetVolume,
                                calls: calls, fault: fault,
                                checkTarget: {
                                    try requireTargetPathUnchanged()
                                    if isIdentityBound {
                                        try validateIdentityBoundPaths(
                                            [], to: targetDirectory,
                                            expectedTargetIdentity: expectedTargetIdentity,
                                            expectedSourceIdentities: nil)
                                        try validateIdentityBoundDestination(
                                            item.destination, in: targetDirectory,
                                            expectedTargetIdentity: expectedTargetIdentity,
                                            mustBeAbsent: false)
                                    }
                                },
                                copy: { name, folder, dest in
                                    try copyVolumeMove(
                                        prepared.source, to: name, in: folder,
                                        on: prepared.targetVolume, destination: dest)
                                })
                            // Record immediately after publishing; no cancellation, pause or path check in between.
                            var resolvedItem = item
                            resolvedItem.name = replaced.copy.name
                            resolvedItem.original = replaced.original
                            resolvedItem.isVolumeMove = true
                            batch.records.append(MoveRecord(
                                source: source, destination: item.destination,
                                identity: replaced.copy.root.state.identity,
                                realDestination: replaced.copy.url,
                                sourceParentIdentity: item.folders?.source,
                                targetRealIdentity: initialTargetRealIdentity,
                                resolved: resolvedItem,
                                volumeMove: (prepared.source, replaced.copy)))
                            try replaced.finish()
                            try fault?("volumeReplaced", source, item.destination)
                            try replaced.copy.requireUnchanged()
                            try prepared.source.requireComplete(replaced.copy)
                            results.append(CopyItemResult(source: source, destination: item.destination, outcome: .replaced))
                            progress(moveProgress.finishCopy(at: index))
                        }
                        continue
                    }
                    try PathOccupancy.requireFree(destination)
                }
                if expectedTargetIdentity != nil || expectedSourceIdentities != nil {
                    try validateIdentityBoundDestination(
                        destination,
                        in: targetDirectory,
                        expectedTargetIdentity: expectedTargetIdentity,
                        mustBeAbsent: true
                    )
                }

                if expectedTargetIdentity != nil || expectedSourceIdentities != nil {
                    try requireUnchangedPaths(index)
                    try validateIdentityBoundDestination(
                        destination,
                        in: targetDirectory,
                        expectedTargetIdentity: expectedTargetIdentity,
                        mustBeAbsent: true
                    )
                } else if PathOccupancy.check(destination) == .occupied {
                    // If this is uncertain, the move reports the actual error and replaces nothing.
                    throw FileManagerError.destinationExists(destination)
                }
                let moveSourceIdentity: FileObjectIdentity? = sourceIdentities?[index] ?? (try? FileObjectIdentity.capture(at: source))
                let moveSourceParentIdentity: FileObjectIdentity? = captureFollowedIdentity(at: source.deletingLastPathComponent())
                let emptyFile = FileExchange.EmptyFile(at: source, identity: moveSourceIdentity)
                try fault?("beforeMove", source, destination)
                // A rollback returns only what this rename moves, so its identity is taken just before it.
                let renamedSourceIdentity = try? FileObjectIdentity.capture(at: source)
                let renamedEmptyFile = FileExchange.EmptyFile(at: source, identity: renamedSourceIdentity)
                do {
                    try moveItem(at: source, to: destination, calls: calls)
                } catch FileManagerError.moveFailed(_, EXDEV) {
                    batch.hasVolumeMove = true
                    // Only a forward move to a free destination reacts to EXDEV, after checking both sides.
                    let prepared = try prepareVolumeMove(
                        sourceIdentity: moveSourceIdentity,
                        sourceParentIdentity: moveSourceParentIdentity,
                        destination: destination,
                        mustBeAbsent: true,
                        batch: &batch)
                    let destName = FileExchange.name(ofPath: destination.path)
                    let copied = try copyVolumeMove(
                        prepared.source, to: destName, in: prepared.targetFolder,
                        on: prepared.targetVolume, destination: destination)
                    // Record immediately after publishing; no cancellation or path check in between.
                    batch.records.append(MoveRecord(
                        source: source, destination: destination,
                        identity: copied.root.state.identity,
                        realDestination: copied.url,
                        sourceParentIdentity: moveSourceParentIdentity,
                        targetRealIdentity: initialTargetRealIdentity,
                        volumeMove: (prepared.source, copied)))
                    results.append(CopyItemResult(source: source, destination: destination, outcome: .moved))
                    progress(moveProgress.finishCopy(at: index))
                    continue
                }
                let destName = FileExchange.name(ofPath: destination.path)
                let realDestination = initialTargetRealPath.map {
                    URL(exactPath: ($0.path == "/" ? "" : $0.path) + "/" + destName)
                }
                var renamedIdentity: FileObjectIdentity?
                if let realDestination, let renamedSourceIdentity,
                   let found = try? FileObjectIdentity.capture(at: realDestination),
                   found == renamedSourceIdentity || renamedEmptyFile?.newIdentity(at: realDestination) == found {
                    renamedIdentity = found
                }
                batch.records.append(MoveRecord(
                    source: source, destination: destination, renamedIdentity: renamedIdentity,
                    realDestination: realDestination, sourceParentIdentity: moveSourceParentIdentity,
                    targetRealIdentity: initialTargetRealIdentity))
                try fault?("afterMove", source, destination)
                if expectedTargetIdentity != nil || sourceIdentities != nil {
                    let changed = FileManagerError.itemChangedSinceOperation(destination)
                    let resultIdentity = try FileObjectIdentity.capture(at: destination, orThrow: changed)
                    batch.records[batch.records.count - 1].identity = resultIdentity
                    if let expected = expectedSourceIdentities?[index], expected.device == expectedTargetIdentity?.device,
                       case .failure(let error) = Result(catching: { try expected.require(at: destination, orThrow: changed) }),
                       emptyFile?.newIdentity(at: destination) != resultIdentity {
                        throw error
                    }
                }
                results.append(CopyItemResult(source: source, destination: destination, outcome: .moved))
                progress(moveProgress.finishWithoutCopy(at: index))
            }

            try LocalTransferControl.checkpoint()
            let volumeMoveRecords = batch.records.filter { $0.volumeMove != nil }
            if !volumeMoveRecords.isEmpty {
                try requireTargetPathUnchanged()
                if isIdentityBound {
                    try validateIdentityBoundPaths([], to: targetDirectory, expectedTargetIdentity: expectedTargetIdentity,
                                                   expectedSourceIdentities: nil)
                }
                for record in volumeMoveRecords {
                    let parentURL = record.source.deletingLastPathComponent()
                    try requireParentPath(parentURL, matches: try record.volumeMove!.source.parent.identity())
                    if isIdentityBound {
                        try requireNoSymlinkPathComponents(parentURL, orThrow: FileManagerError.itemChangedSinceOperation(parentURL))
                    }
                }
                // Point 2 (fourth Audit): mandatory second overlap check over all copied sources.
                try requireSeparate(volumeMoveRecords.map(\.source))
            }
            // Everything that Undo needs is known before the first original goes to the Trash.
            var items = try batch.records.map { record -> MovedFileOperationItem in
                let snapshot = try FileTreeSnapshot.capture(at: record.destination, fileManager: fileManager)
                if let moved = record.volumeMove {
                    return MovedFileOperationItem(
                        source: record.source, destination: record.destination, snapshot: snapshot,
                        folders: (source: try moved.source.parent.identity(), target: try moved.copy.parent.identity()),
                        name: record.resolved?.name,
                        original: record.resolved?.original,
                        isVolumeMove: true)
                }
                guard let item = record.resolved else {
                    return MovedFileOperationItem(source: record.source, destination: record.destination, snapshot: snapshot)
                }
                guard snapshot == item.snapshot else { throw FileManagerError.itemChangedSinceOperation(item.destination) }
                return item
            }
            if !volumeMoveRecords.isEmpty {
                for record in volumeMoveRecords {
                    try record.volumeMove!.source.requireUnchanged(requiresRemoval: true, onEntry: { try LocalTransferControl.checkpoint() })
                }
                try flush(volumeMoveRecords.map { $0.volumeMove!.copy }, calls: calls)
            }
            for index in items.indices where items[index].original != nil {
                if expectedTargetIdentity != nil, let original = items[index].original?.url {
                    try validateIdentityBoundPaths([], to: targetDirectory, expectedTargetIdentity: expectedTargetIdentity,
                                                   expectedSourceIdentities: nil)
                    // The original can be a link itself. Its snapshot is checked below.
                    try requireNoSymlinkPathComponents(original.deletingLastPathComponent(),
                                                       orThrow: FileManagerError.itemChangedSinceOperation(items[index].destination))
                }
                if let moved = batch.records[index].volumeMove {
                    try moved.copy.requireUnchanged()
                }
                try trashOriginal(of: &items[index], calls: calls)
                batch.records[index].resolved = items[index]
                // As in a copy, this is reported before it can be cancelled.
                progress(moveProgress.currentReport())
                try LocalTransferControl.checkpoint()
            }
            if !volumeMoveRecords.isEmpty {
                // Step (4): last point of cancellation. From here on, cancellation (including Task.cancel) is ignored.
                try fault?("beforeFinishing", targetDirectory, targetDirectory)
                try LocalTransferControl.beginFinishing()
                try fault?("afterFinishing", targetDirectory, targetDirectory)
                // Step (5): strictly verify ALL original paths, ALL sources and ALL copies with no cancellation callback.
                try requireTargetPathUnchanged()
                if isIdentityBound {
                    try validateIdentityBoundPaths([], to: targetDirectory, expectedTargetIdentity: expectedTargetIdentity,
                                                   expectedSourceIdentities: nil)
                }
                for record in volumeMoveRecords {
                    let moved = record.volumeMove!
                    let parentURL = record.source.deletingLastPathComponent()
                    try requireParentPath(parentURL, matches: try moved.source.parent.identity())
                    if isIdentityBound {
                        try requireNoSymlinkPathComponents(parentURL, orThrow: FileManagerError.itemChangedSinceOperation(parentURL))
                    }
                    try moved.source.requireUnchanged(requiresRemoval: true)
                    try moved.copy.requireUnchanged()
                    try moved.source.requireComplete(moved.copy)
                }
                // Step (6): remove sources one by one, re-verifying original paths, source and copy directly before removal.
                var removedLinks: Set<FileObjectIdentity> = []
                var removedSources: [URL] = []
                for (moveIndex, record) in volumeMoveRecords.enumerated() {
                    let moved = record.volumeMove!
                    do {
                        try fault?("beforeRemoveSource", moved.source.url, moved.copy.url)
                        try requireTargetPathUnchanged()
                        let parentURL = record.source.deletingLastPathComponent()
                        try requireParentPath(parentURL, matches: try moved.source.parent.identity())
                        if isIdentityBound {
                            try validateIdentityBoundPaths([], to: targetDirectory, expectedTargetIdentity: expectedTargetIdentity,
                                                           expectedSourceIdentities: nil)
                            try requireNoSymlinkPathComponents(parentURL, orThrow: FileManagerError.itemChangedSinceOperation(parentURL))
                        }
                        try moved.source.requireUnchanged(requiresRemoval: true, removedLinks: removedLinks)
                        try moved.copy.requireUnchanged()
                        try moved.source.requireComplete(moved.copy)
                        try moved.source.remove(removedLinks: &removedLinks, calls: calls)
                        removedSources.append(moved.source.url)
                        progress(moveProgress.finishRemoval())
                    } catch {
                        let failure = error as? TreeRemovalFailure
                        let nothingRemoved = removedSources.isEmpty && (failure == nil || failure!.isUnchanged)
                        if nothingRemoved { throw failure?.cause ?? error }
                        allowsRollback = false
                        let failedItem = failure?.item ?? moved.source.url
                        let cause = failure?.cause ?? error
                        let partialSource: URL? = (failure != nil && !failure!.isUnchanged) ? moved.source.url : nil
                        let untouchedSources = (partialSource == nil ? [moved.source.url] : [])
                            + volumeMoveRecords[(moveIndex + 1)...].map { $0.volumeMove!.source.url }
                        var extraAffected: [URL] = []
                        var extraUncertain: [URL] = []
                        for (offset, remainingRecord) in volumeMoveRecords[moveIndex...].enumerated() {
                            let remainingSource = remainingRecord.volumeMove!.source
                            if offset == 0 && partialSource != nil {
                                let sourcePlaces = currentPlaces(of: remainingSource.name, in: remainingSource.parent)
                                extraAffected += sourcePlaces.places
                                extraUncertain += sourcePlaces.places
                            } else if (try? remainingSource.parent.requireCurrent()) == nil {
                                let sourcePlaces = currentPlaces(of: remainingSource.name, in: remainingSource.parent)
                                extraAffected += sourcePlaces.places
                                extraUncertain += sourcePlaces.uncertain
                            }
                        }
                        let heldTarget = initialTargetRealIdentity.flatMap { batch.heldFolders[$0] }
                        throw partialRemovalFailure(
                            failedItem: failedItem, cause: cause, removedSources: removedSources,
                            partialSource: partialSource, untouchedSources: untouchedSources, records: batch.records,
                            heldTarget: heldTarget, extraAffected: extraAffected, extraUncertain: extraUncertain)
                    }
                }
            }
            return .move(items, results: results)
        } catch {
            guard allowsRollback else { throw error }
            var rollbackFailure: URL?
            var rollbackFailures: [LocalCopyExecutionFailure] = []
            var exdevRollbackError: Error?
            var reportsUnreturnedPlaces = false
            var leftovers: [URL] = []
            let heldTarget = initialTargetRealIdentity.flatMap { batch.heldFolders[$0] }
            func deduplicatedURLs(_ urls: [URL], excluding existing: [URL] = []) -> [URL] {
                var seen = Set(existing.map(\.standardizedFileURL))
                var unique: [URL] = []
                for url in urls {
                    if seen.insert(url.standardizedFileURL).inserted { unique.append(url) }
                }
                return unique
            }
            for pair in batch.records.reversed() {
                if let moved = pair.volumeMove {
                    do {
                        if let original = pair.resolved?.original {
                            leftovers += try rollBackVolumeReplace(moved, original: original, calls: calls, fault: fault)
                        } else {
                            try rollBackVolumeMove(moved, calls: calls)
                        }
                    } catch {
                        rollbackFailure = rollbackFailure ?? pair.destination
                        rollbackFailures.append(error as? LocalCopyExecutionFailure
                            ?? notReturned([nil], [moved.copy.url, moved.source.url], after: error))
                    }
                    continue
                }
                var rollbackSource = pair.source
                var rollbackDestination = pair.destination
                var resolved = pair.resolved
                do {
                    let identityBound = expectedTargetIdentity != nil || expectedSourceIdentities != nil
                    if identityBound {
                        guard let targetDirectoryDescriptor,
                              let sourceParentDescriptor = sourceParentDescriptors[pair.source.deletingLastPathComponent().standardizedFileURL.path],
                              let anchoredTarget = pathOfDirectory(targetDirectoryDescriptor),
                              let anchoredSourceParent = pathOfDirectory(sourceParentDescriptor),
                              let expectedTargetIdentity,
                              expectedTargetIdentity.matches(at: anchoredTarget) else {
                            throw FileManagerError.rollbackFailed(pair.destination)
                        }
                        rollbackDestination = anchoredTarget.appendingPathComponent(pair.destination.lastPathComponent)
                        rollbackSource = anchoredSourceParent.appendingPathComponent(pair.source.lastPathComponent)
                        resolved?.source = rollbackSource
                        resolved?.destination = rollbackDestination
                        if let original = resolved?.original, !original.isTrashed {
                            resolved?.original?.url = anchoredTarget
                                .appendingPathComponent(original.url.deletingLastPathComponent().lastPathComponent)
                                .appendingPathComponent(original.url.lastPathComponent)
                        }
                    }
                    if batch.hasVolumeMove, !identityBound {
                        if let resolvedItem = resolved, let heldTarget {
                            // Fifth Audit point 8: use held target's Directory.url (never F_GETPATH) for Replace/Keep Both rollback.
                            resolved?.destination = heldTarget.url
                                .appendingPathComponent(resolvedItem.destination.lastPathComponent)
                            if let original = resolvedItem.original, !original.isTrashed {
                                resolved?.original?.url = heldTarget.url
                                    .appendingPathComponent(original.url.deletingLastPathComponent().lastPathComponent)
                                    .appendingPathComponent(original.url.lastPathComponent)
                            }
                        } else if resolved == nil {
                            // Point 4 (fourth Audit) & point 7 (fifth Audit): in a cross-volume batch, roll back a plain renamed item
                            // only from its real destination when item and parent identities match and source is free.
                            let realDest = pair.realDestination ?? pair.destination
                            var currentSourceParent = stat()
                            let sourceParentMatches = pair.sourceParentIdentity != nil
                                && pair.source.deletingLastPathComponent().path.withCString { stat($0, &currentSourceParent) == 0 }
                                && FileObjectIdentity(currentSourceParent) == pair.sourceParentIdentity
                            var currentTargetParent = stat()
                            let targetParentMatches = pair.targetRealIdentity != nil
                                && realDest.deletingLastPathComponent().path.withCString { stat($0, &currentTargetParent) == 0 }
                                && FileObjectIdentity(currentTargetParent) == pair.targetRealIdentity
                            let itemMatches = (batch.hasVolumeMove ? pair.renamedIdentity : pair.identity)?.matches(at: realDest) == true
                            guard sourceParentMatches, targetParentMatches, itemMatches,
                                  PathOccupancy.check(rollbackSource) == .free else {
                                let places = deduplicatedURLs([realDest, pair.destination, pair.source])
                                throw notReturned([nil], places, after: FileManagerError.rollbackFailed(realDest))
                            }
                            rollbackDestination = realDest
                        }
                    }
                    // #176: in an ordinary batch too, a plain rename returns only the item that it moved, with or
                    // without fixed identities. Another item in its place stays there and both places are reported.
                    if resolved == nil, !batch.hasVolumeMove, PathOccupancy.check(rollbackDestination) == .occupied,
                       pair.renamedIdentity?.matches(at: rollbackDestination) != true {
                        reportsUnreturnedPlaces = true
                        throw notReturned([nil], [rollbackDestination, rollbackSource],
                                          after: FileManagerError.rollbackFailed(rollbackDestination))
                    }
                    guard resolved != nil || PathOccupancy.check(rollbackDestination) == .occupied,
                          (!identityBound || {
                              guard let sourceParentDescriptor = sourceParentDescriptors[pair.source.deletingLastPathComponent().standardizedFileURL.path],
                                    let sourceParentIdentity = identityOfDirectoryDescriptor(sourceParentDescriptor),
                                    hasNoSymlinkPathComponents(rollbackDestination),
                                    hasNoSymlinkPathComponents(rollbackSource.deletingLastPathComponent()),
                                    sourceParentIdentity.matches(at: rollbackSource.deletingLastPathComponent()),
                                    expectedTargetIdentity?.matches(at: rollbackDestination.deletingLastPathComponent()) == true else { return false }
                              return true
                          }()),
                          resolved != nil || ((!identityBound || (batch.hasVolumeMove ? pair.renamedIdentity : pair.identity)?.matches(at: rollbackDestination) == true)
                              && PathOccupancy.check(rollbackSource) == .free) else {
                        throw FileManagerError.rollbackFailed(rollbackDestination)
                    }
                    if let resolved {
                        leftovers += try rollBack(resolved, copiedSource: pair.copiedSource, calls: calls, fault: fault)
                    } else {
                        try moveItem(at: rollbackDestination, to: rollbackSource, calls: calls)
                    }
                } catch {
                    rollbackFailure = rollbackFailure ?? pair.destination
                    if case FileManagerError.moveFailed(_, EXDEV) = error { exdevRollbackError = exdevRollbackError ?? error }
                    let places = resolved.map { (pair.copiedSource == nil ? [] : [$0.source]) + $0.places }
                    let defaultPlaces = batch.hasVolumeMove && rollbackDestination.standardizedFileURL != pair.destination.standardizedFileURL
                        ? [rollbackDestination, pair.destination, rollbackSource]
                        : [rollbackDestination, rollbackSource]
                    let rollbackIdentity = batch.hasVolumeMove ? pair.renamedIdentity : pair.identity
                    var failure = error as? LocalCopyExecutionFailure ?? notReturned(
                        [resolved == nil ? rollbackIdentity : nil], places ?? defaultPlaces, after: error)
                    if batch.hasVolumeMove {
                        let targetPathFailed = (try? requireTargetPathUnchanged()) == nil
                        let heldTargetFailed = heldTarget.map { (try? $0.requireCurrent()) == nil } ?? false
                        if targetPathFailed || heldTargetFailed {
                            var extraPlaces: [URL] = []
                            var extraUncertain: [URL] = []
                            if let heldTarget {
                                let destName = FileExchange.name(ofPath: (resolved?.destination ?? pair.destination).path)
                                let itemPlaces = currentPlaces(of: destName, in: heldTarget)
                                extraPlaces += itemPlaces.places
                                extraUncertain += itemPlaces.uncertain
                                if let original = resolved?.original, !original.isTrashed {
                                    let hiddenRel = FileExchange.name(ofPath: original.url.deletingLastPathComponent().path)
                                        + "/" + FileExchange.name(ofPath: original.url.path)
                                    let origPlaces = currentPlaces(of: hiddenRel, in: heldTarget)
                                    extraPlaces += origPlaces.places
                                    extraUncertain += origPlaces.uncertain
                                }
                            }
                            let targetRoots = [targetDirectory.path, targetDirectory.standardizedFileURL.path]
                            for place in failure.affectedPaths where targetRoots.contains(where: { place.path.isPath(below: $0) }) {
                                extraUncertain.append(place)
                            }
                            let uniquePlaces = deduplicatedURLs(extraPlaces, excluding: failure.affectedPaths)
                            let uniqueUncertain = deduplicatedURLs(extraUncertain, excluding: failure.uncertainPaths)
                            if !uniquePlaces.isEmpty || !uniqueUncertain.isEmpty {
                                failure = failure.addingAffectedPaths(uniquePlaces, uncertainPaths: uniqueUncertain)
                            }
                        }
                    }
                    rollbackFailures.append(failure)
                }
            }
            guard let rollbackFailure else { throw leftovers.reduce(error) { FileExchange.leftBehind($1, after: $0) } }
            guard batch.resolvesConflicts || batch.hasVolumeMove || exdevRollbackError != nil || reportsUnreturnedPlaces else {
                throw FileManagerError.rollbackFailed(rollbackFailure)
            }
            // Nothing that can be in another place may get lost, even if only an ordinary item did not get back.
            let known = (error as? LocalCopyExecutionFailure).map { [$0] } ?? []
            let path = rollbackFailures.first?.affectedPaths.first ?? rollbackFailure
            throw (rollbackFailures + known).reduce(
                LocalCopyExecutionFailure(exdevRollbackError ?? FileManagerError.rollbackFailed(path), disposition: .rollbackFailed)
            ) {
                $0.addingAffectedPaths($1.affectedPaths, uncertainPaths: $1.uncertainPaths)
            }.addingAffectedPaths(leftovers).addingCause(error)
        }
    }

    static func requireExisting(_ url: URL, fileManager: FileManager) throws -> URL {
        guard url.isFileURL else { throw FileManagerError.unsafeDestination(url) }
        let normalized = url.standardizedFileURL
        try PathOccupancy.requireOccupied(normalized)
        return normalized
    }

    static func requireDirectory(_ url: URL, fileManager: FileManager) throws {
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw FileManagerError.notDirectory(url)
        }
    }

    static func copyDestinations(_ sources: [URL], to directory: URL, destinationName: String?) throws -> [URL] {
        guard directory.isFileURL else { throw FileManagerError.unsafeDestination(directory) }
        if let name = destinationName {
            guard sources.count == 1, !name.isEmpty, name != ".", name != "..",
                  !name.contains("/"), !name.contains("\\"), !name.contains("\0") else {
                throw FileManagerError.invalidName
            }
        }
        let manager = FileManager.default
        try requireDirectory(directory, fileManager: manager)
        return try sources.map { url in
            let source = try requireExisting(url, fileManager: manager)
            let target = directory.appendingPathComponent(destinationName ?? source.lastPathComponent).standardizedFileURL
            try requireDifferent(source, target, fileManager: manager)
            return target
        }
    }

    private static func destination(for source: URL, in directory: URL) throws -> URL {
        guard !source.path.isEmpty else { throw FileManagerError.unsafeDestination(source) }
        return directory.appendingPathComponent(source.lastPathComponent)
    }

    static func requireDifferent(_ source: URL, _ destination: URL, fileManager: FileManager) throws {
        let sourcePath = source.resolvingSymlinksInPath().standardizedFileURL.path
        // The final copy item normally does not exist. Foundation may leave the entire
        // URL unresolved in that case, so resolve its existing parent first.
        let destinationPath = destination.deletingLastPathComponent().resolvingSymlinksInPath()
            .appendingPathComponent(destination.lastPathComponent)
            .resolvingSymlinksInPath().standardizedFileURL.path

        guard sourcePath != destinationPath else { throw FileManagerError.unsafeDestination(destination) }
        if isDirectory(source, fileManager: fileManager) && destinationPath.isPath(below: sourcePath) {
            throw FileManagerError.unsafeDestination(destination)
        }
    }

    private static func isDirectory(_ url: URL, fileManager: FileManager) -> Bool {
        var isDirectory: ObjCBool = false
        return fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory) && isDirectory.boolValue
    }
}
