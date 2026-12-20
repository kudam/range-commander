import Foundation
import LibCurlBridge

protocol FTPTransportBackend: Sendable {
    func connect(to location: RemoteLocation, credentials: SessionCredentials, options: FTPConnectionOptions) async throws -> RemoteSession
    func list(_ directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> [RemoteEntry]
    /// The entries a panel can show, with the records it skipped.
    func listing(_ directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> RemoteListing
    /// The entry at `item` itself (a link stays a link), or nil when nothing is there.
    func entry(at item: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> RemoteEntry?
    /// Throws `exactLookupUnavailable` when the server cannot look up names in `directory` exactly.
    func requireExactLookup(in directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws
    /// Where this backend gets the quarantine of its downloads.
    var quarantine: FileQuarantineSource { get }
    func download(_ file: RemoteURL, session: RemoteSession, to localURL: URL, quarantine: FileQuarantineSource,
                  options: FTPConnectionOptions) async throws -> TransferResult
    /// Returns false when the server could not set the local modification time on the final name (#215).
    @discardableResult
    func upload(_ localFile: URL, toDirectory directory: RemoteURL, session: RemoteSession, replacingExisting: Bool, options: FTPConnectionOptions) async throws -> Bool
    /// Returns the modification time of the file it uploaded, from its open descriptor.
    @discardableResult
    func uploadFile(_ localFile: URL, to target: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> Date
    /// MFMT of the file's final name when FEAT lists it (#215). Only a 213 reply confirms the time.
    func setModificationTime(_ date: Date, of file: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> RemoteFileTime
    func createDirectory(at parent: RemoteURL, named name: String, session: RemoteSession, options: FTPConnectionOptions) async throws
    /// Deletes the file. With `expected`, only while the entry read just before DELE is unchanged
    /// from it (`RemoteEntry.isUnchanged(fromPlanned:)`); otherwise throws `changedDuringDeletion`.
    func deleteFile(_ file: RemoteURL, session: RemoteSession, expected: RemoteEntry?, options: FTPConnectionOptions) async throws
    func rename(_ source: RemoteURL, to destination: RemoteURL, session: RemoteSession, replace: Bool, options: FTPConnectionOptions) async throws
    /// The same rename. With `accepting`, the target found by the listing read just before RNTO
    /// (nil: nothing there) is replaced only if `accepting` approves it; otherwise nothing is
    /// renamed and `targetChangedBeforeReplace(source.path)` is thrown (#250).
    func rename(_ source: RemoteURL, to destination: RemoteURL, session: RemoteSession, replace: Bool,
                accepting: (@Sendable (RemoteEntry?) -> Bool)?, options: FTPConnectionOptions) async throws
    func removeDirectory(_ directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws
    func disconnect(_ session: RemoteSession) async
}

extension FTPTransportBackend {
    func listing(_ directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> RemoteListing {
        RemoteListing(entries: try await list(directory, session: session, options: options))
    }
    func requireExactLookup(in directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws {}
    func entry(at item: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> RemoteEntry? {
        try await listedEntry(at: item, session: session, options: options)
    }
    /// The entry looked up in a complete listing of its folder, as before MLST was used.
    /// LIST is a best effort: enough to download one regular file or a selected link,
    /// never to prove that a name is free or what a folder contains.
    func listedEntry(at item: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> RemoteEntry? {
        let parent = RemotePath.parent(item.path), name = RemotePath.name(item.path)
        let listing = try await listing(try RemoteURL(location: item.location, path: parent), session: session, options: options)
        let matches = try listing.lookupEntries(of: parent).filter { $0.name.utf8.elementsEqual(name.utf8) }
        guard matches.count <= 1 else { throw FTPConnectionError.uploadTargetAmbiguous(name) }
        guard listing.isExact || matches.first?.isRegularFile == true || matches.first?.isSymbolicLink == true else {
            throw FTPConnectionError.exactLookupUnavailable
        }
        return matches.first
    }
    func uploadFile(_ localFile: URL, to target: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> Date { throw FTPConnectionError.unsupportedMutation }
    func setModificationTime(_ date: Date, of file: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> RemoteFileTime { .unsupported }
    func rename(_ source: RemoteURL, to destination: RemoteURL, session: RemoteSession, replace: Bool, options: FTPConnectionOptions) async throws { throw FTPConnectionError.unsupportedMutation }
    /// A backend that reads nothing before renaming leaves the last check to the engine.
    func rename(_ source: RemoteURL, to destination: RemoteURL, session: RemoteSession, replace: Bool,
                accepting: (@Sendable (RemoteEntry?) -> Bool)?, options: FTPConnectionOptions) async throws {
        try await rename(source, to: destination, session: session, replace: replace, options: options)
    }
    func removeDirectory(_ directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws { throw FTPConnectionError.unsupportedMutation }
    func upload(_ localFile: URL, toDirectory directory: RemoteURL, session: RemoteSession, replacingExisting: Bool, options: FTPConnectionOptions) async throws -> Bool {
        throw FTPConnectionError.unsupportedMutation
    }

    func createDirectory(at parent: RemoteURL, named name: String, session: RemoteSession, options: FTPConnectionOptions) async throws {
        throw FTPConnectionError.unsupportedMutation
    }

    func deleteFile(_ file: RemoteURL, session: RemoteSession, expected: RemoteEntry?, options: FTPConnectionOptions) async throws {
        throw FTPConnectionError.unsupportedMutation
    }
}

struct UnavailableFTPTransportBackend: FTPTransportBackend {
    func connect(to location: RemoteLocation, credentials: SessionCredentials, options: FTPConnectionOptions) async throws -> RemoteSession {
        try Task.checkCancellation()
        throw FTPConnectionError.unsupportedDirectoryListing
    }

    func list(_ directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> [RemoteEntry] {
        throw FTPConnectionError.unsupportedDirectoryListing
    }

    var quarantine: FileQuarantineSource { FileQuarantineSource { nil } }

    func download(_ file: RemoteURL, session: RemoteSession, to localURL: URL, quarantine: FileQuarantineSource,
                  options: FTPConnectionOptions) async throws -> TransferResult {
        throw FTPConnectionError.unsupportedDirectoryListing
    }

    func createDirectory(at parent: RemoteURL, named name: String, session: RemoteSession, options: FTPConnectionOptions) async throws {
        throw FTPConnectionError.unsupportedMutation
    }

    func deleteFile(_ file: RemoteURL, session: RemoteSession, expected: RemoteEntry?, options: FTPConnectionOptions) async throws {
        throw FTPConnectionError.unsupportedMutation
    }

    func disconnect(_ session: RemoteSession) async {}
}

private final class LibcurlCancellationToken: @unchecked Sendable {
    let pointer: OpaquePointer
    let progress = NetworkTransferProgress.current.map(NetworkProgressContext.init)
    private let lock = NSLock()
    private var cancelled = false
    var isCancelled: Bool { lock.withLock { cancelled } }

    init?() {
        guard let pointer = rc_ftp_cancellation_create() else { return nil }
        self.pointer = pointer
        if let progress { rc_ftp_cancellation_progress(pointer, networkProgressCallback, Unmanaged.passUnretained(progress).toOpaque()) }
    }

    func cancel() {
        lock.withLock { cancelled = true }
        rc_ftp_cancellation_cancel(pointer)
    }

    deinit {
        rc_ftp_cancellation_destroy(pointer)
    }
}

/// The one libcurl handle of a session (#197). It keeps the control connection between
/// requests, which use it one at a time in the order they arrive. A request that still
/// waits can be cancelled without touching the handle; a running one is cancelled through
/// its progress callback. After any failure the connection's state is unknown, so the
/// handle is discarded and the next request logs in again.
private final class FTPRequestLane: @unchecked Sendable {
    private struct Waiter {
        let id: UInt64
        let continuation: CheckedContinuation<Void, Error>
    }
    private final class Handle: @unchecked Sendable {
        let pointer: OpaquePointer
        init(_ pointer: OpaquePointer) { self.pointer = pointer }
    }
    private enum CheckOut { case handle(Handle), closed, unavailable }

    private let lock = NSLock()
    private var handle: Handle?
    private var busy = false
    private var closed = false
    private var waiters: [Waiter] = []
    private var lastWaiterID: UInt64 = 0
    private var onQueued: (@Sendable () -> Void)?

    deinit { Self.destroyInBackground(handle) }

    func setQueuedObserver(_ handler: (@Sendable () -> Void)?) {
        lock.withLock { onQueued = handler }
    }

    /// Runs `body` with the handle once every earlier request of the session has finished.
    func run(_ cancellation: LibcurlCancellationToken, _ body: @escaping @Sendable (OpaquePointer) -> Int32) async throws -> Int32 {
        try await acquire()
        // A detached task: the blocking libcurl call never runs on an actor, and the
        // lane is released even when the caller is cancelled.
        return try await Task.detached(priority: .userInitiated) { [self] in
            switch checkOut() {
            case .closed:
                release(failed: true)
                throw FTPConnectionError.notConnected
            case .unavailable:
                release(failed: true)
                return 2 // CURLE_FAILED_INIT
            case .handle(let handle):
                // Cancelled while waiting: the connection was not used.
                if cancellation.isCancelled {
                    release(failed: false)
                    return 42 // CURLE_ABORTED_BY_CALLBACK, as for a running request
                }
                let result = body(handle.pointer)
                release(failed: result != 0)
                return result
            }
        }.value
    }

    /// No request starts after this. Waiting requests fail; a running one keeps the
    /// handle until it ends, and the handle is closed then.
    func close() {
        let (waiting, idle): ([Waiter], Handle?) = lock.withLock {
            closed = true
            defer { waiters = [] }
            guard !busy else { return (waiters, nil) }
            defer { handle = nil }
            return (waiters, handle)
        }
        for waiter in waiting { waiter.continuation.resume(throwing: FTPConnectionError.notConnected) }
        Self.destroyInBackground(idle)
    }

    private func acquire() async throws {
        let id = lock.withLock { lastWaiterID += 1; return lastWaiterID }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
                lock.lock()
                if closed {
                    lock.unlock()
                    continuation.resume(throwing: FTPConnectionError.notConnected)
                } else if Task.isCancelled {
                    lock.unlock()
                    continuation.resume(throwing: CancellationError())
                } else if !busy {
                    busy = true
                    lock.unlock()
                    continuation.resume()
                } else {
                    waiters.append(Waiter(id: id, continuation: continuation))
                    let observer = onQueued
                    onQueued = nil
                    lock.unlock()
                    observer?()
                }
            }
        } onCancel: {
            let waiter: Waiter? = lock.withLock {
                guard let index = waiters.firstIndex(where: { $0.id == id }) else { return nil }
                return waiters.remove(at: index)
            }
            waiter?.continuation.resume(throwing: CancellationError())
        }
    }

    private func checkOut() -> CheckOut {
        lock.withLock {
            if closed { return .closed }
            if handle == nil, let pointer = rc_ftp_handle_create() { handle = Handle(pointer) }
            return handle.map(CheckOut.handle) ?? .unavailable
        }
    }

    /// Called by the request that holds the lane. The handle is closed before the next
    /// request starts, so a session never has two.
    private func release(failed: Bool) {
        let discarded: Handle? = lock.withLock {
            guard failed || closed else { return nil }
            defer { handle = nil }
            return handle
        }
        if let discarded { rc_ftp_handle_destroy(discarded.pointer) }
        let next: Waiter? = lock.withLock {
            let next = waiters.isEmpty ? nil : waiters.removeFirst()
            busy = next != nil
            return next
        }
        next?.continuation.resume()
    }

    /// Closing a healthy connection waits a few seconds at most for the reply to QUIT.
    private static func destroyInBackground(_ handle: Handle?) {
        guard let handle else { return }
        DispatchQueue.global(qos: .utility).async { rc_ftp_handle_destroy(handle.pointer) }
    }
}

/// Response lines of one command request, for reading the reply to MLST.
private final class FTPReplyBuffer: @unchecked Sendable {
    let capacity = 64 * 1024
    let bytes: UnsafeMutablePointer<CChar>
    let length: UnsafeMutablePointer<Int>
    init() {
        bytes = .allocate(capacity: capacity)
        length = .allocate(capacity: 1)
        length.initialize(to: 0)
    }
    deinit {
        bytes.deallocate()
        length.deallocate()
    }
    var data: Data { Data(bytes: bytes, count: min(length.pointee, capacity)) }
}

/// What a connected session holds: its credentials and its one libcurl handle.
private struct FTPSessionState: Sendable {
    let credentials: SessionCredentials
    let lane: FTPRequestLane
}

actor LibcurlFTPTransportBackend: FTPTransportBackend {
    private let fileManager: FileManager
    private let caFileForTesting: URL?
    private let publicationHook: FileOperationFault?
    nonisolated let quarantine: FileQuarantineSource
    private var sessions: [UUID: FTPSessionState] = [:]
    /// Sessions whose server answered MLSD, and sessions whose server rejected the command.
    private var machineListingSessions = Set<UUID>()
    private var listOnlySessions = Set<UUID>()
    /// Sessions whose server rejected MLST; they look entries up in a listing of the folder.
    private var noLookupSessions = Set<UUID>()
    /// Whether FEAT listed MFMT, asked once per session (#215).
    private var modificationTimeSessions: [UUID: Bool] = [:]

    /// `caFileForTesting` is an internal test hook; production construction always uses Apple SecTrust.
    init(quarantine: FileQuarantineSource, fileManager: FileManager = .default, caFileForTesting: URL? = nil,
         publicationHook: FileOperationFault? = nil) {
        self.quarantine = quarantine
        self.fileManager = fileManager
        self.caFileForTesting = caFileForTesting
        self.publicationHook = publicationHook
    }

    static var runtimeVersion: String? {
        rc_ftp_curl_version().map(String.init(cString:))
    }

    static func supports(_ requireTLS: Bool) -> Bool {
        rc_ftp_curl_supports(requireTLS ? 1 : 0) != 0
    }

    func connect(to location: RemoteLocation, credentials: SessionCredentials, options: FTPConnectionOptions) async throws -> RemoteSession {
        try Task.checkCancellation()
        guard location.scheme == .ftp || location.scheme == .ftps else {
            throw FTPConnectionError.invalidLocation
        }
        guard !credentials.username.isEmpty,
              [credentials.username, credentials.password].allSatisfy({ value in
                  !value.unicodeScalars.contains { $0.value < 0x20 || $0.value == 0x7f }
              }) else {
            throw FTPConnectionError.authenticationFailed
        }
        guard Self.supports(location.scheme == .ftps) else {
            throw FTPConnectionError.curlUnavailable
        }
        let session = RemoteSession(location: location, username: credentials.username)
        sessions[session.id] = FTPSessionState(credentials: credentials, lane: FTPRequestLane())
        return session
    }

    /// Every entry, or an error when the folder cannot be listed exactly and completely.
    func list(_ directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> [RemoteEntry] {
        try await listing(directory, session: session, options: options).completeEntries(of: directory.path)
    }

    /// MLSD, or LIST on a server that rejects the MLSD command itself.
    func listing(_ directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> RemoteListing {
        do {
            if !listOnlySessions.contains(session.id) {
                do {
                    return try FTPDirectoryListingParser.listing(
                        await fetchListingData(directory, session: session, format: .machine, options: options), format: .machine)
                } catch FTPConnectionError.exactLookupUnavailable {
                    // The server rejected MLSD; it can still be listed with LIST.
                }
            }
            return try FTPDirectoryListingParser.listing(
                await fetchListingData(directory, session: session, format: .unix, options: options), format: .unix)
        } catch is CancellationError {
            throw FTPConnectionError.cancelled
        } catch let error as FTPConnectionError {
            throw error
        } catch {
            throw FTPConnectionError.directoryListingFailed
        }
    }

    /// MLST of the one path over the control connection (#197); a server that rejects MLST,
    /// or answers only LIST, gets the complete listing of the folder instead.
    func entry(at item: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> RemoteEntry? {
        do {
            if !noLookupSessions.contains(session.id), !listOnlySessions.contains(session.id) {
                switch try await lookup(item, session: session, options: options) {
                case .entry(let entry): return entry
                case .missing: return nil
                case .unsupported: noLookupSessions.insert(session.id)
                }
            }
            return try await listedEntry(at: item, session: session, options: options)
        } catch is CancellationError {
            throw FTPConnectionError.cancelled
        }
    }

    /// MLST, or on a server without it the exact MLSD listing of the folder, never LIST.
    private func exactEntry(at item: RemoteURL, in parent: RemoteURL, session: RemoteSession,
                            options: FTPConnectionOptions) async throws -> RemoteEntry? {
        if !noLookupSessions.contains(session.id), !listOnlySessions.contains(session.id) {
            do {
                switch try await lookup(item, session: session, options: options) {
                case .entry(let entry): return entry
                case .missing: return nil
                case .unsupported: noLookupSessions.insert(session.id)
                }
            } catch is CancellationError {
                throw FTPConnectionError.cancelled
            }
        }
        let name = RemotePath.name(item.path)
        return try await machineLookup(parent, session: session, options: options).first { $0.name.utf8.elementsEqual(name.utf8) }
    }

    private func lookup(_ item: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> FTPDirectoryListingParser.LookupReply {
        let connection = try connection(for: session, remoteURL: item)
        try Self.validateWithinRoot(item.path, location: session.location)
        try Self.validateFTPCommandPath(item.path)
        let name = RemotePath.name(item.path)
        let parent = try RemoteURL(location: item.location, path: RemotePath.parent(item.path))
        // "*": a refused MLST (550 or 500) leaves the request and its connection usable.
        let reply = try await perform(command: "*MLST \(item.path)", in: parent, connection: connection,
                                      requireTLS: item.location.scheme == .ftps, options: options, capturingReplies: true)
        return try FTPDirectoryListingParser.lookupReply(reply, name: name)
    }

    func requireExactLookup(in directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws {
        guard !machineListingSessions.contains(session.id) else { return }
        _ = try await machineListingData(directory, session: session, options: options)
    }

    func download(_ file: RemoteURL, session: RemoteSession, to localURL: URL, quarantine: FileQuarantineSource,
                  options: FTPConnectionOptions) async throws -> TransferResult {
        let startedSecurityScope = localURL.startAccessingSecurityScopedResource()
        defer {
            if startedSecurityScope { localURL.stopAccessingSecurityScopedResource() }
        }

        do {
            let connection = try connection(for: session, remoteURL: file)
            let url = try transferURL(for: file, directoryListing: false)
            let quarantine = try quarantine.make()
            let destination = try prepareDestination(localURL, quarantine: quarantine)
            do {
                try await perform(
                    url: url,
                    connection: connection,
                    outputURL: destination.temporaryURL,
                    requireTLS: file.location.scheme == .ftps,
                    options: options
                )
                try Task.checkCancellation()
                var info = stat()
                guard fstat(destination.file.descriptor, &info) == 0 else { throw FTPConnectionError.downloadFailed }
                // This also verifies that the data went to the open hidden file.
                try await FileExchange.publishDownload(
                    destination.file.descriptor, named: destination.temporaryURL.lastPathComponent,
                    in: destination.directory.descriptor, to: destination.targetURL, quarantine: quarantine, hook: publicationHook)
                // The download is complete and verified, whether or not its hidden file can be removed.
                _ = destination.removeTemporaryFile()
                return TransferResult(destination: destination.targetURL, byteCount: Int64(info.st_size))
            } catch {
                guard destination.removeTemporaryFile() else {
                    throw FileExchange.leftBehind(destination.temporaryURL, after: error)
                }
                throw error
            }
        } catch is CancellationError {
            throw FTPConnectionError.cancelled
        } catch let error as FTPConnectionError {
            throw error
        } catch let error as FileQuarantineError {
            throw error
        } catch let error as LocalCopyExecutionFailure {
            // It says where a file was left, even after a cancellation.
            throw error
        } catch FileManagerError.destinationExists(let url) {
            throw FTPConnectionError.destinationExists(url)
        } catch {
            throw FTPConnectionError.downloadFailed
        }
    }

    func upload(_ localFile: URL, toDirectory directory: RemoteURL, session: RemoteSession, replacingExisting: Bool, options: FTPConnectionOptions) async throws -> Bool {
        let temporary = try RemoteURL(location: directory.location, path: RemotePath.child(directory.path, ".RangeCommander-upload-" + UUID().uuidString))
        let target = try RemoteURL(location: directory.location, path: RemotePath.child(directory.path, localFile.lastPathComponent))
        let modified = try await uploadFile(localFile, to: temporary, session: session, options: options)
        try Task.checkCancellation()
        try await rename(temporary, to: target, session: session, replace: replacingExisting, options: options)
        // On the final name, after the rename. The upload is complete either way.
        return (try? await setModificationTime(modified, of: target, session: session, options: options) != .notKept) ?? false
    }

    func setModificationTime(_ date: Date, of file: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> RemoteFileTime {
        do {
            let connection = try connection(for: session, remoteURL: file)
            try Self.validateWithinRoot(file.path, location: session.location)
            try Self.validateFTPCommandPath(file.path)
            let parent = try RemoteURL(location: file.location, path: RemotePath.parent(file.path))
            let requireTLS = file.location.scheme == .ftps
            let supported: Bool
            if let known = modificationTimeSessions[session.id] {
                supported = known
            } else {
                // "*": a server without FEAT answers 500 and the connection stays usable.
                let reply = try await perform(command: "*FEAT", in: parent, connection: connection, requireTLS: requireTLS,
                                              options: options, capturingReplies: true)
                supported = FTPDirectoryListingParser.features(reply).contains("MFMT")
                modificationTimeSessions[session.id] = supported
            }
            guard supported else { return .unsupported }
            guard let stamp = FTPDirectoryListingParser.machineStamp(date) else { return .notKept }
            // "*": a refused MFMT leaves the request and its connection usable.
            let reply = try await perform(command: "*MFMT \(stamp) \(file.path)", in: parent, connection: connection,
                                          requireTLS: requireTLS, options: options, capturingReplies: true)
            return FTPDirectoryListingParser.lastReply(reply, is: "213") ? .kept : .notKept
        } catch is CancellationError {
            throw FTPConnectionError.cancelled
        } catch FTPConnectionError.cancelled {
            throw FTPConnectionError.cancelled
        } catch {
            return .notKept
        }
    }

    func uploadFile(_ localFile: URL, to target: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> Date {
        let startedSecurityScope = localFile.startAccessingSecurityScopedResource()
        defer { if startedSecurityScope { localFile.stopAccessingSecurityScopedResource() } }
        guard localFile.isFileURL, localFile.host == nil, localFile.query == nil, localFile.fragment == nil else {
            throw FTPConnectionError.transferDenied
        }
        let source = localFile.standardizedFileURL
        let descriptor = Darwin.open(source.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw FTPConnectionError.uploadFailed }
        defer { _ = Darwin.close(descriptor) }
        var fileInfo = stat()
        guard Darwin.fstat(descriptor, &fileInfo) == 0,
              (fileInfo.st_mode & S_IFMT) == S_IFREG,
              fileInfo.st_size >= 0 else {
            throw FTPConnectionError.uploadFailed
        }

        let directory = try RemoteURL(location: target.location, path: RemotePath.parent(target.path))
        let connection = try connection(for: session, remoteURL: directory)
        try Self.validateWithinRoot(directory.path, location: session.location)
        let name = RemotePath.name(target.path)
        try Self.validateLeafName(name)
        let targetPath = Self.childPath(directory.path, name: name)
        try Self.validateWithinRoot(targetPath, location: session.location)
        let createdFolders = RemoteOperationFolders.current
        if let written = createdFolders?.namesWritten(in: directory.path) {
            // A folder this operation created held only the names it wrote (#197).
            guard !written.contains(name) else { throw FTPConnectionError.remoteNameCollision(name) }
        } else {
            let targetPresence = try FTPDirectoryListingParser.uploadTarget(named: name, in: await machineListingData(directory, session: session, options: options))
            switch targetPresence {
            case .directory:
                throw FTPConnectionError.remoteDirectoryCollision(name)
            case .unsupported, .ambiguous:
                throw FTPConnectionError.uploadTargetAmbiguous(name)
            case .file:
                throw FTPConnectionError.remoteNameCollision(name)
            case .absent:
                break
            }
        }
        let url = try transferURL(for: target, directoryListing: false)
        try await performUpload(url: url, connection: connection, fileDescriptor: descriptor,
                                size: Int64(fileInfo.st_size), requireTLS: directory.location.scheme == .ftps,
                                options: options)
        createdFolders?.didWrite(name, in: directory.path)
        try Task.checkCancellation()
        return Date(timeIntervalSince1970: TimeInterval(fileInfo.st_mtimespec.tv_sec))
    }

    func createDirectory(at parent: RemoteURL, named name: String, session: RemoteSession, options: FTPConnectionOptions) async throws {
        let connection = try connection(for: session, remoteURL: parent)
        try Self.validateLeafName(name)
        try Self.validateWithinRoot(parent.path, location: session.location)
        let targetPath = Self.childPath(parent.path, name: name)
        try Self.validateWithinRoot(targetPath, location: session.location)
        let createdFolders = RemoteOperationFolders.current
        if let written = createdFolders?.namesWritten(in: parent.path) {
            // A folder this operation created held only the names it wrote (#197).
            guard !written.contains(name) else { throw FTPConnectionError.remoteNameCollision(name) }
        } else {
            let existing = try await machineLookup(parent, session: session, options: options)
            guard !existing.contains(where: { $0.name.utf8.elementsEqual(name.utf8) }) else {
                throw FTPConnectionError.remoteNameCollision(name)
            }
        }
        try Self.validateFTPCommandPath(targetPath)
        let command = "MKD \(targetPath)"
        try await perform(command: command, in: parent, connection: connection, requireTLS: parent.location.scheme == .ftps, options: options)
        createdFolders?.didCreateFolder(named: name, in: parent.path)
    }

    func deleteFile(_ file: RemoteURL, session: RemoteSession, expected: RemoteEntry?, options: FTPConnectionOptions) async throws {
        let connection = try connection(for: session, remoteURL: file)
        try Self.validateWithinRoot(file.path, location: session.location)
        let name = RemotePath.name(file.path)
        guard name != "/" else { throw FTPConnectionError.invalidLocation }
        try Self.validateLeafName(name)
        try Self.validateFTPCommandPath(file.path)
        let parentPath = RemotePath.parent(file.path)
        let parent = try RemoteURL(location: file.location, path: parentPath)
        guard let existing = try await exactEntry(at: file, in: parent, session: session, options: options) else {
            throw FTPConnectionError.remoteEntryUnavailable(name)
        }
        // This read is the last one before DELE (#249): a file that no longer matches its plan is
        // kept. Only the kind, size and time the plan has are compared, as by the engine, whose
        // `entry(at:)` just before read the same way: MLST, or MLSD of the folder without it.
        if let expected, !existing.isUnchanged(fromPlanned: expected) {
            throw RemoteTransferError.changedDuringDeletion(file.path)
        }
        guard !existing.isDirectory else { throw FTPConnectionError.remoteFileOnly }
        try await perform(
            command: "DELE \(file.path)",
            in: parent,
            connection: connection,
            requireTLS: file.location.scheme == .ftps,
            options: options
        )
    }

    func rename(_ source: RemoteURL, to destination: RemoteURL, session: RemoteSession, replace: Bool, options: FTPConnectionOptions) async throws {
        try await rename(source, to: destination, session: session, replace: replace, accepting: nil, options: options)
    }

    func rename(_ source: RemoteURL, to destination: RemoteURL, session: RemoteSession, replace: Bool,
                accepting: (@Sendable (RemoteEntry?) -> Bool)?, options: FTPConnectionOptions) async throws {
        let connection = try connection(for: session, remoteURL: source)
        _ = try self.connection(for: session, remoteURL: destination)
        try Self.validateWithinRoot(source.path, location: session.location)
        try Self.validateWithinRoot(destination.path, location: session.location)
        try Self.validateFTPCommandPath(source.path)
        try Self.validateFTPCommandPath(destination.path)
        let parent = try RemoteURL(location: destination.location, path: RemotePath.parent(destination.path))
        let (presence, target) = try FTPDirectoryListingParser.uploadTargetEntry(
            named: RemotePath.name(destination.path), in: await machineListingData(parent, session: session, options: options))
        // This listing is the last read before RNTO (#250): a target the edit upload did not
        // approve is not replaced, and the staged source stays. The approved size and modification
        // time must match exactly. A missing fact counts as a change. Duplicate names stay an error.
        if let accepting, presence != .ambiguous, !accepting(target) {
            throw RemoteTransferError.targetChangedBeforeReplace(source.path)
        }
        switch presence {
        case .absent: break
        case .file where replace: break
        case .directory: throw FTPConnectionError.remoteDirectoryCollision(RemotePath.name(destination.path))
        case .unsupported, .ambiguous: throw FTPConnectionError.uploadTargetAmbiguous(RemotePath.name(destination.path))
        default: throw FTPConnectionError.remoteNameCollision(RemotePath.name(destination.path))
        }
        try await perform(command: "RNFR \(source.path)\nRNTO \(destination.path)", in: parent,
                          connection: connection, requireTLS: source.location.scheme == .ftps, options: options)
    }

    func removeDirectory(_ directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws {
        let connection = try connection(for: session, remoteURL: directory)
        try Self.validateWithinRoot(directory.path, location: session.location)
        try Self.validateFTPCommandPath(directory.path)
        guard directory.path != session.location.path else { throw FTPConnectionError.invalidLocation }
        let parent = try RemoteURL(location: directory.location, path: RemotePath.parent(directory.path))
        // Deletion is planned with exact lookups only.
        try await requireExactLookup(in: parent, session: session, options: options)
        try await perform(command: "RMD \(directory.path)", in: parent, connection: connection,
                          requireTLS: directory.location.scheme == .ftps, options: options)
    }

    /// Requests that wait for the session fail; a running request ends as it would, and
    /// the session's handle is closed after it.
    func disconnect(_ session: RemoteSession) async {
        sessions.removeValue(forKey: session.id)?.lane.close()
        machineListingSessions.remove(session.id)
        listOnlySessions.remove(session.id)
        modificationTimeSessions.removeValue(forKey: session.id)
    }

    /// Calls `handler` once, when the next request of `session` has to wait for another.
    func setRequestQueuedObserverForTesting(_ session: RemoteSession, _ handler: (@Sendable () -> Void)?) {
        sessions[session.id]?.lane.setQueuedObserver(handler)
    }

    private func connection(for session: RemoteSession, remoteURL: RemoteURL) throws -> FTPSessionState {
        guard session.location == remoteURL.location,
              let state = sessions[session.id] else {
            throw FTPConnectionError.notConnected
        }
        return state
    }

    /// Entries for an exact lookup by name, from MLSD only.
    private func machineLookup(_ directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> [RemoteEntry] {
        do {
            return try FTPDirectoryListingParser.listing(await machineListingData(directory, session: session, options: options),
                                                         format: .machine).lookupEntries(of: directory.path)
        } catch is CancellationError {
            throw FTPConnectionError.cancelled
        } catch let error as FTPConnectionError {
            throw error
        } catch let error as RemoteListingError {
            throw error
        } catch {
            throw FTPConnectionError.directoryListingFailed
        }
    }

    /// MLSD data for an exact lookup; a server without MLSD refuses it.
    private func machineListingData(_ directory: RemoteURL, session: RemoteSession, options: FTPConnectionOptions) async throws -> Data {
        guard !listOnlySessions.contains(session.id) else { throw FTPConnectionError.exactLookupUnavailable }
        return try await fetchListingData(directory, session: session, format: .machine, options: options)
    }

    private func fetchListingData(_ directory: RemoteURL, session: RemoteSession, format: FTPDirectoryListingParser.Format,
                                  options: FTPConnectionOptions) async throws -> Data {
        let connection = try connection(for: session, remoteURL: directory)
        let url = try transferURL(for: directory, directoryListing: true)
        let outputURL = try makeSecureTemporaryFile(prefix: "RangeCommander-ftp-list-")
        defer { removeSecureTemporaryFile(outputURL) }
        do {
            try await perform(url: url, connection: connection, outputURL: outputURL,
                              maximumOutputBytes: Int64(FTPDirectoryListingParser.maximumResponseBytes),
                              requireTLS: directory.location.scheme == .ftps, listingCommand: format == .machine ? 1 : 2, options: options)
        } catch FTPConnectionError.exactLookupUnavailable {
            // Only the server's rejection of the MLSD command itself (see the bridge).
            listOnlySessions.insert(session.id)
            throw FTPConnectionError.exactLookupUnavailable
        }
        if format == .machine { machineListingSessions.insert(session.id) }
        return try Data(contentsOf: outputURL)
    }

    private static func validateWithinRoot(_ path: String, location: RemoteLocation) throws {
        let normalized = RemotePath.withLeadingSlash(path)
        let root = location.path
        guard RemotePath.contains(normalized, root: root),
              !RemotePath.components(normalized).contains(where: { $0 == "." || $0 == ".." }),
              !normalized.unicodeScalars.contains("\""), !normalized.unicodeScalars.contains("\\"),
              !normalized.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw FTPConnectionError.invalidLocation
        }
    }

    private static func validateFTPCommandPath(_ path: String) throws {
        guard !path.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) else {
            throw FTPConnectionError.invalidLocation
        }
    }

    private static func validateLeafName(_ name: String) throws {
        try RemotePath.validateCharacters(name)
        guard !name.isEmpty, name != ".", name != "..", !name.unicodeScalars.contains("/"),
              !name.unicodeScalars.contains("\""), !name.unicodeScalars.contains("\\") else {
            throw FTPConnectionError.invalidLocation
        }
    }

    private static func childPath(_ parent: String, name: String) -> String {
        parent == "/" ? "/\(name)" : "\(parent)/\(name)"
    }

    /// The server's response lines of the request when `capturingReplies` is set.
    @discardableResult
    private func perform(
        command: String,
        in parent: RemoteURL,
        connection: FTPSessionState,
        requireTLS: Bool,
        options: FTPConnectionOptions,
        capturingReplies: Bool = false
    ) async throws -> Data {
        let url = try transferURL(for: parent, directoryListing: true)
        guard let cancellation = LibcurlCancellationToken() else { throw FTPConnectionError.downloadFailed }
        let timeout = milliseconds(options.timeout)
        let caFile = caFileForTesting?.path ?? ""
        let credentials = connection.credentials
        let replies = capturingReplies ? FTPReplyBuffer() : nil
        let result = try await withTaskCancellationHandler {
            try await connection.lane.run(cancellation) { handle in
                url.absoluteString.withCString { urlString in
                    credentials.username.withCString { username in
                        credentials.password.withCString { password in
                            caFile.withCString { caPath in
                                command.withCString { commandString in
                                    rc_ftp_curl_command(handle, urlString, username, password, caPath,
                                                        options.passiveMode ? 1 : 0,
                                                        requireTLS ? 1 : 0,
                                                        timeout,
                                                        commandString,
                                                        replies?.bytes, replies?.capacity ?? 0,
                                                        replies?.length,
                                                        cancellation.pointer)
                                }
                            }
                        }
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }

        try Task.checkCancellation()
        switch result {
        case 0: return replies?.data ?? Data()
        case 28: throw FTPConnectionError.timedOut
        case 42: throw FTPConnectionError.cancelled
        case 67: throw FTPConnectionError.authenticationFailed
        case -1001: throw FTPConnectionError.curlUnavailable
        case -1002: throw FTPConnectionError.directoryListingTooLarge
        default: throw FTPConnectionError.remoteCommandFailed(Int32(result))
        }
    }

    private func performUpload(
        url: URL,
        connection: FTPSessionState,
        fileDescriptor: Int32,
        size: Int64,
        requireTLS: Bool,
        options: FTPConnectionOptions
    ) async throws {
        guard let cancellation = LibcurlCancellationToken() else { throw FTPConnectionError.uploadFailed }
        let timeout = milliseconds(options.timeout)
        let caFile = caFileForTesting?.path ?? ""
        let credentials = connection.credentials
        let result = try await withTaskCancellationHandler {
            try await connection.lane.run(cancellation) { handle in
                url.absoluteString.withCString { urlString in
                    credentials.username.withCString { username in
                        credentials.password.withCString { password in
                            caFile.withCString { caPath in
                                rc_ftp_curl_upload(handle, urlString, username, password, caPath,
                                                   options.passiveMode ? 1 : 0,
                                                   requireTLS ? 1 : 0,
                                                   timeout, fileDescriptor, size, cancellation.pointer)
                            }
                        }
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }

        try Task.checkCancellation()
        switch result {
        case 0: return
        case 30 where !options.passiveMode: throw FTPConnectionError.activeModeFailed
        case 28: throw FTPConnectionError.timedOut
        case 42: throw FTPConnectionError.cancelled
        case 67: throw FTPConnectionError.authenticationFailed
        case -1001: throw FTPConnectionError.curlUnavailable
        default: throw FTPConnectionError.transportFailed(Int32(result))
        }
    }

    private func transferURL(for remoteURL: RemoteURL, directoryListing: Bool) throws -> URL {
        let components = RemotePath.components(remoteURL.path)
        guard !components.contains(where: { $0 == "." || $0 == ".." }),
              !remoteURL.path.unicodeScalars.contains(where: { $0.value == 0 }) else {
            throw FTPConnectionError.invalidLocation
        }
        var componentsBuilder = URLComponents()
        componentsBuilder.scheme = RemoteProtocol.ftp.rawValue
        componentsBuilder.host = remoteURL.location.host
        componentsBuilder.port = remoteURL.location.port
        let path = RemotePath.withLeadingSlash(remoteURL.path)
        componentsBuilder.path = directoryListing && path.unicodeScalars.last != "/" ? path + "/" : path
        // Remote paths are absolute on the server, like the QUOTE commands. libcurl reads
        // a URL path relative to the login directory unless it starts with an encoded
        // slash, so "/docs/x" becomes "/%2Fdocs/x" (CWD /docs) and "/" becomes "/%2F".
        // libcurl consumes a literal ";type=" before decoding the FTP path.
        let encoded = componentsBuilder.percentEncodedPath.replacingOccurrences(of: ";", with: "%3B")
        componentsBuilder.percentEncodedPath = "/%2F" + encoded.dropFirst()
        guard let url = componentsBuilder.url,
              url.user == nil, url.password == nil, url.query == nil, url.fragment == nil else {
            throw FTPConnectionError.invalidLocation
        }
        return url
    }

    private func perform(
        url: URL,
        connection: FTPSessionState,
        outputURL: URL,
        maximumOutputBytes: Int64 = 0,
        requireTLS: Bool,
        listingCommand: Int32 = 0,
        options: FTPConnectionOptions
    ) async throws {
        guard let cancellation = LibcurlCancellationToken() else { throw FTPConnectionError.downloadFailed }
        var descriptor = Darwin.open(outputURL.path, O_WRONLY | O_TRUNC | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw FTPConnectionError.downloadFailed }
        defer { if descriptor >= 0 { _ = Darwin.close(descriptor) } }

        let timeout = milliseconds(options.timeout)
        let caFile = caFileForTesting?.path ?? ""
        let credentials = connection.credentials
        let outputDescriptor = descriptor
        let result = try await withTaskCancellationHandler {
            try await connection.lane.run(cancellation) { handle in
                url.absoluteString.withCString { urlString in
                    credentials.username.withCString { username in
                        credentials.password.withCString { password in
                            caFile.withCString { caPath in
                            rc_ftp_curl_transfer(handle, urlString, username, password, caPath,
                                                 options.passiveMode ? 1 : 0,
                                                 requireTLS ? 1 : 0,
                                                 listingCommand,
                                                 timeout,
                                                 maximumOutputBytes,
                                                 Int32(outputDescriptor),
                                                 cancellation.pointer)
                            }
                        }
                    }
                }
            }
        } onCancel: {
            cancellation.cancel()
        }

        try Task.checkCancellation()
        switch result {
        case 0:
            let syncResult = Darwin.fsync(descriptor)
            let closeResult = Darwin.close(descriptor)
            descriptor = -1
            guard syncResult == 0, closeResult == 0 else {
                throw FTPConnectionError.downloadFailed
            }
            return
        case 30 where !options.passiveMode: throw FTPConnectionError.activeModeFailed
        case 28: throw FTPConnectionError.timedOut
        case 42: throw FTPConnectionError.cancelled
        case 67: throw FTPConnectionError.authenticationFailed
        case -1001: throw FTPConnectionError.curlUnavailable
        case -1002: throw FTPConnectionError.directoryListingTooLarge
        case -1003: throw FTPConnectionError.exactLookupUnavailable
        default: throw FTPConnectionError.transportFailed(Int32(result))
        }
    }

    private func milliseconds(_ duration: Duration) -> Int64 {
        let components = duration.components
        let value = Double(components.seconds) * 1_000 + Double(components.attoseconds) / 1_000_000_000_000_000
        return Int64(max(1, min(value.rounded(.up), Double(Int32.max))))
    }

    private func prepareDestination(_ localURL: URL, quarantine: FileQuarantine) throws -> FTPDownloadDestination {
        guard localURL.isFileURL, localURL.host == nil, localURL.query == nil, localURL.fragment == nil else {
            throw FTPConnectionError.transferDenied
        }
        let targetURL = localURL.standardizedFileURL
        guard targetURL.path != "/" else { throw FTPConnectionError.localDestinationInvalid }
        let parentURL = targetURL.deletingLastPathComponent()
        guard fileManager.fileExists(atPath: parentURL.path),
              (try? fileManager.attributesOfItem(atPath: parentURL.path)[.type] as? FileAttributeType) == .typeDirectory else {
            throw FTPConnectionError.localDestinationInvalid
        }
        guard !fileManager.fileExists(atPath: targetURL.path) else {
            throw FTPConnectionError.destinationExists(targetURL)
        }
        let temporaryURL = parentURL.appendingPathComponent(".RangeCommander-ftp-download-\(UUID().uuidString)")
        let directory = try FileExchange.Directory(parentURL, expected: nil)
        try quarantine.requireNoReservedNames(in: [targetURL.lastPathComponent], on: directory.descriptor)
        let file = FileExchange.OpenFile(openat(directory.descriptor, temporaryURL.lastPathComponent,
                                                O_RDWR | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600))
        guard file.descriptor >= 0 else { throw FTPConnectionError.downloadFailed }
        let destination = FTPDownloadDestination(targetURL: targetURL, temporaryURL: temporaryURL,
                                                 directory: directory, file: file)
        guard destination.isPrivate else {
            guard destination.removeTemporaryFile() else {
                throw FileExchange.leftBehind(temporaryURL, after: FTPConnectionError.downloadFailed)
            }
            throw FTPConnectionError.downloadFailed
        }
        return destination
    }

    private func makeSecureTemporaryFile(prefix: String) throws -> URL {
        let url = fileManager.temporaryDirectory.appendingPathComponent("\(prefix)\(UUID().uuidString)")
        try createSecureTemporaryFile(at: url)
        return url
    }

    private func createSecureTemporaryFile(at url: URL) throws {
        guard fileManager.createFile(atPath: url.path, contents: Data(), attributes: [.posixPermissions: NSNumber(value: 0o600)]) else {
            throw FTPConnectionError.downloadFailed
        }
        do {
            let attributes = try fileManager.attributesOfItem(atPath: url.path)
            guard attributes[.type] as? FileAttributeType == .typeRegular,
                  ((attributes[.posixPermissions] as? NSNumber)?.intValue ?? 0) & 0o777 == 0o600 else {
                throw FTPConnectionError.downloadFailed
            }
        } catch {
            removeSecureTemporaryFile(url)
            throw error
        }
    }

    private func removeSecureTemporaryFile(_ url: URL) {
        try? fileManager.removeItem(at: url)
    }
}

private struct FTPDownloadDestination {
    let targetURL: URL
    let temporaryURL: URL
    let directory: FileExchange.Directory
    let file: FileExchange.OpenFile

    /// exFAT and FAT store no permissions. macOS shows 0700 for every file there.
    var isPrivate: Bool {
        var info = stat(), volume = statfs()
        guard fstat(file.descriptor, &info) == 0, (info.st_mode & S_IFMT) == S_IFREG else { return false }
        let permissions = info.st_mode & 0o777
        guard permissions == 0o700, fstatfs(file.descriptor, &volume) == 0 else { return permissions == 0o600 }
        let type = withUnsafeBytes(of: volume.f_fstypename) { String(decoding: $0.prefix { $0 != 0 }, as: UTF8.self) }
        return type == "exfat" || type == "msdos"
    }

    func removeTemporaryFile() -> Bool {
        FileExchange.remove(temporaryURL.lastPathComponent, in: directory.descriptor, ifSameAs: file.descriptor)
    }
}

enum FTPDirectoryListingParser {
    enum UploadTargetPresence: Equatable {
        case absent
        case file
        case directory
        case unsupported
        case ambiguous
    }

    /// MLSD (RFC 3659) records, or Unix "ls -l" records from LIST.
    enum Format: Sendable { case machine, unix }

    static let maximumResponseBytes = 16 * 1024 * 1024
    static let maximumResponseLineCount = 100_000
    static let maximumLineBytes = 4 * 1024

    /// Every entry, or `directoryListingFailed` when any record was skipped. For data
    /// whose command is unknown: a first record with facts ("type=...") means MLSD.
    /// The backend knows its command and uses `listing(_:format:)`.
    static func parse(_ data: Data) throws -> [RemoteEntry] {
        let first: ArraySlice<UInt8> = try lines(data).first { !$0.isEmpty } ?? []
        let isMachine = first.prefix { $0 != 0x20 }.contains(UInt8(ascii: "="))
        let listing = try listing(data, format: isMachine ? .machine : .unix)
        guard listing.skippedCount == 0 else { throw FTPConnectionError.directoryListingFailed }
        return listing.entries
    }

    /// Lines are decoded one at a time, so one name that is not UTF-8 skips only its own record.
    static func listing(_ data: Data, format: Format) throws -> RemoteListing {
        var listing = RemoteListing(isExact: format == .machine)
        let now = Date()
        for line in try lines(data) where !line.isEmpty {
            switch format == .machine ? machineRecord(line) : unixRecord(line, now: now) {
            case .entry(let entry):
                listing.entries.append(entry)
            case .ignored:
                continue
            case .skipped(let blocksLookup):
                listing.skippedCount += 1
                if blocksLookup { listing.unreadableCount += 1 }
            }
        }
        listing.entries.sort {
            if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
            return $0.name.localizedStandardCompare($1.name) == .orderedAscending
        }
        return listing
    }

    static func uploadTarget(named targetName: String, in data: Data) throws -> UploadTargetPresence {
        try uploadTargetEntry(named: targetName, in: data).presence
    }

    /// `uploadTarget`, with the entry of the one record of that name (nil when there is none or
    /// there are several).
    static func uploadTargetEntry(named targetName: String, in data: Data) throws
        -> (presence: UploadTargetPresence, entry: RemoteEntry?) {
        guard data.count <= maximumResponseBytes else { throw FTPConnectionError.directoryListingFailed }
        var matches: [(presence: UploadTargetPresence, entry: RemoteEntry?)] = []
        for line in try lines(data) where !line.isEmpty {
            guard let separator = line.firstRange(of: Array("; ".utf8)),
                  let factText = String(validating: line[..<separator.lowerBound], as: UTF8.self) else {
                throw FTPConnectionError.directoryListingFailed
            }
            let nameBytes = line[separator.upperBound...]
            // A name that is not UTF-8 can never be the UTF-8 target name.
            let entryName = String(validating: nameBytes, as: UTF8.self)
            guard factText.contains("="), !nameBytes.isEmpty,
                  entryName?.unicodeScalars.contains(where: CharacterSet.controlCharacters.contains) != true else {
                throw FTPConnectionError.directoryListingFailed
            }
            let recordFacts = facts(factText)
            guard let type = recordFacts["type"]?.lowercased() else { throw FTPConnectionError.directoryListingFailed }
            guard nameBytes.elementsEqual(targetName.utf8) else { continue }
            let entry = machineEntry(named: targetName, facts: recordFacts)
            switch type {
            case "cdir", "pdir": continue
            case "file": matches.append((.file, entry))
            case "dir": matches.append((.directory, entry))
            default: matches.append((.unsupported, entry))
            }
        }
        guard matches.count <= 1 else { return (.ambiguous, nil) }
        return matches.first ?? (.absent, nil)
    }

    private enum Record {
        case entry(RemoteEntry)
        /// "." and "..", and the "total" line of LIST.
        case ignored
        /// `blocksLookup` is false only for a name that was read and is itself unusable.
        case skipped(blocksLookup: Bool)
    }

    /// The features (RFC 2389), uppercased, of a `FEAT` reply among all response lines of
    /// the request: the lines that start with a space between `211-` and `211 `.
    static func features(_ data: Data) -> Set<String> {
        guard let replies = try? lines(data) else { return [] }
        var features = Set<String>(), inside = false
        for line in replies {
            if inside {
                if line.starts(with: Array("211 ".utf8)) { inside = false }
                else if line.first == 0x20, let text = String(validating: line.dropFirst(), as: UTF8.self),
                        let name = text.split(separator: " ").first {
                    features.insert(name.uppercased())
                }
            } else if line.starts(with: Array("211-".utf8)) {
                inside = true
            }
        }
        return features
    }

    /// Whether the last final reply that is `code`, 4xx or 5xx among all response lines of a
    /// request is `code`. For one tolerated (`*`) command: libcurl tolerates a refused
    /// `AUTH TLS` or `PWD` during the login before it, and the CWD after it answers 250.
    static func lastReply(_ data: Data, is code: String) -> Bool {
        guard let replies = try? lines(data) else { return false }
        var succeeded = false
        for line in replies where line.count >= 4 && line[line.startIndex + 3] == 0x20 {
            let reply = String(decoding: line.prefix(3), as: UTF8.self)
            if reply == code { succeeded = true }
            else if reply.hasPrefix("4") || reply.hasPrefix("5") { succeeded = false }
        }
        return succeeded
    }

    /// `YYYYMMDDHHMMSS` in UTC (RFC 3659 time-val), or nil outside years 0...9999.
    static func machineStamp(_ date: Date) -> String? {
        var seconds = time_t(date.timeIntervalSince1970.rounded(.down))
        var parts = tm()
        guard gmtime_r(&seconds, &parts) != nil, (0...9999).contains(Int(parts.tm_year) + 1900) else { return nil }
        return String(format: "%04d%02d%02d%02d%02d%02d", Int(parts.tm_year) + 1900, Int(parts.tm_mon) + 1, Int(parts.tm_mday),
                      Int(parts.tm_hour), Int(parts.tm_min), Int(parts.tm_sec))
    }

    private static func lines(_ data: Data) throws -> [ArraySlice<UInt8>] {
        guard data.count <= maximumResponseBytes else { throw FTPConnectionError.directoryListingTooLarge }
        let bytes = [UInt8](data)
        var lines: [ArraySlice<UInt8>] = []
        var start = bytes.startIndex
        while start < bytes.endIndex {
            let end = bytes[start...].firstIndex(of: 0x0A) ?? bytes.endIndex
            var line = bytes[start..<end]
            if line.last == 0x0D { line = line.dropLast() }
            lines.append(line)
            guard lines.count <= maximumResponseLineCount, line.count <= maximumLineBytes else {
                throw FTPConnectionError.directoryListingTooLarge
            }
            start = end == bytes.endIndex ? end : end + 1
        }
        return lines
    }

    /// A UTF-8 name that `RemotePath.validateName` accepts, or a skipped record.
    private static func record(named bytes: ArraySlice<UInt8>, _ entry: (String) -> RemoteEntry?) -> Record {
        guard let name = String(validating: bytes, as: UTF8.self) else { return .skipped(blocksLookup: false) }
        if name == "." || name == ".." { return .ignored }
        guard (try? RemotePath.validateName(name)) != nil else { return .skipped(blocksLookup: false) }
        return entry(name).map(Record.entry) ?? .skipped(blocksLookup: true)
    }

    private static func machineRecord(_ line: ArraySlice<UInt8>) -> Record {
        // RFC 3659: facts, one space, then the name exactly as the server stores it.
        guard let space = line.firstIndex(of: 0x20),
              let factText = String(validating: line[..<space], as: UTF8.self), factText.contains("=") else {
            return .skipped(blocksLookup: true)
        }
        let facts = facts(factText)
        let type = facts["type"]?.lowercased()
        if type == "cdir" || type == "pdir" { return .ignored }
        return record(named: line[(space + 1)...]) { name in machineEntry(named: name, facts: facts) }
    }

    /// The entry the facts describe, or nil without a type.
    private static func machineEntry(named name: String, facts: [String: String]) -> RemoteEntry? {
        guard let type = facts["type"]?.lowercased() else { return nil }
        let modified = machineDate(facts["modify"])
        switch type {
        case "dir": return RemoteEntry(name: name, isDirectory: true, size: nil, modified: modified)
        case "file": return RemoteEntry(name: name, isDirectory: false, size: facts["size"].flatMap(Int64.init), modified: modified)
        default: return RemoteEntry(name: name, isDirectory: false, size: nil, modified: modified, isRegularFile: false,
                                    isSymbolicLink: isLinkType(type))
        }
    }

    /// What MLST (RFC 3659) said about one path.
    enum LookupReply: Equatable {
        case entry(RemoteEntry)
        /// 550: nothing at the path.
        case missing
        /// 500, 502 or 504: the server rejects the command itself.
        case unsupported
    }

    /// Reads the reply to `*MLST path` among all response lines of the request. A decisive
    /// reply is a `250-` reply whose one line that starts with a space has a `type` fact,
    /// or a final 5xx reply.
    /// The last one wins: on a new connection the greeting and login come first, and libcurl
    /// tolerates a refused `AUTH TLS` or `PWD` there; after MLST come only the replies to
    /// the successful CWD. The entry gets `name`, never the path the server repeats.
    static func lookupReply(_ data: Data, name: String) throws -> LookupReply {
        let replies = try lines(data)
        var decisive: LookupReply?
        var index = replies.startIndex
        while index < replies.endIndex {
            let line = replies[index]
            let code = String(decoding: line.prefix(4), as: UTF8.self)
            if code == "250-" {
                var facts: [ArraySlice<UInt8>] = []
                var end = index + 1
                while end < replies.endIndex, !replies[end].starts(with: Array("250 ".utf8)) {
                    if replies[end].first == 0x20 { facts.append(replies[end].dropFirst()) }
                    end += 1
                }
                var parsed: [String: String] = [:]
                if end < replies.endIndex, facts.count == 1, let space = facts[0].firstIndex(of: 0x20),
                   let factText = String(validating: facts[0][..<space], as: UTF8.self) {
                    parsed = Self.facts(factText)
                }
                guard parsed["type"] != nil else {
                    // Another multi-line 250 reply (a CWD message): not the lookup.
                    index = end + 1
                    continue
                }
                if let type = parsed["type"]?.lowercased(), type == "cdir" || type == "pdir" { parsed["type"] = "dir" }
                guard let entry = machineEntry(named: name, facts: parsed) else { throw FTPConnectionError.directoryListingFailed }
                decisive = .entry(entry)
                index = end + 1
                continue
            }
            if line.count >= 4, line[line.startIndex] == UInt8(ascii: "5"), line[line.startIndex + 3] == 0x20 {
                switch code.prefix(3) {
                case "550": decisive = .missing
                case "500", "502", "504": decisive = .unsupported
                default: decisive = nil
                }
            }
            index += 1
        }
        guard let decisive else { throw FTPConnectionError.directoryListingFailed }
        return decisive
    }

    /// `OS.unix=slink` or `OS.unix=symlink` (lowercased), optionally with `:target`.
    private static func isLinkType(_ type: String) -> Bool {
        ["os.unix=slink", "os.unix=symlink"].contains { type == $0 || type.hasPrefix($0 + ":") }
    }

    /// `perms links owner [group] size month day time-or-year name`. Columns are padded
    /// with spaces; `ls -l` writes exactly one space before the name, which is kept byte
    /// for byte. A record whose name cannot be found unambiguously is skipped.
    private static func unixRecord(_ line: ArraySlice<UInt8>, now: Date) -> Record {
        var tokens: [Range<Int>] = []
        var index = line.startIndex
        while index < line.endIndex {
            while index < line.endIndex, line[index] == 0x20 { index += 1 }
            let start = index
            while index < line.endIndex, line[index] != 0x20 { index += 1 }
            if start < index { tokens.append(start..<index) }
        }
        func text(_ token: Int) -> String {
            tokens.indices.contains(token) ? String(decoding: line[tokens[token]], as: UTF8.self) : ""
        }
        if text(0) == "total", tokens.count == 2 { return .ignored }
        let permissions = text(0)
        guard permissions.utf8.count >= 10, let kind = permissions.first, "-dlcbps".contains(kind) else {
            return .skipped(blocksLookup: true)
        }
        let columns = (3...5).filter { month in
            month + 3 < tokens.count && monthNumber(text(month)) != nil && isDigits(text(month - 1))
                && (1...31).contains(Int(text(month + 1)) ?? 0) && clock(text(month + 2)) != nil
        }
        guard columns.count == 1, let month = columns.first else { return .skipped(blocksLookup: true) }
        let stamp = tokens[month + 2]
        let nameStart = stamp.upperBound + 1
        guard nameStart < line.endIndex, line[nameStart] != 0x20 else { return .skipped(blocksLookup: true) }
        var name = line[nameStart...]
        if kind == "l" {
            // "name -> target": with any other number of arrows the name is unknown.
            let arrows = name.ranges(of: Array(" -> ".utf8))
            guard arrows.count == 1 else { return .skipped(blocksLookup: true) }
            name = name[..<arrows[0].lowerBound]
        }
        let modified = listDate(month: text(month), day: text(month + 1), clock: text(month + 2), now: now)
        let size = kind == "-" ? Int64(text(month - 1)) : nil
        return record(named: name) { name in
            RemoteEntry(name: name, isDirectory: kind == "d", size: size, modified: modified, isRegularFile: kind == "-",
                        isSymbolicLink: kind == "l")
        }
    }

    private static func facts(_ factText: String) -> [String: String] {
        factText.split(separator: ";", omittingEmptySubsequences: true).reduce(into: [String: String]()) { result, fact in
            guard let separator = fact.firstIndex(of: "=") else { return }
            result[String(fact[..<separator]).lowercased()] = String(fact[separator...].dropFirst())
        }
    }

    private static let utc: Calendar = {
        var calendar = Calendar(identifier: .gregorian)
        calendar.timeZone = TimeZone(secondsFromGMT: 0)!
        return calendar
    }()

    private static func isDigits(_ text: String) -> Bool {
        !text.isEmpty && text.utf8.allSatisfy { (0x30...0x39).contains($0) }
    }

    private static func date(year: Int, month: Int, day: Int, hour: Int = 0, minute: Int = 0, second: Int = 0) -> Date? {
        guard (1...12).contains(month), (1...31).contains(day), (0...23).contains(hour),
              (0...59).contains(minute), (0...60).contains(second) else { return nil }
        return utc.date(from: DateComponents(year: year, month: month, day: day, hour: hour, minute: minute, second: second))
    }

    /// MLSD `modify`: `YYYYMMDDHHMMSS[.sss]` in UTC.
    private static func machineDate(_ value: String?) -> Date? {
        guard let value, value.utf8.count >= 14, isDigits(String(value.prefix(14))) else { return nil }
        let digits = value.utf8.prefix(14).map { Int($0) - 0x30 }
        func number(_ range: Range<Int>) -> Int { range.reduce(0) { $0 * 10 + digits[$1] } }
        return date(year: number(0..<4), month: number(4..<6), day: number(6..<8),
                    hour: number(8..<10), minute: number(10..<12), second: number(12..<14))
    }

    private static func monthNumber(_ token: String) -> Int? {
        ["Jan", "Feb", "Mar", "Apr", "May", "Jun", "Jul", "Aug", "Sep", "Oct", "Nov", "Dec"].firstIndex(of: token).map { $0 + 1 }
    }

    /// "HH:MM" (within the last half year) or a four-digit year.
    private static func clock(_ token: String) -> (year: Int?, hour: Int, minute: Int)? {
        if token.utf8.count == 4, isDigits(token), let year = Int(token) { return (year, 0, 0) }
        let parts = token.split(separator: ":", omittingEmptySubsequences: false)
        guard parts.count == 2, parts.allSatisfy({ $0.utf8.count == 2 && isDigits(String($0)) }),
              let hour = Int(parts[0]), let minute = Int(parts[1]) else { return nil }
        return (nil, hour, minute)
    }

    /// LIST dates have no time zone; they are read as UTC, like MLSD, for display and sorting.
    private static func listDate(month: String, day: String, clock token: String, now: Date) -> Date? {
        guard let month = monthNumber(month), let day = Int(day), let clock = clock(token) else { return nil }
        if let year = clock.year { return date(year: year, month: month, day: day) }
        let year = utc.component(.year, from: now)
        guard let candidate = date(year: year, month: month, day: day, hour: clock.hour, minute: clock.minute) else { return nil }
        // Without a year the record is from the last half year: never from the future.
        return candidate > now.addingTimeInterval(24 * 3600)
            ? date(year: year - 1, month: month, day: day, hour: clock.hour, minute: clock.minute) : candidate
    }
}

struct FTPConnectionService: RemoteFileProvider {
    let options: FTPConnectionOptions
    private let backend: any FTPTransportBackend

    init(options: FTPConnectionOptions = FTPConnectionOptions(), backend: any FTPTransportBackend) {
        self.options = options
        self.backend = backend
    }

    func connect(to location: RemoteLocation, credentials: SessionCredentials) async throws -> RemoteSession {
        guard location.scheme == .ftp || location.scheme == .ftps else {
            throw FTPConnectionError.invalidLocation
        }
        guard !credentials.username.isEmpty else {
            throw FTPConnectionError.authenticationFailed
        }
        guard location.scheme == .ftps || options.allowInsecureFTP else {
            throw FTPConnectionError.plainFTPRequiresConfirmation
        }
        return try await backend.connect(to: location, credentials: credentials, options: options)
    }

    /// Every entry, or an error when the folder cannot be listed exactly and completely.
    func list(_ directory: RemoteURL, session: RemoteSession) async throws -> [RemoteEntry] {
        try await listing(directory, session: session).completeEntries(of: directory.path)
    }

    /// What a panel shows: the usable entries and how many records were skipped.
    func listing(_ directory: RemoteURL, session: RemoteSession) async throws -> RemoteListing {
        try validate(directory, session: session)
        return try await backend.listing(directory, session: session, options: options)
    }

    /// Throws `exactLookupUnavailable` on a server without MLSD.
    /// The entry at `item` itself, or nil when nothing is there.
    func entry(at item: RemoteURL, session: RemoteSession) async throws -> RemoteEntry? {
        try validate(item, session: session)
        return try await backend.entry(at: item, session: session, options: options)
    }

    func requireExactLookup(in directory: RemoteURL, session: RemoteSession) async throws {
        try validate(directory, session: session)
        try await backend.requireExactLookup(in: directory, session: session, options: options)
    }

    var quarantine: FileQuarantineSource { backend.quarantine }

    func download(_ file: RemoteURL, session: RemoteSession, to localURL: URL) async throws -> TransferResult {
        try await download(file, session: session, to: localURL, quarantine: quarantine)
    }

    func download(_ file: RemoteURL, session: RemoteSession, to localURL: URL,
                  quarantine: FileQuarantineSource) async throws -> TransferResult {
        try validate(file, session: session)
        guard localURL.isFileURL else { throw FTPConnectionError.transferDenied }
        return try await backend.download(file, session: session, to: localURL, quarantine: quarantine, options: options)
    }

    /// Returns false when the server could not set the local modification time (#215).
    @discardableResult
    func upload(localFile: URL, toDirectory directory: RemoteURL, session: RemoteSession, replacingExisting: Bool = false) async throws -> Bool {
        try validate(directory, session: session)
        guard localFile.isFileURL else { throw FTPConnectionError.transferDenied }
        return try await backend.upload(localFile, toDirectory: directory, session: session,
                                        replacingExisting: replacingExisting, options: options)
    }

    func createDirectory(at parent: RemoteURL, named name: String, session: RemoteSession) async throws {
        try validate(parent, session: session)
        try await backend.createDirectory(at: parent, named: name, session: session, options: options)
    }

    /// With `expected`, the file is deleted only while the read just before DELE still shows it (#249).
    func deleteFile(_ file: RemoteURL, session: RemoteSession, expected: RemoteEntry? = nil) async throws {
        try validate(file, session: session)
        try await backend.deleteFile(file, session: session, expected: expected, options: options)
    }

    /// Returns the uploaded file's modification time.
    @discardableResult
    func uploadFile(_ localFile: URL, to target: RemoteURL, session: RemoteSession) async throws -> Date {
        try validate(target, session: session)
        return try await backend.uploadFile(localFile, to: target, session: session, options: options)
    }

    func setModificationTime(_ date: Date, of file: RemoteURL, session: RemoteSession) async throws -> RemoteFileTime {
        try validate(file, session: session)
        return try await backend.setModificationTime(date, of: file, session: session, options: options)
    }

    /// With `accepting`, the target is replaced only while the listing read just before RNTO
    /// shows a target it approves (#250).
    func rename(_ source: RemoteURL, to destination: RemoteURL, session: RemoteSession, replace: Bool = false,
                accepting: (@Sendable (RemoteEntry?) -> Bool)? = nil) async throws {
        try validate(source, session: session)
        try validate(destination, session: session)
        try await backend.rename(source, to: destination, session: session, replace: replace, accepting: accepting, options: options)
    }

    func removeDirectory(_ directory: RemoteURL, session: RemoteSession) async throws {
        try validate(directory, session: session)
        try await backend.removeDirectory(directory, session: session, options: options)
    }

    func disconnect(_ session: RemoteSession) async {
        await backend.disconnect(session)
    }

    private func validate(_ remoteURL: RemoteURL, session: RemoteSession) throws {
        guard session.location == remoteURL.location else {
            throw FTPConnectionError.notConnected
        }
    }
}
