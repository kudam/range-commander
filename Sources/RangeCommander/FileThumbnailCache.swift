import AppKit
import QuickLookThumbnailing
import Darwin

/// Only visible cells subscribe. All filesystem checks, requests and cache work
/// run on this serial worker, with at most four Quick Look requests in flight.
final class FileThumbnailCache: @unchecked Sendable {
    static let shared = FileThumbnailCache()
    static let countLimit = 256
    static let costLimit = 32 * 1_024 * 1_024
    static let concurrentLimit = 4

    struct Key: Hashable, Sendable {
        let path: String
        let size: Int64
        let modified: Date?
        let scale: CGFloat

        init(entry: FileEntry, scale: CGFloat) {
            path = entry.id
            size = entry.size
            modified = entry.modified
            self.scale = scale
        }

        var cacheID: NSString { "\(path)\u{0}\(size)\u{0}\(modified?.timeIntervalSince1970 ?? 0)\u{0}\(scale)" as NSString }
    }

    private final class Value {
        let image: CGImage?
        init(_ image: CGImage?) { self.image = image }
    }

    private struct Job {
        let key: Key
        let completion: @MainActor @Sendable (CGImage?) -> Void
    }

    private let queue = DispatchQueue(label: "RangeCommander.thumbnails", qos: .utility)
    private let cache = NSCache<NSString, Value>()
    private var jobs: [UUID: Job] = [:]
    private var pending: [UUID] = []
    private var active: [UUID: QLThumbnailGenerator.Request] = [:]

    init() {
        cache.countLimit = Self.countLimit
        cache.totalCostLimit = Self.costLimit
    }

    @discardableResult
    func request(entry: FileEntry, scale: CGFloat,
                 completion: @escaping @MainActor @Sendable (CGImage?) -> Void) -> UUID {
        let id = UUID()
        let key = Key(entry: entry, scale: scale)
        queue.async {
            self.jobs[id] = Job(key: key, completion: completion)
            self.pending.append(id)
            self.startPending()
        }
        return id
    }

    func cancel(_ id: UUID) {
        queue.async {
            self.jobs[id] = nil
            self.pending.removeAll { $0 == id }
            if let request = self.active.removeValue(forKey: id) {
                QLThumbnailGenerator.shared.cancel(request)
            }
            self.startPending()
        }
    }

    /// Kernel records do not probe servers. Even opened network locations use
    /// generic icons/list mode; links cannot smuggle a network target into QL.
    static func permitsThumbnail(at url: URL, mounts: [MountedVolume]) -> Bool {
        guard url.isFileURL else { return false }
        let path = url.standardizedFileURL.path
        let mount = mounts.filter {
            path == $0.url.path || path.isPath(below: $0.url.path)
        }.max { $0.url.path.count < $1.url.path.count }
        guard let mount, mount.isLocal else { return false }
        if path.hasPrefix("/Volumes/"), mount.url.path == "/" { return false }
        return true
    }

    private static func isRegularFile(_ url: URL) -> Bool {
        var info = stat()
        return url.path.withCString { lstat($0, &info) } == 0 && info.st_mode & S_IFMT == S_IFREG
    }

    private func startPending() {
        dispatchPrecondition(condition: .onQueue(queue))
        while active.count < Self.concurrentLimit, !pending.isEmpty {
            let id = pending.removeFirst()
            guard let job = jobs[id] else { continue }
            if let value = cache.object(forKey: job.key.cacheID) {
                finish(id, image: value.image)
                continue
            }
            let url = URL(fileURLWithPath: job.key.path, isDirectory: false)
            guard let mounts = try? MountedVolumeTable.read(),
                  Self.permitsThumbnail(at: url, mounts: mounts),
                  FileDropPlanner.hasNoSymlinkComponents(url, includingLeaf: true),
                  Self.isRegularFile(url) else {
                finish(id, image: nil)
                continue
            }
            let request = QLThumbnailGenerator.Request(fileAt: url, size: CGSize(width: 80, height: 80),
                                                       scale: job.key.scale, representationTypes: .thumbnail)
            active[id] = request
            QLThumbnailGenerator.shared.generateBestRepresentation(for: request) { [weak self] representation, _ in
                let image = representation?.cgImage
                self?.queue.async { [weak self] in
                    guard let self, self.active.removeValue(forKey: id) != nil else { return }
                    if self.jobs[id] != nil {
                        let cost = image.map { $0.bytesPerRow * $0.height } ?? 0
                        self.cache.setObject(Value(image), forKey: job.key.cacheID, cost: cost)
                        self.finish(id, image: image)
                    }
                    self.startPending()
                }
            }
        }
    }

    private func finish(_ id: UUID, image: CGImage?) {
        guard let job = jobs.removeValue(forKey: id) else { return }
        Task { @MainActor in job.completion(image) }
    }
}
