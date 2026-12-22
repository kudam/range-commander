import Foundation

/// An original item that an unfinished Replace left in a hidden folder of the target, or in the place
/// of the source (#286).
struct ReplacedOriginal: Identifiable, Equatable, Sendable {
    /// Its name before Replace. The hidden folder can hold it under another one.
    let name: String
    /// Where it is now.
    let url: URL
    /// The record that names it.
    let record: URL

    var id: URL { url }
}

struct ReplacedOriginalsError: LocalizedError {
    let original: URL
    let cause: Error
    var errorDescription: String? {
        L10n.string("replacedOriginals.recordFailed", original.path,
                    (cause as? POSIXError).map { FileManagerError.reason($0.code.rawValue) } ?? cause.localizedDescription)
    }
}

/// Replaced originals wait in hidden folders until the whole batch succeeds, so that it can be rolled
/// back. A crash would leave them there and nobody would know. So each batch that replaces something
/// has one file next to the mirror journals: a header with the target folder, and then one line for
/// each original, written before that original can move.
///
/// The running batch holds an exclusive lock on its file. The kernel releases it even after `kill -9`,
/// so a file without a lock belongs to a batch that did not finish. Nothing here changes user data.
enum ReplacedOriginals {
    static let fileExtension = "originals"
    fileprivate static let version = 1

    /// `FileObjectIdentity` without the device, which changes when a volume is connected again.
    fileprivate struct Identity: Codable, Equatable {
        let inode: UInt64
        let kind: UInt16
        let birthSeconds: Int64
        let birthNanoseconds: Int64

        init(_ identity: FileObjectIdentity) {
            inode = UInt64(identity.inode)
            kind = UInt16(identity.kind)
            birthSeconds = identity.birthSeconds
            birthNanoseconds = identity.birthNanoseconds
        }

        init(_ info: stat) { self.init(FileObjectIdentity(info)) }
    }

    fileprivate struct Header: Codable {
        let version: Int
        let target: String
        let identity: Identity
        /// Nil if the volume has no UUID. Then only the identity of the target is compared.
        let volume: String?
    }

    fileprivate struct Line: Codable {
        let folder: String
        let folderIdentity: Identity
        let item: String
        let itemIdentity: Identity
        let name: String
        /// Only a move that exchanges both items has it. The original is there until it is set aside.
        let source: String?
    }

    fileprivate struct Record {
        let url: URL
        let header: Header
        let lines: [Line]
        /// False if a line cannot be read. Such a record is never deleted by itself.
        let isReadable: Bool

        /// Records with the same key are on one volume, so a dead volume is asked only once.
        var volumeKey: String { header.volume ?? header.target.split(separator: "/").prefix(2).joined(separator: "/") }
    }

    /// The originals of unfinished batches that did not get to the Trash. A running batch, a missing or
    /// different target and a volume that does not answer are left alone, with their records. A record
    /// is reported only after all of it was searched, because `forget` deletes all of it. Only a record
    /// with nothing left to find is deleted.
    /// `willOpen` runs before each target is opened; tests use it for a volume that does not answer.
    static func scan(directory: URL? = nil, work: BoundedFileSystemWork = .replacedOriginals, timeout: TimeInterval = 2,
                     willOpen: @escaping @Sendable (_ target: String) -> Void = { _ in }) async -> [ReplacedOriginal] {
        let records = (try? await work.run(timeout: timeout) { try load(from: directory) }) ?? []
        var result: [ReplacedOriginal] = []
        var deadVolumes = Set<String>()
        for record in records where !deadVolumes.contains(record.volumeKey) {
            var originals: [ReplacedOriginal] = [], isCertain = record.isReadable, isSearched = false
            // Small groups, so that many originals on a slow volume are not taken for a dead one.
            // The first group checks the target even without any line.
            var start = 0
            repeat {
                let lines = Array(record.lines[start..<min(start + 20, record.lines.count)])
                do {
                    let found = try await work.run(timeout: timeout) {
                        willOpen(record.header.target)
                        return find(lines, of: record)
                    }
                    guard let found else { break }
                    originals += found.originals
                    if !found.isCertain { isCertain = false }
                } catch {
                    deadVolumes.insert(record.volumeKey)
                    break
                }
                start += lines.count
                isSearched = start == record.lines.count
            } while !isSearched
            guard isSearched else { continue }
            result += originals
            if isCertain, originals.isEmpty { _ = unlink(record.url.path) }
        }
        return result
    }

    /// Deletes only the records, never an original.
    static func forget(_ originals: [ReplacedOriginal]) throws {
        for record in Set(originals.map(\.record)) {
            guard unlink(record.path) == 0 || errno == ENOENT else {
                throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO)
            }
        }
    }

    private static func load(from directory: URL?) throws -> [Record] {
        let directory = try FolderMirrorJournalStore.prepareDirectory(directory)
        return try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == fileExtension }
            .sorted { $0.lastPathComponent < $1.lastPathComponent }
            .compactMap(load)
    }

    /// Nil for a running batch and for a file that is damaged or from a newer version.
    private static func load(_ url: URL) -> Record? {
        let descriptor = open(url.path, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        guard descriptor >= 0 else { return nil }
        let file = FileHandle(fileDescriptor: descriptor, closeOnDealloc: true)
        // A shared lock, so that two starting instances do not take each other for a running batch.
        // It need not be kept: nothing writes to a record after its batch has ended.
        guard flock(descriptor, LOCK_SH | LOCK_NB) == 0, let data = try? file.readToEnd() else { return nil }
        // What follows the last newline was not written completely, so its original has not moved.
        let texts = data.split(separator: UInt8(ascii: "\n"), omittingEmptySubsequences: false).dropLast()
        let decoder = JSONDecoder()
        guard let first = texts.first, let header = try? decoder.decode(Header.self, from: first),
              header.version == version else { return nil }
        let lines = texts.dropFirst().compactMap { try? decoder.decode(Line.self, from: $0) }
        return Record(url: url, header: header, lines: lines, isReadable: lines.count == texts.count - 1)
    }

    /// Nil if the recorded target is not there or stops answering. `isCertain` is false if access to
    /// something was refused.
    private static func find(_ lines: [Line], of record: Record) -> (originals: [ReplacedOriginal], isCertain: Bool)? {
        let target = open(record.header.target, O_RDONLY | O_DIRECTORY | O_NONBLOCK | O_CLOEXEC)
        guard target >= 0 else { return nil }
        defer { close(target) }
        func isTarget() -> Bool {
            var info = stat()
            return fstat(target, &info) == 0 && Identity(info) == record.header.identity
        }
        guard isTarget(), record.header.volume == nil || record.header.volume == volumeUUID(of: target) else { return nil }
        let base = record.header.target == "/" ? "" : record.header.target
        var originals: [ReplacedOriginal] = [], isCertain = true
        for line in lines {
            switch search(line, in: target) {
            case (0, let source):
                let path = source ?? "\(base)/\(line.folder)/\(line.item)"
                originals.append(ReplacedOriginal(name: line.name, url: URL(exactPath: path), record: record.url))
            case (ENOENT, _): break
            case (EACCES, _), (EPERM, _): isCertain = false
            default: return nil
            }
        }
        // A missing item counts only on a volume that still answers.
        return isTarget() ? (originals, isCertain) : nil
    }

    /// Looks for an original in its hidden folder and then in the place of the source. The code is zero
    /// if it is there, ENOENT if it is in neither place, or the error that prevented the check.
    fileprivate static func search(_ line: Line, in target: Int32) -> (code: Int32, source: String?) {
        var info = stat()
        func code(_ result: Int32) -> Int32 {
            result >= 0 ? 0 : [ENOENT, ENOTDIR, ELOOP].contains(errno) ? ENOENT : errno
        }
        func original(_ path: String, in folder: Int32) -> Int32 {
            let found = code(fstatat(folder, path, &info, AT_SYMLINK_NOFOLLOW))
            // After a crash just before the exchange, the new copy is still there and not the original.
            return found == 0 && Identity(info) != line.itemIdentity ? ENOENT : found
        }
        let folder = openat(target, line.folder, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        var hidden = code(folder)
        if folder >= 0 {
            defer { close(folder) }
            hidden = code(fstat(folder, &info))
            if hidden == 0 { hidden = Identity(info) == line.folderIdentity ? original(line.item, in: folder) : ENOENT }
        }
        guard hidden != 0, let source = line.source else { return (hidden, nil) }
        let atSource = original(source, in: AT_FDCWD)
        return atSource == ENOENT ? (hidden, nil) : (atSource, source)
    }

    fileprivate static func path(of descriptor: Int32) -> String? {
        var buffer = [CChar](repeating: 0, count: Int(MAXPATHLEN))
        guard fcntl(descriptor, F_GETPATH, &buffer) == 0 else { return nil }
        return String(cString: buffer)
    }

    fileprivate static func volumeUUID(of descriptor: Int32) -> String? {
        guard let path = path(of: descriptor) else { return nil }
        return try? URL(exactPath: path).resourceValues(forKeys: [.volumeUUIDStringKey]).volumeUUIDString
    }
}

/// Writes the record of one batch. The file is created with the first original, so a batch that
/// replaces nothing has none. Only the task of its batch uses it.
final class ReplacedOriginalsRecord: @unchecked Sendable {
    private let target: URL
    private let directory: URL?
    private var url: URL?
    private var descriptor: Int32 = -1
    private var targetDescriptor: Int32 = -1
    private var lines: [ReplacedOriginals.Line] = []

    init(target: URL, directory: URL?) {
        self.target = target
        self.directory = directory
    }

    deinit { finish() }

    /// Call this before the last check of the original: saving takes time, and meanwhile another app
    /// can change it. If it throws, the original must not move.
    /// `source` is the open folder and the name of the source, if the original goes there first.
    func add(_ original: URL, _ snapshot: FileTreeSnapshot?, as item: String, in folder: URL,
             _ folderIdentity: FileObjectIdentity, exchangedWith source: (folder: Int32, name: String)? = nil) throws {
        do {
            guard let identity = snapshot?.rootIdentity else { throw FileManagerError.itemChangedSinceOperation(original) }
            let isNew = descriptor < 0
            if isNew { try create() }
            var sourcePath: String?
            if let source {
                guard let folder = ReplacedOriginals.path(of: source.folder) else { throw POSIXError(.init(rawValue: errno) ?? .EIO) }
                sourcePath = (folder == "/" ? "" : folder) + "/" + source.name
            }
            let line = ReplacedOriginals.Line(folder: folder.lastPathComponent, folderIdentity: .init(folderIdentity),
                                              item: item, itemIdentity: .init(identity), name: original.lastPathComponent,
                                              source: sourcePath)
            // The record must lead to the same folder that the operation uses.
            var info = stat()
            guard fstatat(targetDescriptor, line.folder, &info, AT_SYMLINK_NOFOLLOW) == 0,
                  FileObjectIdentity(info) == folderIdentity else { throw FileManagerError.itemChangedSinceOperation(folder) }
            lines.append(line)
            try write(line)
            try check(fsync(descriptor))
            if isNew, let folder = url?.deletingLastPathComponent() {
                let opened = open(folder.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC)
                try check(opened)
                defer { close(opened) }
                try check(fsync(opened))
            }
        } catch let changed as FileManagerError {
            throw changed
        } catch {
            throw ReplacedOriginalsError(original: original, cause: error)
        }
    }

    /// Deletes the record, unless an original can still be in its hidden folder or in the place of the source.
    func finish() {
        // Deleted before the lock is released, so nothing can read it as an unfinished batch.
        if let url, lines.allSatisfy(isGone) { _ = unlink(url.path) }
        if descriptor >= 0 { close(descriptor) }
        if targetDescriptor >= 0 { close(targetDescriptor) }
        (url, descriptor, targetDescriptor, lines) = (nil, -1, -1, [])
    }

    private func isGone(_ line: ReplacedOriginals.Line) -> Bool {
        var info = stat()
        // A missing item counts only on a volume that still answers.
        return ReplacedOriginals.search(line, in: targetDescriptor).code == ENOENT && fstat(targetDescriptor, &info) == 0
    }

    private func create() throws {
        if targetDescriptor < 0 { targetDescriptor = open(target.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        try check(targetDescriptor)
        var info = stat()
        try check(fstat(targetDescriptor, &info))
        let header = ReplacedOriginals.Header(
            version: ReplacedOriginals.version, target: ReplacedOriginals.path(of: targetDescriptor) ?? target.path,
            identity: .init(info), volume: ReplacedOriginals.volumeUUID(of: targetDescriptor))
        let file = try FolderMirrorJournalStore.prepareDirectory(directory)
            .appendingPathComponent(UUID().uuidString).appendingPathExtension(ReplacedOriginals.fileExtension)
        // The file is locked from its first moment. A child process must not inherit the lock.
        descriptor = open(file.path, O_WRONLY | O_CREAT | O_EXCL | O_EXLOCK | O_NOFOLLOW | O_CLOEXEC, 0o600)
        try check(descriptor)
        url = file
        try write(header)
    }

    private func write(_ value: some Encodable) throws {
        // JSON escapes a newline in a name, so each value is exactly one line.
        let data = try JSONEncoder().encode(value) + Data([UInt8(ascii: "\n")])
        try data.withUnsafeBytes { bytes in
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, bytes.baseAddress! + offset, bytes.count - offset)
                if count < 0, errno == EINTR { continue }
                guard count > 0 else { throw POSIXError(count < 0 ? POSIXErrorCode(rawValue: errno) ?? .EIO : .EIO) }
                offset += count
            }
        }
    }

    private func check(_ result: Int32) throws {
        guard result >= 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
    }
}
