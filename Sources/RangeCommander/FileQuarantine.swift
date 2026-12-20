import CoreServices
import Darwin
import Foundation

/// The exact quarantine of an archive, with its flags, for the items extracted from it. It uses the
/// raw attribute and open files: the native API works with paths, and `fcopyfile` changes the time and agent.
struct FileQuarantine: Sendable {
    /// How a volume stores extended attributes. exFAT and FAT keep them in an AppleDouble file "._name".
    enum Storage: Sendable { case supported, attributeFiles, unknown }

    /// System calls that tests replace. They return errno, or zero.
    struct Calls: Sendable {
        var read: @Sendable (Int32) -> (value: Data, code: Int32) = { FileQuarantine.readAttribute($0) }
        var write: @Sendable (Int32, Data) -> Int32 = { descriptor, value in
            value.withUnsafeBytes { fsetxattr(descriptor, FileQuarantine.name, $0.baseAddress, $0.count, 0, 0) } == 0 ? 0 : errno
        }
        var storage: @Sendable (Int32) -> Storage = { FileQuarantine.storage(of: $0) }
    }

    private static let name = "com.apple.quarantine"
    let value: Data
    private let calls: Calls

    init(value: Data, calls: Calls = Calls()) {
        self.value = value
        self.calls = calls
    }

    /// Returns nil if the open file has no quarantine or its volume cannot store any.
    init?(of descriptor: Int32, at url: URL, calls: Calls = Calls()) throws {
        let (value, code) = calls.read(descriptor)
        if code == ENOATTR || (code == ENOTSUP && calls.storage(descriptor) == .unknown) { return nil }
        guard code == 0 else { throw FileQuarantineError.failed(path: url.path, code: code) }
        self.value = value
        self.calls = calls
    }

    /// Fails if the quarantine of an open archive has changed, also if it was added or removed.
    static func requireUnchanged(_ expected: FileQuarantine?, of descriptor: Int32, at url: URL, calls: Calls = Calls()) throws {
        guard try FileQuarantine(of: descriptor, at: url, calls: calls)?.value == expected?.value else {
            throw ArchiveBrowserError.sourceChanged
        }
    }

    /// Marks an open item and verifies the exact value. Returns false only if its volume cannot
    /// store any attributes. Such an item stays without quarantine.
    func mark(_ descriptor: Int32, _ path: String) throws -> Bool {
        let code = calls.write(descriptor, value)
        if code == ENOTSUP, calls.storage(descriptor) == .unknown { return false }
        guard code == 0 else { throw FileQuarantineError.failed(path: path, code: code) }
        try verify(descriptor, path)
        return true
    }

    /// Marks new items below an open private folder, except for files that are already marked, and
    /// then verifies all of them. Paths keep their exact bytes, because comparing strings would
    /// merge two Unicode forms of a name. Call it after everything is written, but before folders
    /// become read-only. Returns the marked paths below `folder`.
    func apply(to items: [CreatedCopyItem], below folder: String, in root: Int32) throws -> [String] {
        var marked: [String] = []
        for item in items {
            let path = String(decoding: item.path.utf8.dropFirst(folder.utf8.count + 1), as: UTF8.self)
            if item.isMarked == false { continue }
            if item.isMarked == nil {
                let file = try Self.open(path, in: root)
                defer { withExtendedLifetime(file) {} }
                func requireUnchanged() throws {
                    var info = stat()
                    guard fstat(file.descriptor, &info) == 0 else {
                        throw FileQuarantineError.failed(path: path, code: errno)
                    }
                    guard item.matches(info), item.isDirectory || info.st_nlink <= 1 else {
                        throw FileManagerError.itemChangedSinceOperation(URL(exactPath: item.path))
                    }
                }
                // Another app could have put its own item or a link here.
                try requireUnchanged()
                guard try mark(file.descriptor, path) else { continue }
                // exFAT and FAT give a marked empty file a new inode, but a folder must keep its own.
                if item.isDirectory { try requireUnchanged() }
            }
            marked.append(path)
        }
        try verify(marked, in: root)
        return marked
    }

    func verify(_ paths: [String], in root: Int32) throws {
        for path in paths {
            let file = try Self.open(path, in: root)
            try withExtendedLifetime(file) { try verify(file.descriptor, path) }
        }
    }

    func verify(_ descriptor: Int32, _ path: String) throws {
        let (current, code) = calls.read(descriptor)
        guard code == 0 else { throw FileQuarantineError.failed(path: path, code: code) }
        guard current == value else { throw FileQuarantineError.different(path: path) }
    }

    // MARK: Names "._name"

    /// exFAT and FAT keep the attributes of "name" in "._name". The system cannot mark a file with
    /// such a name, and a folder with it leaves another "._" file behind when it is removed.
    func reservesAttributeNames(in directory: Int32) -> Bool { calls.storage(directory) == .attributeFiles }

    static func requireNoReservedName(in path: String) throws {
        for component in path.unicodeScalars.split(separator: "/") where component.starts(with: "._".unicodeScalars) {
            throw FileQuarantineError.reservedName(String(component))
        }
    }

    /// Call it before anything is created on the volume of `directory`.
    func requireNoReservedNames(in paths: [String], on directory: Int32) throws {
        guard reservesAttributeNames(in: directory) else { return }
        for path in paths { try Self.requireNoReservedName(in: path) }
    }

    /// True if the volume itself keeps the attributes of another item in this file "._name".
    func isAttributeFile(_ descriptor: Int32) -> Bool { calls.read(descriptor).code == EPERM }

    /// Moving a marked item to exFAT or FAT can overwrite another app's ordinary file "._name".
    /// FileManager never lists these names, so the collision check has to look for them separately.
    func requireFreeAttributeName(for name: String, in folder: FileExchange.Directory) throws {
        guard calls.storage(folder.descriptor) != .supported else { return }
        try FileExchange.requireNoOrdinaryAttributeFile(
            for: name, in: folder.descriptor, at: folder.url.appendingPathComponent(name))
    }

    /// Opens a regular file or a folder without following links.
    private static func open(_ path: String, in root: Int32) throws -> FileExchange.OpenFile {
        var current = FileExchange.OpenFile(dup(root))
        let components = path.unicodeScalars.split(separator: "/").map(String.init)
        for (index, component) in components.enumerated() {
            let folder = index < components.count - 1 ? O_DIRECTORY : 0
            let next = withExtendedLifetime(current) {
                openat(current.descriptor, component, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC | folder)
            }
            guard next >= 0 else { throw FileQuarantineError.failed(path: path, code: errno) }
            current = FileExchange.OpenFile(next)
        }
        var info = stat()
        guard !components.isEmpty else { throw FileQuarantineError.unsupported(path: path) }
        guard fstat(current.descriptor, &info) == 0 else { throw FileQuarantineError.failed(path: path, code: errno) }
        guard [S_IFREG, S_IFDIR].contains(info.st_mode & S_IFMT) else { throw FileQuarantineError.unsupported(path: path) }
        return current
    }

    private static func readAttribute(_ descriptor: Int32) -> (value: Data, code: Int32) {
        let size = fgetxattr(descriptor, name, nil, 0, 0, 0)
        guard size >= 0 else { return (Data(), errno) }
        // One more byte, so that a value that grew in the meantime is not cut off.
        var value = Data(count: size + 1)
        let count = value.withUnsafeMutableBytes { fgetxattr(descriptor, name, $0.baseAddress, $0.count, 0, 0) }
        guard count >= 0 else { return (Data(), errno) }
        return count == size ? (value.prefix(count), 0) : (Data(), EAGAIN)
    }

    /// If the volume does not answer, every error counts.
    private static func storage(of descriptor: Int32) -> Storage {
        var volume = statfs()
        guard fstatfs(descriptor, &volume) == 0 else { return .supported }
        let type = withUnsafeBytes(of: volume.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        if type == "exfat" || type == "msdos" { return .attributeFiles }
        var request = attrlist()
        request.bitmapcount = u_short(ATTR_BIT_MAP_COUNT)
        request.volattr = attrgroup_t(ATTR_VOL_INFO) | attrgroup_t(ATTR_VOL_CAPABILITIES)
        // The length of the reply, four capability words and four words that say which are valid.
        var reply = [UInt32](repeating: 0, count: 9)
        let result = withUnsafePointer(to: &volume.f_mntonname) { path in
            path.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) {
                getattrlist($0, &request, &reply, reply.count * MemoryLayout<UInt32>.size, 0)
            }
        }
        let attributes = UInt32(VOL_CAP_INT_EXTENDED_ATTR)
        guard result == 0, reply[6] & attributes != 0 else { return .supported }
        return reply[2] & attributes != 0 ? .supported : .unknown
    }
}

/// Where FTP and SFTP downloads get their quarantine.
///
/// Downloads are marked like those of a browser, because a server is as untrusted as a website and
/// Gatekeeper checks only marked items. The app marks them itself: LSFileQuarantineEnabled would
/// also mark every ordinary copy that the app creates. The value names no URL, server, user or
/// path, because it stays with the file wherever it is copied.
struct FileQuarantineSource: Sendable {
    private let load: @Sendable () throws -> FileQuarantine?

    init(_ load: @escaping @Sendable () throws -> FileQuarantine?) { self.load = load }

    /// The same value for every item of one download.
    static func fixed(_ quarantine: FileQuarantine) -> Self { Self { quarantine } }

    /// Call it before the transfer: nothing may be downloaded without a quarantine.
    func make() throws -> FileQuarantine {
        let quarantine: FileQuarantine?
        do { quarantine = try load() } catch { throw FileQuarantineError.unavailable(error.localizedDescription) }
        guard let quarantine, !quarantine.value.isEmpty else {
            throw FileQuarantineError.unavailable(nil)
        }
        return quarantine
    }

    /// The system creates the value on a private empty file. It also records the download, so only
    /// the default factories of the connection managers may use this.
    static let native = Self {
        let url = FileManager.default.temporaryDirectory
            .appendingPathComponent("RangeCommander-quarantine-\(UUID().uuidString)")
        let file = FileExchange.OpenFile(open(url.path, O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600))
        guard file.descriptor >= 0 else { throw FileQuarantineError.failed(path: url.path, code: errno) }
        defer { withExtendedLifetime(file) { _ = FileExchange.remove(url.path, in: AT_FDCWD, ifSameAs: file.descriptor) } }
        var values = URLResourceValues(), item = url
        values.quarantineProperties = [kLSQuarantineTypeKey as String: kLSQuarantineTypeOtherDownload as String]
        try item.setResourceValues(values)
        // The open file proves that the system marked this file. The agent name may be missing.
        guard let quarantine = try FileQuarantine(of: file.descriptor, at: url) else { return nil }
        let fields = String(decoding: quarantine.value, as: UTF8.self).split(separator: ";", omittingEmptySubsequences: false)
        guard fields.count >= 3, let flags = UInt32(fields[0], radix: 16), flags != 0 else { return nil }
        return quarantine
    }
}

enum FileQuarantineError: LocalizedError, Equatable {
    case failed(path: String, code: Int32)
    /// The item has another mark, although no call failed.
    case different(path: String)
    /// The item is neither a regular file nor a folder.
    case unsupported(path: String)
    case reservedName(String)
    /// Nil if the system created no usable mark.
    case unavailable(String?)

    var errorDescription: String? { message() }

    func message(locale: Locale = .current) -> String {
        func string(_ key: String, _ path: String, _ reason: String) -> String {
            L10n.string(key, locale: locale, path, reason)
        }
        return switch self {
        case .failed(let path, let code):
            string("file.error.quarantine", path, FileManagerError.reason(code, locale: locale))
        case .different(let path):
            string("file.error.quarantine", path, L10n.string("file.error.quarantine.different", locale: locale))
        case .unsupported(let path):
            string("file.error.quarantine", path, L10n.string("file.error.quarantine.unsupported", locale: locale))
        case .reservedName(let name): L10n.string("file.error.quarantineName", locale: locale, name)
        case .unavailable(let reason):
            L10n.string("file.error.quarantineUnavailable", locale: locale,
                        reason ?? L10n.string("file.error.quarantine.missing", locale: locale))
        }
    }

    /// The same failure, but at the place that `newURL` returns.
    func reported(at newURL: (URL) -> URL?) -> Self {
        func newPath(_ path: String) -> String { newURL(URL(exactPath: path))?.path ?? path }
        return switch self {
        case .failed(let path, let code): .failed(path: newPath(path), code: code)
        case .different(let path): .different(path: newPath(path))
        case .unsupported(let path): .unsupported(path: newPath(path))
        case .reservedName, .unavailable: self
        }
    }
}
