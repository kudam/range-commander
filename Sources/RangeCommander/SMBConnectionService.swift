import AppKit
import Foundation
import NetFS

struct SMBRemoteSession: Hashable, Sendable {
    fileprivate let id: UUID
    let location: RemoteLocation
    fileprivate let mountURL: URL?

    init(location: RemoteLocation, mountURL: URL? = nil) {
        self.id = UUID()
        self.location = location
        self.mountURL = mountURL
    }
}

private final class SMBMountRequest: @unchecked Sendable {
    private let lock = NSLock()
    private var requestID: AsyncRequestID?
    private var continuation: CheckedContinuation<Int32, Error>?
    private var cancelled = false
    private var completed = false

    func install(_ continuation: CheckedContinuation<Int32, Error>) {
        lock.lock()
        let shouldCancel = cancelled
        if !shouldCancel { self.continuation = continuation }
        lock.unlock()
        if shouldCancel { continuation.resume(throwing: CancellationError()) }
    }

    func setRequestID(_ requestID: AsyncRequestID) {
        lock.lock()
        self.requestID = requestID
        let shouldCancel = cancelled
        lock.unlock()
        if shouldCancel { _ = NetFSMountURLCancel(requestID) }
    }

    func complete(_ status: Int32) {
        lock.lock()
        guard !completed else { lock.unlock(); return }
        completed = true
        let continuation = self.continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(returning: status)
    }

    func cancel() {
        lock.lock()
        cancelled = true
        let requestID = completed ? nil : self.requestID
        let continuation = completed ? nil : self.continuation
        if continuation != nil { completed = true }
        self.continuation = nil
        lock.unlock()
        if let requestID { _ = NetFSMountURLCancel(requestID) }
        continuation?.resume(throwing: CancellationError())
    }
}

/// The deliberately small SMB contract: connect through macOS, list only, and forget
/// the app-side session. There is no copy, move, delete, upload, or unmount operation.
protocol SMBReadOnlyRemoteFileProvider: Sendable {
    func connect(to location: RemoteLocation) async throws -> SMBRemoteSession
    func list(_ directory: RemoteURL, session: SMBRemoteSession, showHidden: Bool) async throws -> [RemoteEntry]
    func disconnect(_ session: SMBRemoteSession) async
}

extension SMBReadOnlyRemoteFileProvider {
    func list(_ directory: RemoteURL, session: SMBRemoteSession) async throws -> [RemoteEntry] {
        try await list(directory, session: session, showHidden: false)
    }
}

protocol SMBSystemMountFlow: Sendable {
    func mount(location: RemoteLocation) async throws -> URL?
    func mountedURL(for location: RemoteLocation) async -> URL?
}

enum SMBMountFallbackPolicy {
    static func shouldUseSystemUI(after error: Error) -> Bool {
        guard let error = error as? SMBConnectionError else { return false }
        switch error {
        case .systemMountPermissionDenied, .systemFlowFailed, .timedOut, .notMounted:
            return true
        case .invalidLocation, .invalidPort, .pathEscapesMount, .notConnected,
             .directoryListingFailed, .cancelled, .remoteWriteDenied:
            return false
        }
    }
}

extension SMBSystemMountFlow {
    func mountedURL(for location: RemoteLocation) async -> URL? {
        nil
    }
}

struct SystemSMBMountFlow: SMBSystemMountFlow, @unchecked Sendable {
    var volumes: @Sendable () throws -> [MountedVolume] = { try MountedVolumeTable.read() }
    var nativeMountTimeout: Duration = .seconds(8)
    var systemMountPollAttempts: Int = 36
    var systemMountPollInterval: Duration = .milliseconds(500)
    var openSystemURL: @Sendable @MainActor (URL) -> Bool = { NSWorkspace.shared.open($0) }
    var nativeMount: (@Sendable (URL, RemoteLocation) async throws -> URL?)? = nil

    func mount(location: RemoteLocation) async throws -> URL? {
        try Task.checkCancellation()
        guard let url = location.url else { throw SMBConnectionError.invalidLocation }
        if let mounted = await mountedURL(for: location) { return mounted }

        do {
            let nativeMount = self.nativeMount
            return try await withNativeMountTimeout(nativeMountTimeout) {
                if let nativeMount {
                    return try await nativeMount(url, location)
                }
                return try await mountWithNetFS(url: url, location: location)
            }
        } catch {
            guard !Task.isCancelled else { throw CancellationError() }
            guard SMBMountFallbackPolicy.shouldUseSystemUI(after: error) else { throw error }
            return try await openThroughSystemUIAndWait(url: url, location: location)
        }
    }

    private func withNativeMountTimeout<T: Sendable>(
        _ timeout: Duration,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try Task.checkCancellation()
                return try await operation()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw SMBConnectionError.timedOut
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }

    private func mountWithNetFS(url: URL, location: RemoteLocation) async throws -> URL? {
        let openOptions = NSMutableDictionary()
        openOptions[kNAUIOptionKey as String] = kNAUIOptionAllowUI
        let mountOptions = NSMutableDictionary()
        let request = SMBMountRequest()
        let status: Int32 = try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                request.install(continuation)
                var requestID: AsyncRequestID?
                let immediateStatus = NetFSMountURLAsync(
                    url as CFURL,
                    nil,
                    nil,
                    nil,
                    openOptions,
                    mountOptions,
                    &requestID,
                    DispatchQueue.global(qos: .userInitiated)
                ) { status, _, _ in
                    request.complete(status)
                }
                if let requestID { request.setRequestID(requestID) }
                if immediateStatus != 0 { request.complete(immediateStatus) }
            }
        } onCancel: {
            request.cancel()
        }

        try Task.checkCancellation()
        if status == 0 {
            guard let mountedURL = await mountedURL(for: location) else { throw SMBConnectionError.notMounted }
            return mountedURL
        }
        if status == -128 { throw SMBConnectionError.cancelled }
        if status == Int32(EACCES) || status == Int32(EPERM) {
            throw SMBConnectionError.systemMountPermissionDenied
        }
        throw SMBConnectionError.systemFlowFailed
    }

    private func openThroughSystemUIAndWait(url: URL, location: RemoteLocation) async throws -> URL? {
        let openSystemURL = self.openSystemURL
        let opened = await MainActor.run { openSystemURL(url) }
        guard opened else { throw SMBConnectionError.systemFlowFailed }

        // NSWorkspace only launches the system handler. Treat it as a fallback prompt,
        // and surface a timeout error rather than silently returning mountURL: nil.
        for _ in 0..<max(1, systemMountPollAttempts) {
            try Task.checkCancellation()
            if let mounted = await mountedURL(for: location) { return mounted }
            try await Task.sleep(for: systemMountPollInterval)
        }
        throw SMBConnectionError.timedOut
    }

    func mountedURL(for location: RemoteLocation) async -> URL? {
        guard let mounts = try? await BoundedFileSystemWork.volumes.run(operation: volumes),
              let mount = mounts.first(where: { $0.matchesSMB(location) }) else { return nil }
        // A mount record alone does not prove that its server is answering.
        return try? await BoundedFileSystemWork.connections.run(key: mount.url.path) {
            try mount.checkAvailability()
            guard try mount.url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory == true else {
                throw SMBConnectionError.notMounted
            }
            return mount.url
        }
    }
}

struct SMBConnectionService: SMBReadOnlyRemoteFileProvider, @unchecked Sendable {
    let options: SMBConnectionOptions
    private let mountFlow: any SMBSystemMountFlow
    private let fileManager: FileManager

    init(
        options: SMBConnectionOptions = SMBConnectionOptions(),
        mountFlow: any SMBSystemMountFlow = SystemSMBMountFlow(),
        fileManager: FileManager = .default
    ) {
        self.options = options
        self.mountFlow = mountFlow
        self.fileManager = fileManager
    }

    func connect(to location: RemoteLocation) async throws -> SMBRemoteSession {
        try validate(location)
        do {
            let mountURL = try await withTimeout(options.timeout) {
                try await mountFlow.mount(location: location)
            }
            return SMBRemoteSession(location: location, mountURL: mountURL)
        } catch is CancellationError {
            throw SMBConnectionError.cancelled
        } catch let error as SMBConnectionError {
            throw error
        } catch {
            throw SMBConnectionError.systemFlowFailed
        }
    }

    func list(
        _ directory: RemoteURL,
        session: SMBRemoteSession,
        showHidden: Bool = false
    ) async throws -> [RemoteEntry] {
        try validate(directory.location)
        guard session.location == directory.location else {
            throw SMBConnectionError.notConnected
        }

        guard let root = session.mountURL else {
            throw SMBConnectionError.notMounted
        }
        let target = try containedURL(for: directory.path, under: root)

        do {
            return try await withTimeout(options.timeout) {
                try Task.checkCancellation()
                let target = target
                let fileManager = fileManager
                return try await Task.detached(priority: .userInitiated) {
                    let values = try target.resourceValues(forKeys: [.isDirectoryKey])
                    guard values.isDirectory == true else {
                        throw SMBConnectionError.directoryListingFailed
                    }
                    let options: FileManager.DirectoryEnumerationOptions = showHidden ? [] : [.skipsHiddenFiles]
                    let urls = try fileManager.contentsOfDirectory(
                        at: target.standardizedFileURL,
                        includingPropertiesForKeys: [.isDirectoryKey, .isHiddenKey, .fileSizeKey, .contentModificationDateKey],
                        options: options
                    )
                    return urls.compactMap { url -> RemoteEntry? in
                        guard let values = try? url.resourceValues(forKeys: [
                            .isDirectoryKey, .isHiddenKey, .fileSizeKey, .contentModificationDateKey
                        ]) else { return nil }
                        let name = url.lastPathComponent
                        if !showHidden {
                            let isHidden = (values.isHidden ?? false) || name.hasPrefix(".")
                            guard !isHidden else { return nil }
                        }
                        return RemoteEntry(
                            name: name,
                            isDirectory: values.isDirectory ?? false,
                            size: values.fileSize.map(Int64.init),
                            modified: values.contentModificationDate
                        )
                    }.sorted {
                        if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                        return $0.name.localizedStandardCompare($1.name) == .orderedAscending
                    }
                }.value
            }
        } catch is CancellationError {
            throw SMBConnectionError.cancelled
        } catch let error as SMBConnectionError {
            throw error
        } catch {
            throw SMBConnectionError.directoryListingFailed
        }
    }

    func disconnect(_ session: SMBRemoteSession) async {
        // The user owns the system mount. This only ends the app-side representation;
        // it never invokes an unmount command or touches credentials.
        _ = session
    }

    func mountedURL(for session: SMBRemoteSession) async -> URL? {
        if let url = session.mountURL { return url }
        return await mountFlow.mountedURL(for: session.location)
    }

    private func validate(_ location: RemoteLocation) throws {
        guard location.scheme == .smb else { throw SMBConnectionError.invalidLocation }
        guard (1...65535).contains(location.port) else { throw SMBConnectionError.invalidPort }
    }

    private func containedURL(for remotePath: String, under root: URL) throws -> URL {
        let rootURL = ResolvedPathContainment.resolved(root)
        let candidate = rootURL
            .appendingPathComponent(remotePath.trimmingCharacters(in: CharacterSet(charactersIn: "/")), isDirectory: true)
            .standardizedFileURL
        guard ResolvedPathContainment.contains(candidate, within: rootURL) else {
            throw SMBConnectionError.pathEscapesMount
        }
        return candidate
    }

    private func withTimeout<T: Sendable>(
        _ timeout: Duration,
        operation: @escaping @Sendable () async throws -> T
    ) async throws -> T {
        try await withThrowingTaskGroup(of: T.self) { group in
            group.addTask {
                try Task.checkCancellation()
                return try await operation()
            }
            group.addTask {
                try await Task.sleep(for: timeout)
                throw SMBConnectionError.timedOut
            }
            defer { group.cancelAll() }
            return try await group.next()!
        }
    }
}
