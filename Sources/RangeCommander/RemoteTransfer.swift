import Foundation
import Darwin
import LibCurlBridge
import LibSSH2Bridge

// Scoped to one request; C calls this only on its transport's worker thread.
enum NetworkTransferProgress {
    @TaskLocal static var current: (@Sendable (Int64) -> Void)?
}
final class NetworkProgressContext: @unchecked Sendable {
    let report: @Sendable (Int64) -> Void
    init(_ report: @escaping @Sendable (Int64) -> Void) { self.report = report }
}
let networkProgressCallback: @convention(c) (UnsafeMutableRawPointer?, UInt64) -> Void = { context, bytes in
    guard let context else { return }
    Unmanaged<NetworkProgressContext>.fromOpaque(context).takeUnretainedValue().report(Int64(clamping: bytes))
}

enum RemotePath {
    // A slash followed by a combining mark is not a standalone Swift Character.
    static func components(_ path: String) -> [String] {
        path.unicodeScalars.split(separator: "/").map(String.init)
    }

    static func isAbsolute(_ path: String) -> Bool { path.unicodeScalars.first == "/" }

    static func withLeadingSlash(_ path: String) -> String {
        isAbsolute(path) ? path : "/" + path
    }

    // Whitespace belongs to the server name. Only trim text at user input boundaries.
    static func absolute(_ path: String) throws -> String {
        for name in components(path) {
            try validateCharacters(name)
        }
        return withLeadingSlash(path)
    }

    static func validateCharacters(_ name: some StringProtocol) throws {
        if name.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) {
            throw RemoteURLError.unsafeName(String(name))
        }
    }

    static func validateName(_ name: String) throws {
        try validateCharacters(name)
        guard !name.isEmpty, name != ".", name != "..", !name.unicodeScalars.contains("/"), !name.unicodeScalars.contains("\\") else {
            throw SFTPConnectionError.invalidRemoteName
        }
    }
    static func child(_ parent: String, _ name: String) -> String { parent == "/" ? "/" + name : parent + "/" + name }
    // File URLs can decompose Unicode on macOS. Split server paths on the slash scalar.
    static func parent(_ path: String) -> String {
        let scalars = path.unicodeScalars
        guard let end = scalars.lastIndex(where: { $0 != "/" }),
              let slash = scalars[..<end].lastIndex(of: "/"), slash != scalars.startIndex else { return "/" }
        return String(scalars[..<slash])
    }

    static func name(_ path: String) -> String {
        components(path).last ?? "/"
    }

    /// Whether `path` is `root` or lies below it, compared by UTF-8 bytes: Swift strings would
    /// accept a sibling whose name is only canonically equivalent to the root (#260).
    static func contains(_ path: String, root: String) -> Bool {
        var root = Array(root.utf8)
        while root.count > 1, root.last == UInt8(ascii: "/") { root.removeLast() }
        if root.isEmpty || root == [UInt8(ascii: "/")] { return path.utf8.first == UInt8(ascii: "/") }
        return path.utf8.elementsEqual(root) || path.utf8.starts(with: root + [UInt8(ascii: "/")])
    }

    static func url(_ path: String, at location: RemoteLocation) throws -> URL {
        let endpoint = try RemoteLocation(scheme: location.scheme, host: location.host, port: location.port, path: path)
        guard let url = endpoint.url else { throw FTPConnectionError.invalidLocation }
        return url
    }

    // Keep ASCII requests unchanged (#263), even for rare aliases such as K and the Kelvin sign.
    static func needsSiblingLookup(_ name: String) -> Bool {
        name.utf8.contains { $0 >= 128 }
    }

    // Swift String keys group canonical equivalents. Keep the first spelling for byte comparison.
    static func ambiguousNames(_ names: [String]) -> Set<String> {
        var seen = Set<String>(), ambiguous = Set<String>()
        for name in names {
            let first = seen.insert(name)
            if !first.inserted, !first.memberAfterInsert.utf8.elementsEqual(name.utf8) { ambiguous.insert(name) }
        }
        return ambiguous
    }
}

/// What an upload did with the local file's modification time (#215).
enum RemoteFileTime: Sendable, Equatable {
    /// The server confirmed the local modification time.
    case kept
    /// The server keeps its own time (for example, FTP without MFMT). No warning.
    case unsupported
    /// The server refused it. The file itself is complete.
    case notKept
    /// Set with `setModificationTime` once the file has its final name.
    case afterPublication(Date)
}

/// Only the operations used by copy and server mutations. No virtual filesystem.
protocol RemoteTransferService: Sendable {
    /// Every entry of the folder. Throws, naming the folder, when the server listed
    /// an entry that had to be skipped, so a tree is never planned from part of a folder.
    func list(_ path: String) async throws -> [RemoteEntry]
    func siblingNames(_ path: String) async throws -> [String]
    func stat(_ path: String) async throws -> RemoteEntry?
    /// Where this connection gets the quarantine of its downloads.
    var quarantine: FileQuarantineSource { get }
    func read(_ path: String, to local: URL, quarantine: FileQuarantineSource) async throws
    /// Uploads `local` to `path` and says what became of its modification time.
    @discardableResult
    func write(_ local: URL, to path: String) async throws -> RemoteFileTime
    /// The same upload requesting `permissions` instead of the local file's bits (#219). FTP has
    /// no modes: the server decides, as for every other upload.
    @discardableResult
    func write(_ local: URL, to path: String, permissions: mode_t) async throws -> RemoteFileTime
    /// Sets the modification time of the uploaded file at its final `path` (#215).
    /// Throws only when the operation was cancelled or the connection was lost.
    func setModificationTime(_ date: Date, at path: String) async throws -> RemoteFileTime
    func mkdir(_ path: String) async throws
    /// A folder created for an upload, requesting these permission bits where the
    /// protocol has them (SFTP). FTP has no modes and creates a plain folder.
    func mkdir(_ path: String, permissions: mode_t) async throws
    func rename(_ source: String, to destination: String, replace: Bool) async throws
    /// The same rename; `accepting` is the edit upload's approved state of the target it replaces
    /// (#236). A service that reads the target again just before renaming over it applies
    /// `accepting` to that read (nil: nothing there) and throws `targetChangedBeforeReplace(source)`
    /// without renaming when it is refused (#250). By default no further read is checked.
    func rename(_ source: String, to destination: String, replace: Bool,
                accepting: (@Sendable (RemoteEntry?) -> Bool)?) async throws
    func remove(_ path: String, directory: Bool) async throws
    /// The same removal; for a file, `expected` is its planned entry (#249). A service that reads
    /// the file again just before removing it compares that read with `expected`, as
    /// `RemoteEntry.isUnchanged(fromPlanned:)` does, and throws `changedDuringDeletion(path)`
    /// without removing anything when it differs. By default no further read is compared.
    func remove(_ path: String, directory: Bool, expected: RemoteEntry?) async throws
    /// Throws when this connection cannot look up names exactly (FTP without MLSD).
    /// Deletion and upload need an exact lookup.
    func requireExactLookup() async throws
    /// The regular file that the selected link `link` at `path` leads to, or `RemoteLinkError`.
    /// Only for a link the user selected itself, never for one inside a tree (#44, #190).
    func linkedFile(_ path: String, link: RemoteEntry) async throws -> RemoteEntry
    /// Downloads the regular file that the selected link at `path` leads to.
    func readLinkedFile(_ path: String, to local: URL, quarantine: FileQuarantineSource) async throws
    /// This service for one transfer or deletion that records the folders it creates (#197).
    func scoped(_ folders: RemoteOperationFolders) -> any RemoteTransferService
    /// A child found in the listing `entry` while planning a tree: by default looked up again.
    func plannedEntry(_ path: String, listed entry: RemoteEntry) async throws -> RemoteEntry?
}

extension RemoteEntry {
    /// A planned item that is not a folder is unchanged when its kind is the same and every size
    /// and modification time its plan has is the same now. A value the plan lacks (a server that
    /// does not report it) is not compared; a value the plan has but `self` lacks is a change.
    func isUnchanged(fromPlanned planned: RemoteEntry) -> Bool {
        isDirectory == planned.isDirectory && isRegularFile == planned.isRegularFile
            && isSymbolicLink == planned.isSymbolicLink
            && (planned.size == nil || size == planned.size)
            && (planned.modified == nil || modified == planned.modified)
    }
}

extension RemoteTransferService {
    func siblingNames(_ path: String) async throws -> [String] { try await list(path).map(\.name) }

    func conflictingSibling(_ name: String, in parent: String, excluding source: String? = nil) async throws -> String? {
        guard RemotePath.needsSiblingLookup(name) else { return nil }
        return try await siblingNames(parent).first { sibling in
            sibling == name && !sibling.utf8.elementsEqual(name.utf8)
                && !(source?.utf8.elementsEqual(sibling.utf8) ?? false)
        }
    }

    func createUserDirectory(named name: String, in parent: String) async throws {
        try RemotePath.validateName(name)
        if let sibling = try await conflictingSibling(name, in: parent) {
            throw FTPConnectionError.remoteNameCollision(sibling)
        }
        try await mkdir(RemotePath.child(parent, name))
    }

    func renameUserItem(_ source: String, to name: String, in parent: String) async throws {
        try RemotePath.validateName(name)
        let destination = RemotePath.child(parent, name)
        guard try await conflictingSibling(name, in: parent, excluding: RemotePath.name(source)) == nil,
              try await stat(destination) == nil else { throw SFTPConnectionError.destinationAlreadyExists }
        try await rename(source, to: destination, replace: false)
    }

    func requireExactLookup() async throws {}
    /// SFTP and test services: the engine's own `stat` just before is the last comparison.
    func remove(_ path: String, directory: Bool, expected: RemoteEntry?) async throws {
        try await remove(path, directory: directory)
    }
    /// SFTP and test services: the engine's own `stat` just before is the last check.
    func rename(_ source: String, to destination: String, replace: Bool,
                accepting: (@Sendable (RemoteEntry?) -> Bool)?) async throws {
        try await rename(source, to: destination, replace: replace)
    }
    /// SFTP and test services look everything up on the server.
    func scoped(_ folders: RemoteOperationFolders) -> any RemoteTransferService { self }
    func plannedEntry(_ path: String, listed entry: RemoteEntry) async throws -> RemoteEntry? { try await stat(path) }
    func mkdir(_ path: String, permissions: mode_t) async throws { try await mkdir(path) }
    func write(_ local: URL, to path: String, permissions: mode_t) async throws -> RemoteFileTime { try await write(local, to: path) }
    func setModificationTime(_ date: Date, at path: String) async throws -> RemoteFileTime { .unsupported }
    func linkedFile(_ path: String, link: RemoteEntry) async throws -> RemoteEntry { throw RemoteTransferError.unsupportedEntry(path) }
    func readLinkedFile(_ path: String, to local: URL, quarantine: FileQuarantineSource) async throws {
        throw RemoteTransferError.unsupportedEntry(path)
    }
}

struct SFTPTransferService: RemoteTransferService {
    let service: SFTPConnectionService
    func list(_ path: String) async throws -> [RemoteEntry] {
        try await service.listing(directory: path).completeEntries(of: path)
    }
    /// Only names, never a plan: a panel entered through a link to a folder (#190) has that
    /// link as its path, so the lookup lists the folder the link leads to, as the panel did.
    func siblingNames(_ path: String) async throws -> [String] {
        try await service.listing(directory: path, followingLink: true).lookupEntries(of: path).map(\.name)
    }
    func stat(_ path: String) async throws -> RemoteEntry? { try await service.metadata(at: path) }
    var quarantine: FileQuarantineSource { service.quarantine }
    func read(_ path: String, to local: URL, quarantine: FileQuarantineSource) async throws {
        _ = try await service.download(remotePath: path, to: local, quarantine: quarantine)
    }
    /// The time is set on the open remote file, which the rename to its final name keeps.
    func write(_ local: URL, to path: String) async throws -> RemoteFileTime {
        try await service.upload(localFile: local, remotePath: path) ? .kept : .notKept
    }
    func write(_ local: URL, to path: String, permissions: mode_t) async throws -> RemoteFileTime {
        try await service.upload(localFile: local, remotePath: path, permissions: permissions) ? .kept : .notKept
    }
    func mkdir(_ path: String) async throws { try await service.createDirectory(at: RemotePath.parent(path), named: RemotePath.name(path)) }
    func mkdir(_ path: String, permissions: mode_t) async throws {
        try await service.createDirectory(at: RemotePath.parent(path), named: RemotePath.name(path), permissions: permissions)
    }
    func rename(_ source: String, to destination: String, replace: Bool) async throws { try await service.rename(source, to: destination, replace: replace) }
    func remove(_ path: String, directory: Bool) async throws { try await service.remove(path, directory: directory) }
    func linkedFile(_ path: String, link: RemoteEntry) async throws -> RemoteEntry {
        guard let target = try await service.linkTarget(at: path) else { throw RemoteLinkError.targetNotFile(link.name) }
        if target.isDirectory { throw RemoteLinkError.targetIsFolder(link.name) }
        guard target.isRegularFile else { throw RemoteLinkError.targetNotFile(link.name) }
        return RemoteEntry(name: link.name, isDirectory: false, size: target.size, modified: target.modified, isRegularFile: true)
    }
    func readLinkedFile(_ path: String, to local: URL, quarantine: FileQuarantineSource) async throws {
        do {
            _ = try await service.download(remotePath: path, to: local, quarantine: quarantine, followingLink: true)
        } catch SFTPConnectionError.remoteEntryIsNotARegularFile, SFTPConnectionError.remoteEntryMissing {
            // The link changed after it was planned.
            throw RemoteLinkError.targetNotFile(RemotePath.name(path))
        }
    }
}
