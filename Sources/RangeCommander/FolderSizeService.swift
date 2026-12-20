import Foundation
import Darwin

struct FolderSizeProgress: Equatable, Sendable {
    var scannedItems: Int = 0
    var files: Int = 0
    var directories: Int = 0
    var logicalBytes: UInt64 = 0
    var skippedItems: Int = 0
    var representativeErrorPath: String?
}

enum FolderSizeOutcome: Equatable, Sendable {
    case completed(FolderSizeProgress)
    case partial(FolderSizeProgress)
    case cancelled(FolderSizeProgress)

    var progress: FolderSizeProgress {
        switch self {
        case .completed(let value), .partial(let value), .cancelled(let value): value
        }
    }
}

enum FolderSizePresentationStatus: Equatable {
    case scanning
    case completed
    case partial
    case cancelled
}

struct FolderSizePresentation: Identifiable, Equatable {
    let id: UUID
    let sourcePanelID: PanelID
    let sourceTabID: UUID
    let directory: URL
    var progress: FolderSizeProgress
    var status: FolderSizePresentationStatus

    init(id: UUID = UUID(), sourcePanelID: PanelID, sourceTabID: UUID, directory: URL) {
        self.id = id
        self.sourcePanelID = sourcePanelID
        self.sourceTabID = sourceTabID
        self.directory = directory.standardizedFileURL
        self.progress = FolderSizeProgress(directories: 1)
        self.status = .scanning
    }
}

enum FolderSizeNode: Sendable {
    case directory(URL)
    case regularFile(URL, UInt64)
    case symbolicLink(URL)
    case special(URL)
    case failure(URL)
}

protocol FolderSizeNodeIterator {
    func next() -> FolderSizeNode?
}

struct FolderSizeService: Sendable {
    var progressInterval: TimeInterval = 0.15
    var progressItemInterval = 64

    static func isRealDirectory(_ url: URL) -> Bool {
        guard url.isFileURL, url.path.hasPrefix("/") else { return false }
        var info = stat()
        return url.path.withCString { Darwin.lstat($0, &info) == 0 && (info.st_mode & S_IFMT) == S_IFDIR }
    }

    func scan(
        root: URL,
        iterator: any FolderSizeNodeIterator,
        isCancelled: () -> Bool = { false },
        onProgress: (FolderSizeProgress) -> Void = { _ in },
        now: () -> TimeInterval = { ProcessInfo.processInfo.systemUptime }
    ) -> FolderSizeOutcome {
        guard Self.isRealDirectory(root) else {
            return .partial(FolderSizeProgress(skippedItems: 1, representativeErrorPath: root.path))
        }

        var progress = FolderSizeProgress(directories: 1)
        var lastReportedAt = now()
        var lastReportedCount = 0
        var isPartial = false

        while true {
            if isCancelled() { return .cancelled(progress) }
            guard let node = iterator.next() else { break }
            if isCancelled() { return .cancelled(progress) }

            switch node {
            case .directory:
                progress.directories += 1
                progress.scannedItems += 1
            case .regularFile(_, let size):
                progress.files += 1
                progress.scannedItems += 1
                let (sum, overflowed) = progress.logicalBytes.addingReportingOverflow(size)
                progress.logicalBytes = overflowed ? UInt64.max : sum
                if overflowed {
                    isPartial = true
                    markSkipped(at: root.path, progress: &progress)
                }
            case .symbolicLink, .special:
                // These entries are intentionally excluded from logical byte totals.
                progress.scannedItems += 1
            case .failure(let url):
                isPartial = true
                progress.scannedItems += 1
                markSkipped(at: url.path, progress: &progress)
            }

            let currentTime = now()
            if progress.scannedItems - lastReportedCount >= progressItemInterval
                || currentTime - lastReportedAt >= progressInterval {
                onProgress(progress)
                lastReportedAt = currentTime
                lastReportedCount = progress.scannedItems
            }
        }

        onProgress(progress)
        return isPartial ? .partial(progress) : .completed(progress)
    }

    func scan(
        root: URL,
        isCancelled: @escaping () -> Bool = { false },
        onProgress: @escaping (FolderSizeProgress) -> Void = { _ in }
    ) -> FolderSizeOutcome {
        scan(root: root, iterator: Self.fileSystemIterator(root: root), isCancelled: isCancelled, onProgress: onProgress)
    }

    /// The walk that `scan(root:)` uses: lstat only, links are counted but never followed.
    static func fileSystemIterator(root: URL) -> any FolderSizeNodeIterator {
        FileManagerFolderSizeIterator(root: root)
    }

    private func markSkipped(at path: String, progress: inout FolderSizeProgress) {
        progress.skippedItems += 1
        if progress.representativeErrorPath == nil, !path.isEmpty {
            progress.representativeErrorPath = path
        }
    }
}

private final class FolderSizeErrorQueue: @unchecked Sendable {
    private let lock = NSLock()
    private var paths: [URL] = []

    func append(_ url: URL) {
        lock.lock()
        paths.append(url)
        lock.unlock()
    }

    func pop() -> URL? {
        lock.lock()
        defer { lock.unlock() }
        guard !paths.isEmpty else { return nil }
        return paths.removeFirst()
    }
}

private final class FileManagerFolderSizeIterator: FolderSizeNodeIterator {
    private let errors = FolderSizeErrorQueue()
    private let root: URL
    private var enumerators: [FileManager.DirectoryEnumerator] = []
    private var didReportUnavailableEnumerator = false

    init(root: URL) {
        self.root = root
        if let enumerator = makeEnumerator(at: root) { enumerators.append(enumerator) }
    }

    func next() -> FolderSizeNode? {
        if let path = errors.pop() { return .failure(path) }
        guard !enumerators.isEmpty else {
            guard !didReportUnavailableEnumerator else { return nil }
            didReportUnavailableEnumerator = true
            return .failure(root)
        }

        while let enumerator = enumerators.last {
            if let path = errors.pop() { return .failure(path) }
            guard let url = enumerator.nextObject() as? URL else {
                if let path = errors.pop() { return .failure(path) }
                enumerators.removeLast()
                continue
            }

            var info = stat()
            guard url.path.withCString({ Darwin.lstat($0, &info) }) == 0 else {
                return .failure(url)
            }
            switch info.st_mode & S_IFMT {
            case S_IFDIR:
                // Enumerate each directory explicitly. Foundation treats package
                // descendants as opaque in a recursive walk, so a child enumerator
                // ensures .app and other package contents are included.
                enumerator.skipDescendants()
                if let children = makeEnumerator(at: url) { enumerators.append(children) }
                else { errors.append(url) }
                return .directory(url)
            case S_IFREG:
                guard info.st_size >= 0 else { return .failure(url) }
                return .regularFile(url, UInt64(info.st_size))
            case S_IFLNK:
                enumerator.skipDescendants()
                return .symbolicLink(url)
            default:
                return .special(url)
            }
        }
        return nil
    }

    private func makeEnumerator(at url: URL) -> FileManager.DirectoryEnumerator? {
        FileManager.default.enumerator(
            at: url,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: [],
            errorHandler: { [errors] failingURL, _ in
                errors.append(failingURL)
                return true
            }
        )
    }
}

/// A calculated folder size shown in the Size column (#206). Only `.completed` is final; every
/// other state is marked in the cell and explained in its help tag and to VoiceOver.
struct FolderSizeColumnValue: Equatable, Sendable {
    enum Status: Equatable, Sendable {
        case queued, scanning, completed, partial, cancelled
    }

    var status: Status
    var logicalBytes: UInt64

    var isFinal: Bool { status == .completed }

    /// The bytes found so far; nil while the folder waits for its scan.
    var sortBytes: UInt64? { status == .queued ? nil : logicalBytes }

    private var formattedBytes: String { FileEntry.formattedSize(Int64(clamping: logicalBytes)) }

    var displayText: String {
        switch status {
        case .queued: "…"
        case .scanning: L10n.string("folderSizes.value.scanning", formattedBytes)
        case .completed: formattedBytes
        case .partial, .cancelled: L10n.string("folderSizes.value.atLeast", formattedBytes)
        }
    }

    /// The help tag and VoiceOver label of an unfinished value.
    var annotation: String? {
        switch status {
        case .queued: L10n.string("folderSizes.note.queued")
        case .scanning: L10n.string("folderSizes.note.scanning", formattedBytes)
        case .completed: nil
        case .partial: L10n.string("folderSizes.note.partial", formattedBytes)
        case .cancelled: L10n.string("folderSizes.note.cancelled", formattedBytes)
        }
    }
}

/// Calculates the sizes of several folders for the Size column (#206) with `FolderSizeService`,
/// a few scans at a time and off the main actor. Progress is merged and published at most once
/// per `flushInterval`, so the panel and its table update in batches rather than per item.
/// Nothing is stored beyond this object.
@MainActor
final class FolderSizeColumnScanner {
    /// Scans that may run at once for one panel: fewer on a volume that may be on the network.
    static func concurrencyLimit(isPossiblyNetwork: Bool) -> Int { isPossiblyNetwork ? 1 : 2 }

    var service = FolderSizeService()
    /// Tests replace the walk to hold a scan or to inject unreadable items.
    var makeIterator: @Sendable (URL) -> any FolderSizeNodeIterator = { FolderSizeService.fileSystemIterator(root: $0) }
    var flushInterval: TimeInterval = 0.2
    var scheduleFlush: (TimeInterval, @escaping @MainActor () -> Void) -> Void = { delay, flush in
        DispatchQueue.main.asyncAfter(deadline: .now() + delay) { MainActor.assumeIsolated { flush() } }
    }
    /// Receives every published state; `runEnded` is true when no scan is queued or running.
    var onPublish: (_ values: [String: FolderSizeColumnValue], _ runEnded: Bool) -> Void = { _, _ in }

    private(set) var values: [String: FolderSizeColumnValue] = [:]
    /// The most scans that existed at the same time, including stopped ones that had not ended yet.
    private(set) var maxConcurrentScans = 0

    private struct Job {
        let id: String
        let url: URL
        let token = UUID()
    }

    private struct Running {
        let job: Job
        let task: Task<FolderSizeOutcome, Never>
        var isStopped = false
    }

    private var working: [String: FolderSizeColumnValue] = [:]
    private var queue: [Job] = []
    /// Stopped scans stay here until they have ended: they still count against the limit and
    /// keep their volume in use.
    private var running: [UUID: Running] = [:]
    /// The scan whose results a folder shows; any other scan of it is ignored.
    private var currentTokens: [String: UUID] = [:]
    private var limit = 2
    private var isDirty = false
    private var isFlushScheduled = false

    deinit {
        for item in running.values { item.task.cancel() }
    }

    /// Something is queued or running that has not been stopped.
    var hasActiveWork: Bool { !queue.isEmpty || running.values.contains { !$0.isStopped } }
    /// Something is queued or has not ended yet, stopped or not.
    var isRunning: Bool { !queue.isEmpty || !running.isEmpty }
    /// The folders that are queued or whose scan has not ended.
    var scannedRoots: [URL] { queue.map(\.url) + running.values.map(\.job.url) }

    /// Queues folders that are not already waiting or being scanned, and publishes them at once.
    func start(_ targets: [(id: String, url: URL)], concurrencyLimit: Int) {
        limit = max(1, concurrencyLimit)
        for target in targets {
            if let token = currentTokens[target.id],
               queue.contains(where: { $0.token == token }) || running[token]?.isStopped == false { continue }
            let job = Job(id: target.id, url: target.url)
            currentTokens[target.id] = job.token
            queue.append(job)
            stage(target.id, FolderSizeColumnValue(status: .queued, logicalBytes: 0))
        }
        pump()
        flush()
    }

    /// Stops every scan; a folder that was not started yet loses its mark. Returns false when
    /// nothing was queued or running.
    @discardableResult
    func cancel() -> Bool {
        guard hasActiveWork else { return false }
        for job in queue {
            currentTokens[job.id] = nil
            working[job.id] = nil
        }
        queue.removeAll()
        isDirty = true
        for (token, item) in running where !item.isStopped {
            running[token]?.isStopped = true
            item.task.cancel()
            if currentTokens[item.job.id] == token {
                stage(item.job.id, FolderSizeColumnValue(status: .cancelled, logicalBytes: working[item.job.id]?.logicalBytes ?? 0))
            }
        }
        flush()
        return true
    }

    /// Stops every scan and forgets every value, e.g. on navigation or refresh.
    func discard() {
        stopAll()
        queue.removeAll()
        currentTokens.removeAll()
        working.removeAll()
        isDirty = false
        guard !values.isEmpty else { return }
        values = [:]
        onPublish(values, false)
    }

    /// Forgets the folders that are no longer listed and stops their scans.
    func retain(_ ids: Set<String>) {
        let active = running.values.filter { !$0.isStopped }.map(\.job.id)
        let gone = Set(working.keys).union(queue.map(\.id)).union(active).subtracting(ids)
        guard !gone.isEmpty else { return }
        queue.removeAll { gone.contains($0.id) }
        for (token, item) in running where !item.isStopped && gone.contains(item.job.id) {
            running[token]?.isStopped = true
            item.task.cancel()
        }
        for id in gone {
            currentTokens[id] = nil
            working[id] = nil
        }
        values = working
        isDirty = false
        onPublish(values, false)
    }

    private func stopAll() {
        for (token, item) in running where !item.isStopped {
            running[token]?.isStopped = true
            item.task.cancel()
        }
    }

    private func pump() {
        while running.count < limit, !queue.isEmpty {
            launch(queue.removeFirst())
        }
        maxConcurrentScans = max(maxConcurrentScans, running.count)
    }

    private func launch(_ job: Job) {
        let service = service
        let makeIterator = makeIterator
        let id = job.id
        let token = job.token
        let root = job.url
        // The scan checks with lstat that the root is still a real folder, on its own thread.
        let task = Task.detached(priority: .utility) { [weak self] in
            service.scan(root: root, iterator: makeIterator(root), isCancelled: { Task.isCancelled }) { progress in
                Task { @MainActor [weak self] in self?.record(progress, id: id, token: token) }
            }
        }
        running[token] = Running(job: job, task: task)
        stage(id, FolderSizeColumnValue(status: .scanning, logicalBytes: 0))
        Task { @MainActor [weak self] in
            let outcome = await task.value
            self?.finish(job, outcome: outcome)
        }
    }

    private func record(_ progress: FolderSizeProgress, id: String, token: UUID) {
        guard running[token]?.isStopped == false, currentTokens[id] == token else { return }
        stage(id, FolderSizeColumnValue(status: .scanning, logicalBytes: progress.logicalBytes))
    }

    private func finish(_ job: Job, outcome: FolderSizeOutcome) {
        running[job.token] = nil
        if currentTokens[job.id] == job.token {
            currentTokens[job.id] = nil
            let status: FolderSizeColumnValue.Status = switch outcome {
            case .completed: .completed
            case .partial: .partial
            case .cancelled: .cancelled
            }
            stage(job.id, FolderSizeColumnValue(status: status, logicalBytes: outcome.progress.logicalBytes))
        }
        pump()
        // The end of a run is published even when its last value did not change, e.g. a scan
        // stopped by Escape that ends with the value the stop already showed: the panel
        // reorders by size only when it learns that the run has ended.
        if !isRunning { markDirty() }
    }

    /// Only the working copy changes here; the panel sees it at the next flush.
    private func stage(_ id: String, _ value: FolderSizeColumnValue) {
        guard working[id] != value else { return }
        working[id] = value
        markDirty()
    }

    private func markDirty() {
        isDirty = true
        guard !isFlushScheduled else { return }
        isFlushScheduled = true
        scheduleFlush(flushInterval) { [weak self] in
            guard let self else { return }
            self.isFlushScheduled = false
            self.flush()
        }
    }

    private func flush() {
        guard isDirty else { return }
        isDirty = false
        values = working
        onPublish(values, !isRunning)
    }
}
