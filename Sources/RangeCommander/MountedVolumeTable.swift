import Darwin
import Foundation

struct MountedVolume: Sendable {
    let url: URL
    let source: String
    let isLocal: Bool
    var isHidden = false

    func checkAvailability() throws {
        guard !isLocal else { return }
        // Attribute values can survive in the vnode/URL cache while readdir hangs.
        // Read at most one directory entry, only on a bounded background worker.
        guard let directory = opendir(url.path) else { throw FileSystemWorkError.unavailable }
        defer { closedir(directory) }
        errno = 0
        if readdir(directory) == nil, errno != 0 { throw FileSystemWorkError.unavailable }
    }

    func matchesSMB(_ location: RemoteLocation) -> Bool {
        guard !isLocal, source.hasPrefix("//"),
              let share = location.path.split(separator: "/").first,
              let components = URLComponents(string: "smb:" + source),
              components.host?.caseInsensitiveCompare(location.host) == .orderedSame,
              components.port == nil || components.port == location.port,
              let mountedShare = components.path.split(separator: "/").first else { return false }
        return mountedShare.caseInsensitiveCompare(share) == .orderedSame
    }
}

enum MountedVolumeTable {
    private static let cache = Cache()
    private final class Cache: @unchecked Sendable {
        let lock = NSLock()
        var volumes: [MountedVolume] = []
    }

    /// Kernel mount records only: no NetFS remount URL, statfs(path), or server IO.
    /// The reentrant variant gives each caller an owned buffer.
    static func read() throws -> [MountedVolume] {
        var buffer: UnsafeMutablePointer<statfs>?
        let count = getmntinfo_r_np(&buffer, MNT_NOWAIT)
        guard count > 0, let buffer else { throw FileSystemWorkError.unavailable }
        defer { free(buffer) }
        let volumes = (0..<Int(count)).map { index -> MountedVolume in
            var record = buffer[index]
            let path = withUnsafePointer(to: &record.f_mntonname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            let source = withUnsafePointer(to: &record.f_mntfromname) {
                $0.withMemoryRebound(to: CChar.self, capacity: Int(MAXPATHLEN)) { String(cString: $0) }
            }
            return MountedVolume(url: URL(fileURLWithPath: path, isDirectory: true), source: source,
                                 isLocal: record.f_flags & UInt32(MNT_LOCAL) != 0,
                                 isHidden: record.f_flags & UInt32(MNT_DONTBROWSE) != 0)
        }
        cache.lock.lock()
        cache.volumes = volumes
        cache.lock.unlock()
        return volumes
    }

    static func snapshot() async throws -> [MountedVolume] {
        try await BoundedFileSystemWork.volumes.run { try read() }
    }

    /// Main-thread routing uses only the last kernel snapshot. Until the first
    /// snapshot, treat /Volumes conservatively, so a dead share cannot use local slots.
    static func isPossiblyNetwork(_ url: URL) -> Bool {
        let path = url.standardizedFileURL.path
        cache.lock.lock()
        let volume = cache.volumes.filter {
            $0.url.path == path || path.isPath(below: $0.url.path)
        }.max { $0.url.path.count < $1.url.path.count }
        cache.lock.unlock()
        if let volume, volume.url.path != "/" { return !volume.isLocal }
        return path == "/Volumes" || path.hasPrefix("/Volumes/") || volume?.isLocal == false
    }
}

struct LocalVolumeLoader: Sendable {
    var mounts: @Sendable () throws -> [MountedVolume] = { try MountedVolumeTable.read() }
    var localMetadata: @Sendable (MountedVolume) throws -> LocalVolumeCandidate = { mount in
        let values = try mount.url.resourceValues(forKeys: [
            .isDirectoryKey, .volumeNameKey, .volumeIsEjectableKey, .volumeIsRemovableKey
        ])
        guard values.isDirectory == true else { throw FileSystemWorkError.unavailable }
        return LocalVolumeCandidate(url: mount.url, name: values.volumeName, isLocal: mount.isLocal,
                                    isEjectable: values.volumeIsEjectable ?? false,
                                    isRemovable: values.volumeIsRemovable ?? false)
    }
    var networkProbe: @Sendable (URL) throws -> Void = { url in
        try MountedVolume(url: url, source: "", isLocal: false).checkAvailability()
    }
    var localWork = BoundedFileSystemWork.localMetadata
    var navigationWork = BoundedFileSystemWork.connections
    var enumerationWork = BoundedFileSystemWork.volumes
    var timeout: TimeInterval = 1
    var navigationTimeout: TimeInterval = 8

    func load() async -> [LocalVolume] {
        guard let mounts = try? await enumerationWork.run(timeout: timeout, operation: mounts) else { return [] }
        return await withTaskGroup(of: LocalVolumeCandidate.self) { group in
            var candidates: [LocalVolumeCandidate] = []
            for mount in mounts where !mount.isHidden {
                // A mount record establishes presence, not server responsiveness.
                // Never open or stat a network path during passive discovery.
                if !mount.isLocal {
                    candidates.append(LocalVolumeCandidate(url: mount.url, name: nil, isLocal: false, availability: .unknown))
                    continue
                }
                group.addTask {
                    if let candidate = try? await localWork.run(timeout: timeout, key: mount.url.path, operation: { try localMetadata(mount) }) {
                        return candidate
                    }
                    return LocalVolumeCandidate(url: mount.url, name: nil, isLocal: true, availability: .unavailable)
                }
            }
            for await candidate in group { candidates.append(candidate) }
            return LocalVolumeCatalog.catalog(candidates)
        }
    }

    /// Called only in response to the user's request to open a volume.
    func availabilityForUserNavigation(to volume: LocalVolume) async -> VolumeAvailability {
        guard volume.isNetwork else { return .available }
        let succeeded = try? await navigationWork.run(timeout: navigationTimeout, key: volume.url.path) {
            try networkProbe(volume.url)
            return true
        }
        return succeeded == true ? .available : .unavailable
    }
}
