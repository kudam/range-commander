import Foundation

/// The folder that a path leads to, without any links in its own path.
struct RealFolder: Equatable, Sendable {
    let url: URL
    let identity: FileObjectIdentity

    static func capture(at url: URL) throws -> Self {
        guard let path = url.path.withCString({ realpath($0, nil) }) else { throw FileManagerError.sourceMissing(url) }
        defer { free(path) }
        let real = URL(fileURLWithPath: String(cString: path), isDirectory: true)
        let identity = try FileObjectIdentity.capture(at: real)
        guard identity.kind == mode_t(S_IFDIR) else { throw FileManagerError.unsafeDestination(url) }
        return Self(url: real, identity: identity)
    }
}

struct ConfirmedDeletionTarget: Sendable {
    /// The path that the user sees. Only `realURL` is ever deleted.
    let url: URL
    let folder: RealFolder
    /// The exact name in the real folder. A selected link is never resolved.
    let realURL: URL
    let identity: FileObjectIdentity
    let snapshot: FileTreeSnapshot

    static func capture(_ url: URL) throws -> Self {
        let url = url.standardizedFileURL
        let folder = try RealFolder.capture(at: url.deletingLastPathComponent())
        let realURL = folder.url.appendingPathComponent(url.lastPathComponent, isDirectory: false)
        return Self(url: url, folder: folder, realURL: realURL, identity: try FileObjectIdentity.capture(at: realURL),
                    snapshot: try FileTreeSnapshot.capture(at: realURL))
    }
}

struct PermanentDeletionSnapshot: Sendable {
    /// Identity of the opened item. If that is a link, this is not the identity of its target.
    let rootIdentity: FileObjectIdentity
    let targets: [ConfirmedDeletionTarget]
}

typealias PermanentDeletionSnapshotPreparer = @Sendable (URL, [URL], URL?) throws -> PermanentDeletionSnapshot

struct PermanentDeletionFailure: LocalizedError, Sendable {
    let completed: [URL]
    let remaining: [URL]
    let cause: String
    var wasCancelled = false
    var errorDescription: String? {
        var lines = [cause, L10n.string("delete.permanent.completed", completed.count),
                     L10n.string("delete.permanent.remaining", remaining.map(\.path).joined(separator: ", "))]
        if !completed.isEmpty {
            lines.insert(L10n.string("delete.permanent.deleted", completed.map(\.path).joined(separator: ", ")), at: 2)
            lines.append(L10n.string("delete.permanent.notRestored"))
        }
        return lines.joined(separator: "\n")
    }
}

enum PermanentFileDeletion {
    static func captureSnapshot(root: URL, sources: [URL], remoteRoot: URL? = nil) throws -> PermanentDeletionSnapshot {
        let rootIdentity = try FileObjectIdentity.capture(at: root)
        let folder = try RealFolder.capture(at: root)
        guard root.path != "/", folder.url.path != "/", !sources.isEmpty else {
            throw FileManagerError.unsafeDestination(root)
        }
        let rootPath = root.standardizedFileURL.path
        guard sources.allSatisfy({ source in
            source.isFileURL && !source.pathComponents.contains("..")
                && source.deletingLastPathComponent().standardizedFileURL.path == rootPath
                && source.standardizedFileURL.path != rootPath
        }) else {
            throw FileManagerError.unsafeDestination(root)
        }
        if let remoteRoot {
            let realRemoteRoot = try RealFolder.capture(at: remoteRoot)
            guard ResolvedPathContainment.contains(root, within: remoteRoot),
                  ResolvedPathContainment.contains(folder.url, within: realRemoteRoot.url) else {
                throw SMBConnectionError.pathEscapesMount
            }
        }
        var targets: [ConfirmedDeletionTarget] = []
        for source in sources {
            try Task.checkCancellation()
            // A broken link leads nowhere, so only its folder, checked above, has to be in the mount.
            if let remoteRoot, !isBrokenLink(source), !ResolvedPathContainment.contains(source, within: remoteRoot) {
                throw SMBConnectionError.pathEscapesMount
            }
            let target = try ConfirmedDeletionTarget.capture(source)
            guard target.folder == folder else { throw FileManagerError.itemChangedSinceOperation(root) }
            targets.append(target)
        }
        try Task.checkCancellation()
        return PermanentDeletionSnapshot(rootIdentity: rootIdentity, targets: targets)
    }

    /// Only a link whose target is certainly missing. After any other error, the link counts as valid.
    private static func isBrokenLink(_ url: URL) -> Bool {
        var info = stat()
        return (try? FileObjectIdentity.capture(at: url))?.kind == mode_t(S_IFLNK)
            && url.path.withCString { stat($0, &info) == 0 ? 0 : errno } == ENOENT
    }

    static func isMountedVolumeRoot(
        _ url: URL, mounts: () throws -> [MountedVolume] = { try MountedVolumeTable.read() }
    ) -> Bool {
        let path = url.standardizedFileURL.path
        guard path != "/" else { return true }
        // Local mount records do not ask any mounted server to answer. Fail closed
        // when the safety check cannot obtain a snapshot.
        guard let volumes = try? mounts() else { return true }
        return volumes.contains { $0.url.standardizedFileURL.path == path }
    }

    /// Cancelling the current task stops before the next top-level item, never inside one. `progress`
    /// receives the number of removed top-level items after each of them.
    static func remove(_ targets: [ConfirmedDeletionTarget], from root: URL,
                       expectedRootIdentity: FileObjectIdentity,
                       mounts: () throws -> [MountedVolume] = { try MountedVolumeTable.read() },
                       progress: (Int) -> Void = { _ in }) throws {
        let rootPath = root.standardizedFileURL.path
        /// The opened item is the same, and its path still leads to the same real folder, also
        /// through links in its parents.
        func leads(to folder: RealFolder) -> Bool {
            expectedRootIdentity.matches(at: root) && (try? RealFolder.capture(at: root)) == folder
        }
        func isVolumeRoot(_ target: ConfirmedDeletionTarget) -> Bool {
            isMountedVolumeRoot(target.url, mounts: mounts) || isMountedVolumeRoot(target.realURL, mounts: mounts)
        }
        guard root.isFileURL, rootPath != "/", let folder = targets.first?.folder, folder.url.path != "/",
              [mode_t(S_IFDIR), mode_t(S_IFLNK)].contains(expectedRootIdentity.kind),
              targets.allSatisfy({ $0.folder == folder }), leads(to: folder) else {
            throw FileManagerError.unsafeDestination(root)
        }
        if let mountedRoot = targets.first(where: isVolumeRoot) {
            throw FileManagerError.unsafeDestination(mountedRoot.url)
        }
        var completed: [URL] = []
        do {
            // Validate every confirmed identity before the first destructive operation.
            for target in targets {
                let path = target.url.standardizedFileURL.path
                guard !path.split(separator: "/").contains(".."), path != rootPath,
                      target.url.deletingLastPathComponent().standardizedFileURL.path == rootPath,
                      target.identity.matches(at: target.realURL),
                      target.snapshot.matchesCurrent(at: target.realURL, fileManager: .default) else {
                    throw FileManagerError.itemChangedSinceOperation(target.url)
                }
            }
            for target in targets {
                try Task.checkCancellation()
                guard target.snapshot.matchesCurrent(at: target.realURL, fileManager: .default) else {
                    throw FileManagerError.itemChangedSinceOperation(target.url)
                }
                // The comparison above can take long. Cancel during it still keeps this item.
                try Task.checkCancellation()
                // Comparing a large tree takes long, and anything can change meanwhile. These checks
                // are quick, so only a short moment remains between them and the deletion.
                guard !isVolumeRoot(target) else { throw FileManagerError.unsafeDestination(target.url) }
                guard leads(to: folder) else { throw FileManagerError.itemChangedSinceOperation(root) }
                guard target.identity.matches(at: target.realURL) else {
                    throw FileManagerError.itemChangedSinceOperation(target.url)
                }
                // FileManager removes a symbolic link itself instead of traversing it.
                try FileManager.default.removeItem(at: target.realURL)
                completed.append(target.url)
                progress(completed.count)
            }
        } catch {
            let remaining = targets.dropFirst(completed.count).map(\.url)
            let wasCancelled = error is CancellationError
            throw PermanentDeletionFailure(
                completed: completed, remaining: Array(remaining),
                cause: wasCancelled ? L10n.string("transfers.cancelled") : error.localizedDescription,
                wasCancelled: wasCancelled)
        }
    }
}
