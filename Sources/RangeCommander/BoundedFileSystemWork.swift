import Foundation

enum FileSystemWorkError: LocalizedError {
    case unavailable
    var errorDescription: String? { L10n.string("volume.unavailable") }
}

/// Cancellation cannot interrupt a filesystem syscall stuck in the kernel. Keep its
/// slot occupied until it really returns; never enqueue more work behind stuck calls.
final class BoundedFileSystemWork: @unchecked Sendable {
    static let volumes = BoundedFileSystemWork(limit: 1)
    static let localMetadata = BoundedFileSystemWork(limit: 2)
    // Passive reads may stall in openat. They must never take admission from an
    // explicit metadata action; cancellation still retains a stuck syscall's slot.
    static let finderTags = BoundedFileSystemWork(limit: 2)
    static let networkMetadata = BoundedFileSystemWork(limit: 4)
    static let connections = BoundedFileSystemWork(limit: 2)
    static let localDirectories = BoundedFileSystemWork(limit: 4)
    static let networkDirectories = BoundedFileSystemWork(limit: 2)
    static let observers = BoundedFileSystemWork(limit: 2)
    // One slot: a root probe stuck on a dead volume must not pile up further scans.
    static let mirrorRecovery = BoundedFileSystemWork(limit: 1)
    // More slots: a target stuck on a dead volume must not hide the originals on other volumes.
    static let replacedOriginals = BoundedFileSystemWork(limit: 4)

    private let lock = NSLock()
    private let limit: Int
    private var running = 0
    private var runningKeys = Set<String>()

    init(limit: Int) { self.limit = limit }

    static func metadata(for url: URL) -> BoundedFileSystemWork {
        MountedVolumeTable.isPossiblyNetwork(url) ? networkMetadata : localMetadata
    }

    static func directories(for url: URL) -> BoundedFileSystemWork {
        MountedVolumeTable.isPossiblyNetwork(url) ? networkDirectories : localDirectories
    }

    private func reserve(key: String?) -> Bool {
        lock.lock()
        defer { lock.unlock() }
        guard running < limit, key.map({ !runningKeys.contains($0) }) ?? true else { return false }
        running += 1
        if let key { runningKeys.insert(key) }
        return true
    }

    private func release(key: String?) {
        lock.lock()
        running -= 1
        if let key { runningKeys.remove(key) }
        lock.unlock()
    }

    /// Writes use waitForCompletion so their caller keeps its mutation reservation
    /// until the syscall returns. The timeout still bounds waiting for admission.
    func run<T: Sendable>(
        timeout: TimeInterval = 1,
        key: String? = nil,
        waitForCompletion: Bool = false,
        discard: @escaping @Sendable (T) -> Void = { _ in },
        operation: @escaping @Sendable () throws -> T
    ) async throws -> T {
        try Task.checkCancellation()
        let deadline = ProcessInfo.processInfo.systemUptime + timeout
        while !reserve(key: key) {
            guard ProcessInfo.processInfo.systemUptime < deadline else { throw FileSystemWorkError.unavailable }
            try await Task.sleep(for: .milliseconds(10))
        }
        let request = FileSystemWorkRequest<T>(discard: discard)
        return try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { continuation in
                request.install(continuation)
                let remaining = max(0, deadline - ProcessInfo.processInfo.systemUptime)
                if !waitForCompletion {
                    DispatchQueue.global(qos: .utility).asyncAfter(deadline: .now() + remaining) {
                        request.complete(.failure(FileSystemWorkError.unavailable))
                    }
                }
                DispatchQueue.global(qos: .utility).async { [self] in
                    defer { release(key: key) }
                    guard !request.isComplete else { return }
                    request.complete(Result { try operation() })
                }
            }
        } onCancel: {
            if !waitForCompletion { request.complete(.failure(CancellationError())) }
        }
    }
}

private final class FileSystemWorkRequest<T: Sendable>: @unchecked Sendable {
    private let lock = NSLock()
    private var continuation: CheckedContinuation<T, Error>?
    private var result: Result<T, Error>?
    private let discard: @Sendable (T) -> Void

    init(discard: @escaping @Sendable (T) -> Void) { self.discard = discard }

    var isComplete: Bool {
        lock.lock()
        defer { lock.unlock() }
        return result != nil
    }

    func install(_ continuation: CheckedContinuation<T, Error>) {
        lock.lock()
        let result = result
        if result == nil { self.continuation = continuation }
        lock.unlock()
        if let result { continuation.resume(with: result) }
    }

    func complete(_ result: Result<T, Error>) {
        lock.lock()
        guard self.result == nil else {
            lock.unlock()
            if case .success(let value) = result { discard(value) }
            return
        }
        self.result = result
        let continuation = continuation
        self.continuation = nil
        lock.unlock()
        continuation?.resume(with: result)
    }
}
