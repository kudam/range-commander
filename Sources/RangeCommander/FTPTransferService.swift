import Foundation

/// The folders one upload created with MKD and the names it wrote into each (#197). A
/// name this operation has not written cannot exist in such a folder, so uploading into
/// it needs no listing. Every other check asks the server. Only FTP reads this.
final class RemoteOperationFolders: @unchecked Sendable {
    /// Set by `FTPTransferService` only for the duration of one of its requests.
    @TaskLocal static var current: RemoteOperationFolders?

    private let lock = NSLock()
    private var created: [Data: Set<String>] = [:]

    /// The names this operation wrote into `folder`, or nil when it did not create the folder.
    func namesWritten(in folder: String) -> Set<String>? { lock.withLock { created[Self.key(folder)] } }

    func didCreateFolder(named name: String, in parent: String) {
        lock.withLock {
            _ = created[Self.key(parent)]?.insert(name)
            created[Self.key(RemotePath.child(parent, name))] = []
        }
    }

    func didWrite(_ name: String, in folder: String) {
        lock.withLock { _ = created[Self.key(folder)]?.insert(name) }
    }

    private static func key(_ path: String) -> Data {
        var bytes = Data(RemotePath.withLeadingSlash(path).utf8)
        while bytes.count > 1, bytes.last == UInt8(ascii: "/") { bytes.removeLast() }
        return bytes
    }
}

struct FTPTransferService: RemoteTransferService {
    let service: FTPConnectionService
    let session: RemoteSession
    /// The folders the current upload created; nil outside a transfer or deletion.
    var createdFolders: RemoteOperationFolders?
    private func url(_ path: String) throws -> RemoteURL { try RemoteURL(location: session.location, path: path) }
    func scoped(_ folders: RemoteOperationFolders) -> any RemoteTransferService {
        var copy = self
        copy.createdFolders = folders
        return copy
    }
    /// Binds the folders only to this request, never to callbacks the engine runs between requests.
    private func recording<T>(_ body: nonisolated(nonsending) () async throws -> T) async rethrows -> T {
        try await RemoteOperationFolders.$current.withValue(createdFolders, operation: body)
    }
    func list(_ path: String) async throws -> [RemoteEntry] { try await service.list(url(path), session: session) }
    func siblingNames(_ path: String) async throws -> [String] {
        let listing = try await service.listing(url(path), session: session)
        guard listing.isExact else { throw FTPConnectionError.exactLookupUnavailable }
        return try listing.lookupEntries(of: path).map(\.name)
    }
    /// MLST of the path itself; a server without MLST lists the parent folder (#197).
    func stat(_ path: String) async throws -> RemoteEntry? { try await service.entry(at: url(path), session: session) }
    /// The child as the complete listing of its folder, taken just before, describes it.
    func plannedEntry(_ path: String, listed entry: RemoteEntry) async throws -> RemoteEntry? { entry }
    /// The connection's start folder was listed when it connected, so it exists.
    func requireExactLookup() async throws {
        try await service.requireExactLookup(in: url(session.location.path), session: session)
    }
    var quarantine: FileQuarantineSource { service.quarantine }
    func read(_ path: String, to local: URL, quarantine: FileQuarantineSource) async throws {
        _ = try await service.download(url(path), session: session, to: local, quarantine: quarantine)
    }
    /// FTP does not say where a link leads. The server follows it: if it can be listed as a
    /// folder it is refused; otherwise RETR decides whether it is a regular file.
    func linkedFile(_ path: String, link: RemoteEntry) async throws -> RemoteEntry {
        let folder: Bool
        do {
            _ = try await service.listing(url(path), session: session)
            folder = true
        } catch FTPConnectionError.cancelled {
            throw FTPConnectionError.cancelled
        } catch {
            folder = false
        }
        if folder { throw RemoteLinkError.targetIsFolder(link.name) }
        return RemoteEntry(name: link.name, isDirectory: false, size: nil, modified: link.modified, isRegularFile: true)
    }
    func readLinkedFile(_ path: String, to local: URL, quarantine: FileQuarantineSource) async throws {
        do {
            _ = try await service.download(url(path), session: session, to: local, quarantine: quarantine)
        } catch FTPConnectionError.transportFailed(let code) where [9, 19, 78].contains(code) {
            // The server refused RETR: a missing target or one that is not a regular file.
            throw RemoteLinkError.targetNotFile(RemotePath.name(path))
        }
    }
    /// The time is set once the file has its final name: the engine renames the staging name.
    func write(_ local: URL, to path: String) async throws -> RemoteFileTime {
        .afterPublication(try await recording { try await service.uploadFile(local, to: url(path), session: session) })
    }
    func setModificationTime(_ date: Date, at path: String) async throws -> RemoteFileTime {
        try await service.setModificationTime(date, of: url(path), session: session)
    }
    func mkdir(_ path: String) async throws {
        try await recording { try await service.createDirectory(at: url(RemotePath.parent(path)), named: RemotePath.name(path), session: session) }
    }
    func rename(_ source: String, to destination: String, replace: Bool) async throws { try await service.rename(url(source), to: url(destination), session: session, replace: replace) }
    /// The target is replaced only while the listing that `rename` reads just before RNFR/RNTO
    /// shows a target `accepting` approves (#250). The error names `source` exactly as the engine
    /// passed it.
    func rename(_ source: String, to destination: String, replace: Bool,
                accepting: (@Sendable (RemoteEntry?) -> Bool)?) async throws {
        do {
            try await service.rename(url(source), to: url(destination), session: session, replace: replace, accepting: accepting)
        } catch RemoteTransferError.targetChangedBeforeReplace {
            throw RemoteTransferError.targetChangedBeforeReplace(source)
        }
    }
    func remove(_ path: String, directory: Bool) async throws { try await remove(path, directory: directory, expected: nil) }
    /// A file is deleted only while the read that `deleteFile` makes just before DELE still shows
    /// `expected` (#249). The error names `path` exactly as the engine planned it.
    func remove(_ path: String, directory: Bool, expected: RemoteEntry?) async throws {
        if directory { return try await service.removeDirectory(url(path), session: session) }
        do {
            try await service.deleteFile(url(path), session: session, expected: expected)
        } catch RemoteTransferError.changedDuringDeletion {
            throw RemoteTransferError.changedDuringDeletion(path)
        }
    }
}
