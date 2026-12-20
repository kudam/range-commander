import Darwin
import Foundation

struct PermissionTarget: Sendable {
    let url: URL
    let identity: FileObjectIdentity
    let mode: UInt16
    var isDirectory: Bool { identity.kind == S_IFDIR }
}

struct PermissionFailure: Sendable, Identifiable {
    let id = UUID()
    let url: URL
    let message: String
}

struct PermissionChange: Sendable {
    let target: PermissionTarget
    let appliedMode: UInt16
}

struct PermissionResult: Sendable {
    var changed = 0
    var failures: [PermissionFailure] = []
    var cancelled = false
    var undoChanges: [PermissionChange] = []
}

/// All entry points run on a worker. Paths are walked from / with no-follow
/// directory descriptors; descendants are accessed relative to their open parent.
struct PermissionService: Sendable {
    var mounts: @Sendable () throws -> [MountedVolume] = { try MountedVolumeTable.read() }
    var didChange: @Sendable (URL) -> Void = { _ in }

    func prepare(_ urls: [URL]) -> (targets: [PermissionTarget], failures: [PermissionFailure]) {
        var targets: [PermissionTarget] = []
        var failures: [PermissionFailure] = []
        do {
            let volumes = try mounts()
            for url in urls {
                do {
                    try Task.checkCancellation()
                    let parent = try openParent(url, volumes: volumes)
                    defer { close(parent) }
                    let info = try status(url.lastPathComponent, parent: parent)
                    try requireSupported(info)
                    targets.append(PermissionTarget(url: url, identity: identity(info), mode: UInt16(info.st_mode & 0o7777)))
                } catch { failures.append(failure(url, error)) }
            }
        } catch { failures = urls.map { failure($0, error) } }
        return (targets, failures)
    }

    func apply(_ targets: [PermissionTarget], mode: UInt16, recursive: Bool,
               progress: @Sendable (Int) -> Void = { _ in }) -> PermissionResult {
        var result = PermissionResult()
        guard mode <= 0o777 else { return result }
        do {
            let volumes = try mounts()
            var visited = Set<String>()
            func visit(_ url: URL, name: String, parent: Int32, expected: FileObjectIdentity?, rootDevice: dev_t) throws {
                try Task.checkCancellation()
                do {
                    guard FinderTagService.supports(url, mounts: volumes) else { throw PermissionError.localOnly }
                    let info = try status(name, parent: parent)
                    try requireSupported(info)
                    let found = identity(info)
                    guard expected == nil || expected == found else { throw PermissionError.changed }
                    guard info.st_dev == rootDevice else { throw PermissionError.localOnly }
                    let key = "\(info.st_dev):\(info.st_ino)"
                    guard visited.insert(key).inserted else { return }
                    let target = PermissionTarget(url: url, identity: found, mode: UInt16(info.st_mode & 0o7777))
                    if recursive && target.isDirectory {
                        // Postorder keeps traversal possible when removing directory
                        // read/search bits. Cancellation leaves completed changes in place.
                        let fd = openat(parent, name, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                        if fd < 0 { result.failures.append(failure(url, posixError())) }
                        else {
                            var opened = stat()
                            guard fstat(fd, &opened) == 0, identity(opened) == found else {
                                close(fd); throw PermissionError.changed
                            }
                            guard let directory = fdopendir(fd) else {
                                let error = posixError(); close(fd); throw error
                            }
                            defer { closedir(directory) }
                            while true {
                                try Task.checkCancellation()
                                errno = 0
                                guard let entry = readdir(directory) else {
                                    if errno != 0 { result.failures.append(failure(url, posixError())) }
                                    break
                                }
                                let child = withUnsafePointer(to: &entry.pointee.d_name) {
                                    $0.withMemoryRebound(to: CChar.self, capacity: Int(entry.pointee.d_namlen) + 1) { String(cString: $0) }
                                }
                                if child == "." || child == ".." { continue }
                                try visit(url.appendingPathComponent(child), name: child, parent: fd, expected: nil, rootDevice: rootDevice)
                            }
                        }
                    }
                    try Task.checkCancellation()
                    let applied = (target.mode & 0o7000) | mode
                    if applied != target.mode {
                        try change(target, parent: parent, to: applied, expectedMode: target.mode)
                        result.changed += 1
                        if !recursive { result.undoChanges.append(PermissionChange(target: target, appliedMode: applied)) }
                        didChange(url)
                        if result.changed == 1 || result.changed % 100 == 0 { progress(result.changed) }
                    }
                } catch is CancellationError { throw CancellationError() }
                catch { result.failures.append(failure(url, error)) }
            }
            for target in targets {
                try Task.checkCancellation()
                do {
                    let parent = try openParent(target.url, volumes: volumes)
                    defer { close(parent) }
                    try visit(target.url, name: target.url.lastPathComponent, parent: parent,
                              expected: target.identity, rootDevice: target.identity.device)
                } catch is CancellationError { throw CancellationError() }
                catch { result.failures.append(failure(target.url, error)) }
            }
        } catch is CancellationError { result.cancelled = true }
        catch { result.failures += targets.map { failure($0.url, error) } }
        progress(result.changed)
        return result
    }

    func restore(_ change: PermissionChange) throws {
        try Task.checkCancellation()
        let parent = try openParent(change.target.url, volumes: mounts())
        defer { close(parent) }
        try self.change(change.target, parent: parent, to: change.target.mode, expectedMode: change.appliedMode)
    }

    private func change(_ target: PermissionTarget, parent: Int32, to mode: UInt16, expectedMode: UInt16) throws {
        let name = target.url.lastPathComponent
        func validate(_ info: stat) throws {
            guard identity(info) == target.identity, UInt16(info.st_mode & 0o7777) == expectedMode else {
                throw PermissionError.changed
            }
        }
        try validate(status(name, parent: parent))
        let fd = openat(parent, name, O_RDONLY | O_NONBLOCK | O_NOFOLLOW | O_CLOEXEC)
        if fd >= 0 {
            defer { close(fd) }
            var info = stat()
            guard fstat(fd, &info) == 0 else { throw posixError() }
            try validate(info)
            guard fchmod(fd, mode_t(mode)) == 0 else { throw posixError() }
        } else {
            // The owner can chmod a mode-000 file even though it cannot be opened
            // for reading. An anchored no-follow chmod also makes Undo possible
            // after removing read bits. A raced-in symlink cannot affect its target.
            guard errno == EACCES else { throw posixError() }
            try validate(status(name, parent: parent))
            guard fchmodat(parent, name, mode_t(mode), AT_SYMLINK_NOFOLLOW) == 0 else { throw posixError() }
        }
    }

    private func openParent(_ url: URL, volumes: [MountedVolume]) throws -> Int32 {
        guard url.isFileURL, url.path != "/", FinderTagService.supports(url, mounts: volumes) else {
            throw PermissionError.localOnly
        }
        let physical = FileDropPlanner.physicalSystemAliasURL(url.standardizedFileURL)
        var fd = open("/", O_SEARCH | O_CLOEXEC)
        guard fd >= 0 else { throw posixError() }
        var prefix = URL(fileURLWithPath: "/")
        do {
            for component in physical.deletingLastPathComponent().pathComponents.dropFirst() {
                try Task.checkCancellation()
                prefix.appendPathComponent(component)
                guard FinderTagService.supports(prefix, mounts: volumes) else { throw PermissionError.localOnly }
                let next = openat(fd, component, O_SEARCH | O_NOFOLLOW | O_CLOEXEC)
                guard next >= 0 else { throw posixError() }
                close(fd); fd = next
            }
            return fd
        } catch { close(fd); throw error }
    }

    private func status(_ name: String, parent: Int32) throws -> stat {
        var info = stat()
        guard fstatat(parent, name, &info, AT_SYMLINK_NOFOLLOW) == 0 else { throw posixError() }
        return info
    }

    private func identity(_ info: stat) -> FileObjectIdentity {
        FileObjectIdentity(device: info.st_dev, inode: info.st_ino, kind: info.st_mode & S_IFMT,
                           birthSeconds: Int64(info.st_birthtimespec.tv_sec),
                           birthNanoseconds: Int64(info.st_birthtimespec.tv_nsec))
    }

    private func requireSupported(_ info: stat) throws {
        if info.st_mode & S_IFMT == S_IFLNK { throw PermissionError.symbolicLink }
        guard [S_IFREG, S_IFDIR].contains(info.st_mode & S_IFMT) else { throw PermissionError.unsupported }
    }

    private func posixError() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
    private func failure(_ url: URL, _ error: Error) -> PermissionFailure {
        PermissionFailure(url: url, message: error.localizedDescription)
    }
}

enum PermissionError: LocalizedError {
    case localOnly, symbolicLink, unsupported, changed
    var errorDescription: String? {
        switch self {
        case .localOnly: L10n.string("permissions.error.localOnly")
        case .symbolicLink: L10n.string("permissions.error.symbolicLink")
        case .unsupported: L10n.string("permissions.error.unsupported")
        case .changed: L10n.string("permissions.error.changed")
        }
    }
}
