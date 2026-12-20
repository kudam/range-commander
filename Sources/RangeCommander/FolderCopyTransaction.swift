import Darwin
import Foundation

// Descriptors outlive asynchronous conflict dialogs and become the undo anchors.
// All publication and restoration uses descriptor-relative names, never a path
// resolved a second time after validation.
final class FolderCopyAnchor: @unchecked Sendable {
    let descriptor: Int32
    let url: URL
    let removeEmptyDirectory: Bool
    init(_ descriptor: Int32, url: URL, removeEmptyDirectory: Bool = false) {
        self.descriptor = descriptor; self.url = url; self.removeEmptyDirectory = removeEmptyDirectory
    }
    deinit {
        close(descriptor)
        // Remove only our empty native recovery directory. Leftover recovery data
        // after a failed rollback is deliberately preserved for manual recovery.
        if removeEmptyDirectory { _ = url.path.withCString { rmdir($0) } }
    }
}

struct FolderMirrorJournal: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable { case active, committed, rolledBack, abandoned }
    enum OperationKind: String, Codable, Sendable { case stageDirectory, stageFile, publishDirectory, publishFile, quarantine }
    enum OperationPhase: String, Codable, Sendable { case intent, prepared, published, cleanupStarted, reversed }
    struct Operation: Codable, Equatable, Sendable {
        let id: UUID
        let kind: OperationKind
        var phase: OperationPhase
        let fromRelativePath: String
        let toRelativePath: String
        let fromIsStaging: Bool
        let toIsStaging: Bool
        var expectedFingerprint: FolderComparisonFingerprint?
        var fromParentChain: [FolderCopyDirectoryIdentity]
        var toParentChain: [FolderCopyDirectoryIdentity]
    }
    let version: Int
    let id: UUID
    let sourceRoot: URL
    let destinationRoot: URL
    let stagingRoot: URL
    let stagingIdentity: FolderCopyDirectoryIdentity
    let destinationIdentity: FolderCopyDirectoryIdentity
    var phase: Phase
    var operations: [Operation]
}

/// Where a finished mirror keeps the items it removed or replaced, and the folder's identity.
struct FolderMirrorQuarantine: Equatable, Sendable {
    let journalID: UUID
    let url: URL
    let identity: FolderCopyDirectoryIdentity
}

struct FolderMirrorJournalStore {
    /// The name of a mirror's quarantine folder, followed by its journal's UUID.
    static let stagingPrefix = ".range-commander-mirror-"
    private let directory: URL
    private let encoder = JSONEncoder()
    private let decoder = JSONDecoder()

    init(directory: URL? = nil) throws {
        if let directory {
            self.directory = directory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard chmod(directory.path, 0o700) == 0 else { throw FolderCopyError.destinationChanged(directory) }
            return
        }
#if DEBUG
        if let override = ProcessInfo.processInfo.environment["RC_FOLDER_MIRROR_JOURNAL_DIRECTORY"], !override.isEmpty {
            let directory = URL(fileURLWithPath: override, isDirectory: true)
            self.directory = directory
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            guard chmod(directory.path, 0o700) == 0 else { throw FolderCopyError.destinationChanged(directory) }
            return
        }
#endif
        let support = try FileManager.default.url(for: .applicationSupportDirectory, in: .userDomainMask,
                                                   appropriateFor: nil, create: true)
        let bundle = Bundle.main.bundleIdentifier ?? "com.rangecommander.app"
        self.directory = support.appendingPathComponent(bundle, isDirectory: true)
            .appendingPathComponent("FolderMirrorTransactions", isDirectory: true)
        try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
        guard chmod(self.directory.path, 0o700) == 0 else { throw FolderCopyError.destinationChanged(self.directory) }
    }

    func create(_ journal: FolderMirrorJournal) throws { try write(journal) }
    func update(_ journal: FolderMirrorJournal) throws { try write(journal) }

    func load(_ id: UUID) throws -> FolderMirrorJournal {
        try decoder.decode(FolderMirrorJournal.self, from: Data(contentsOf: url(for: id)))
    }

    func active() throws -> [FolderMirrorJournal] {
        let urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
            .filter { $0.pathExtension == "json" }
        return try urls.compactMap { url in
            let journal = try decoder.decode(FolderMirrorJournal.self, from: Data(contentsOf: url))
            return journal.phase == .active ? journal : nil
        }
    }

    func abandon(_ journal: FolderMirrorJournal) throws {
        var updated = journal
        updated.phase = .abandoned
        try update(updated)
    }

    enum PathProbe: Equatable, Sendable { case exists(device: UInt64), missing, uncertain }

    static let livePathProbe: @Sendable (String) -> PathProbe = { path in
        var info = stat()
        if lstat(path, &info) == 0 { return .exists(device: UInt64(truncatingIfNeeded: info.st_dev)) }
        return errno == ENOENT ? .missing : .uncertain
    }

    /// ENOENT alone does not prove a root is gone: on a detached volume the path
    /// is merely absent. A root counts as gone only when its nearest existing
    /// ancestor still lies on the device recorded in the journal.
    private static func isGone(_ root: URL, device: UInt64, probe: (String) -> PathProbe) -> Bool {
        guard probe(root.path) == .missing else { return false }
        var ancestor = root.deletingLastPathComponent()
        while true {
            switch probe(ancestor.path) {
            case .exists(let found): return found == device
            case .uncertain: return false
            case .missing:
                let parent = ancestor.deletingLastPathComponent()
                guard parent.path != ancestor.path else { return false }
                ancestor = parent
            }
        }
    }

    /// Probes the journal roots; call it off the main actor (see `scanRecoverable`).
    func recoverable(probe: (String) -> PathProbe = FolderMirrorJournalStore.livePathProbe) throws -> [FolderMirrorJournal] {
        try active().filter { journal in
            if Self.isGone(journal.destinationRoot, device: journal.destinationIdentity.device, probe: probe)
                && Self.isGone(journal.stagingRoot, device: journal.stagingIdentity.device, probe: probe) {
                try abandon(journal)
                return false
            }
            return true
        }
    }

    /// Root probes may stall on an unresponsive volume, so they run on a bounded
    /// worker. When it does not answer in time every active record stays offered.
    static func scanRecoverable(
        directory: URL? = nil,
        work: BoundedFileSystemWork = .mirrorRecovery,
        timeout: TimeInterval = 2,
        probe: @escaping @Sendable (String) -> PathProbe = FolderMirrorJournalStore.livePathProbe
    ) async throws -> [FolderMirrorJournal] {
        do {
            return try await work.run(timeout: timeout) {
                let store = try FolderMirrorJournalStore(directory: directory)
                let recoverable = try store.recoverable(probe: probe)
                store.prune(probe: probe)
                return recoverable
            }
        } catch FileSystemWorkError.unavailable {
            return try FolderMirrorJournalStore(directory: directory).active()
        }
    }

    /// True when `name` and `identity` are those of a finished mirror's quarantine.
    func isCommittedQuarantine(name: String, identity: FolderCopyDirectoryIdentity) -> Bool {
        guard name.hasPrefix(Self.stagingPrefix),
              let id = UUID(uuidString: String(name.dropFirst(Self.stagingPrefix.count))),
              let journal = try? load(id) else { return false }
        return journal.phase == .committed && journal.stagingRoot.lastPathComponent == name
            && journal.stagingIdentity == identity
    }

    /// Deletes records that nothing needs any more: rolled back ones, and finished or
    /// abandoned ones whose quarantine is gone. An unfinished record always stays, and so
    /// does one that cannot be read. Only record files are removed, never user data.
    /// Probes the folders; call it off the main actor (see `scanRecoverable`).
    func prune(probe: (String) -> PathProbe = FolderMirrorJournalStore.livePathProbe) {
        guard let urls = try? FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil) else { return }
        for url in urls where url.pathExtension == "json" {
            guard let journal = try? decoder.decode(FolderMirrorJournal.self, from: Data(contentsOf: url)),
                  url.lastPathComponent == self.url(for: journal.id).lastPathComponent else { continue }
            let isObsolete: Bool
            switch journal.phase {
            case .active: isObsolete = false
            case .rolledBack: isObsolete = true
            case .committed, .abandoned:
                isObsolete = Self.isGone(journal.stagingRoot, device: journal.stagingIdentity.device, probe: probe)
            }
            if isObsolete { _ = url.path.withCString { Darwin.unlink($0) } }
        }
    }

    private func url(for id: UUID) -> URL { directory.appendingPathComponent(id.uuidString).appendingPathExtension("json") }

    private func write(_ journal: FolderMirrorJournal) throws {
        let target = url(for: journal.id)
        let temporary = directory.appendingPathComponent(".\(journal.id.uuidString)-\(UUID().uuidString).tmp")
        let data = try encoder.encode(journal)
        let descriptor = temporary.path.withCString { open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600) }
        guard descriptor >= 0 else { throw FolderCopyError.copyFailed(target, errno) }
        var closeNeeded = true
        var cleanupTemporary = true
        defer {
            if closeNeeded { close(descriptor) }
            if cleanupTemporary {
                _ = temporary.path.withCString { Darwin.unlink($0) }
            }
        }
        try data.withUnsafeBytes { bytes in
            guard let base = bytes.baseAddress else { return }
            var offset = 0
            while offset < bytes.count {
                let count = Darwin.write(descriptor, base.advanced(by: offset), bytes.count - offset)
                if count < 0 && errno == EINTR { continue }
                guard count > 0 else { throw FolderCopyError.copyFailed(target, count < 0 ? errno : EIO) }
                offset += count
            }
        }
        guard fsync(descriptor) == 0 else { throw FolderCopyError.copyFailed(target, errno) }
        guard close(descriptor) == 0 else { closeNeeded = false; throw FolderCopyError.copyFailed(target, errno) }
        closeNeeded = false
        guard temporary.path.withCString({ a in target.path.withCString { b in Darwin.rename(a, b) } }) == 0 else {
            throw FolderCopyError.copyFailed(target, errno)
        }
        cleanupTemporary = false
        let directoryFD = directory.path.withCString { open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) }
        guard directoryFD >= 0 else { throw FolderCopyError.destinationChanged(directory) }
        defer { close(directoryFD) }
        guard fsync(directoryFD) == 0 else { throw FolderCopyError.destinationChanged(directory) }
    }
}

struct FolderMirrorSimulatedCrash: Error, Equatable {
    let point: String
}

struct FolderCopyReceipt: Sendable {
    private struct Item: Sendable {
        let anchor: FolderCopyAnchor
        let destination: URL
        let name: String
        let copied: FolderComparisonFingerprint
        let backupAnchor: FolderCopyAnchor?
        let backupName: String?
        let original: FolderComparisonFingerprint?
        var trashURL: URL? = nil
    }
    private struct CreatedDirectory: Sendable {
        let anchor: FolderCopyAnchor
        let parent: FolderCopyAnchor
        let name: String
        let url: URL
        let identity: FolderCopyDirectoryIdentity
    }
    private var items: [Item] = []
    private var createdDirectories: [CreatedDirectory] = []
    private var mirrorJournal: FolderMirrorJournal?
    private var mirrorJournalStore: FolderMirrorJournalStore?
    var count: Int { mirrorJournal?.operations.filter { $0.phase == .published }.count ?? (items.count + createdDirectories.count) }
    var affectedURLs: [URL] {
        if let mirrorJournal { return [mirrorJournal.destinationRoot] }
        return items.map(\.destination) + createdDirectories.map(\.url)
    }
    var trashedOriginalURLs: [URL] { items.compactMap(\.trashURL) }
    var mirrorQuarantine: FolderMirrorQuarantine? {
        mirrorJournal.map { FolderMirrorQuarantine(journalID: $0.id, url: $0.stagingRoot, identity: $0.stagingIdentity) }
    }

    // Rename changes ctime. Identity, type, size and mtime still identify the
    // original/copy across exchange and Trash, while detecting ordinary edits.
    private static func sameFile(_ a: FolderComparisonFingerprint, _ b: FolderComparisonFingerprint) -> Bool {
        a.device == b.device && a.inode == b.inode && a.mode == b.mode && a.size == b.size &&
            a.modificationSeconds == b.modificationSeconds && a.modificationNanoseconds == b.modificationNanoseconds
    }

    private static func fingerprint(_ anchor: FolderCopyAnchor, _ name: String) throws -> FolderComparisonFingerprint {
        let item = URL(exactPath: anchor.url.path + "/" + name)
        let changed = FolderCopyError.destinationChanged(item)
        var info = stat()
        let code = name.withCString { fstatat(anchor.descriptor, $0, &info, AT_SYMLINK_NOFOLLOW) == 0 ? 0 : errno }
        guard code == 0 else { throw FileManagerError.failedCheck(code, at: item, changed) }
        guard (info.st_mode & S_IFMT) == S_IFREG else { throw changed }
        return FolderCopyService.fingerprint(info)
    }

    /// Errors name `item`, because `source` and `target` can be hidden names.
    private static func rename(_ from: FolderCopyAnchor, _ source: String, _ to: FolderCopyAnchor, _ target: String,
                               _ flags: UInt32, for item: URL) throws {
        let code = source.withCString { a in
            target.withCString { b in renameatx_np(from.descriptor, a, to.descriptor, b, flags) == 0 ? 0 : errno }
        }
        guard code == 0 else { throw FileManagerError.moveFailed(item, code) }
    }

    private static func remove(_ anchor: FolderCopyAnchor, _ name: String, expected: FolderComparisonFingerprint) throws {
        guard sameFile(try fingerprint(anchor, name), expected),
              name.withCString({ unlinkat(anchor.descriptor, $0, 0) }) == 0 else {
            throw FolderCopyError.rollbackFailed(URL(fileURLWithPath: name))
        }
    }

    private func validate(_ item: Item) throws {
        try Self.validateLocation(item.anchor)
        guard Self.sameFile(try Self.fingerprint(item.anchor, item.name), item.copied) else {
            throw FolderCopyError.destinationChanged(item.destination)
        }
        if let backup = item.backupAnchor, let name = item.backupName, let original = item.original {
            try Self.validateLocation(backup)
            let current = try item.trashURL.map { try Self.pathFingerprint($0) } ?? Self.fingerprint(backup, name)
            guard Self.sameFile(current, original) else { throw FolderCopyError.destinationChanged(item.destination) }
        }
    }

    private func restore(_ item: Item) throws {
        try validate(item)
        if let backup = item.backupAnchor, let name = item.backupName, let original = item.original {
            if let trashURL = item.trashURL {
                // Foundation's native Trash service handles TCC permissions. The
                // sole destination is an app-owned private recovery directory;
                // publication into the compared tree remains descriptor-relative.
                try FileManager.default.moveItem(at: trashURL, to: backup.url.appendingPathComponent(name))
                guard Self.sameFile(try Self.fingerprint(backup, name), original) else {
                    throw FolderCopyError.rollbackFailed(item.destination)
                }
            }
            try Self.rename(backup, name, item.anchor, item.name, UInt32(RENAME_SWAP), for: item.destination)
            // A late edit is preserved by swapping back rather than deleting it.
            guard Self.sameFile(try Self.fingerprint(backup, name), item.copied),
                  Self.sameFile(try Self.fingerprint(item.anchor, item.name), original) else {
                try? Self.rename(backup, name, item.anchor, item.name, UInt32(RENAME_SWAP), for: item.destination)
                throw FolderCopyError.rollbackFailed(item.destination)
            }
            try Self.remove(backup, name, expected: item.copied)
        } else { try Self.remove(item.anchor, item.name, expected: item.copied) }
    }

    private func removeCreatedDirectory(_ item: CreatedDirectory) throws {
        try Self.validateLocation(item.parent)
        var info = stat()
        guard item.name.withCString({ fstatat(item.parent.descriptor, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0,
              (info.st_mode & S_IFMT) == S_IFDIR,
              FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(info)) == item.identity,
              item.name.withCString({ unlinkat(item.parent.descriptor, $0, AT_REMOVEDIR) }) == 0 else {
            throw FolderCopyError.rollbackFailed(item.url)
        }
    }

    private static func validateCreatedDirectory(_ item: CreatedDirectory) throws {
        try validateLocation(item.parent)
        let changed = FolderCopyError.destinationChanged(item.url)
        var pathInfo = stat(), descriptorInfo = stat()
        let code = item.name.withCString {
            fstatat(item.parent.descriptor, $0, &pathInfo, AT_SYMLINK_NOFOLLOW) == 0 ? 0 : errno
        }
        guard code == 0 else { throw FileManagerError.failedCheck(code, at: item.url, changed) }
        guard (pathInfo.st_mode & S_IFMT) == S_IFDIR else { throw changed }
        guard fstat(item.anchor.descriptor, &descriptorInfo) == 0 else {
            throw FileManagerError.checkFailed(item.url, errno)
        }
        guard (descriptorInfo.st_mode & S_IFMT) == S_IFDIR,
              FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(pathInfo)) == item.identity,
              FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(descriptorInfo)) == item.identity,
              pathInfo.st_dev == descriptorInfo.st_dev,
              pathInfo.st_ino == descriptorInfo.st_ino else { throw changed }
    }

    /// Throws before any change when a finished mirror's quarantine is no longer in its
    /// place, for example after it was moved to the Trash, or its record was pruned.
    func requireMirrorUndoAvailable() throws {
        guard let journal = mirrorJournal else { return }
        let unavailable = FolderCopyError.mirrorUndoUnavailable(journal.stagingRoot)
        let store = try mirrorJournalStore ?? FolderMirrorJournalStore()
        let stored: FolderMirrorJournal
        do { stored = try store.load(journal.id) } catch CocoaError.fileReadNoSuchFile { throw unavailable }
        guard stored.phase == .committed else { return }
        var info = stat()
        guard lstat(journal.stagingRoot.path, &info) == 0,
              FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(info)) == journal.stagingIdentity else {
            throw unavailable
        }
    }

    func undo() throws {
        if let mirrorJournal {
            try Self.rollbackMirror(mirrorJournal, store: mirrorJournalStore)
            return
        }
        // Reject the whole undo before touching any row if a user edited a copy.
        for item in items { try validate(item) }
        for item in items.reversed() { try restore(item) }
        for directory in createdDirectories.reversed() { try removeCreatedDirectory(directory) }
    }

    static func execute(_ plan: FolderCopyPlan, progress: @escaping @Sendable (FileOperationProgress) -> Void,
                        resolveConflict: CopyConflictResolver?,
                        mirrorFault: (@Sendable (String) throws -> Void)? = nil,
                        mirrorJournalStore: FolderMirrorJournalStore? = nil,
                        calls: FileOperationCalls = FileOperationCalls()) async throws -> FolderCopyReceipt {
        if plan.isMirror {
            let store = try mirrorJournalStore ?? calls.mirrorJournalDirectory.map { try FolderMirrorJournalStore(directory: $0) }
            return try await executeMirror(plan, progress: progress, fault: mirrorFault, store: store)
        }
        guard !plan.files.isEmpty || !plan.directories.isEmpty else { throw FolderCopyError.noCopyableFiles }
        let comparison = try await FolderComparisonService().compare(plan.comparisonSnapshot)
        guard comparison.leftTree == plan.leftTreeSnapshot, comparison.rightTree == plan.rightTreeSnapshot else {
            throw FolderCopyError.planChanged(plan.destinationRoot)
        }
        var rebuilt: FolderCopyPlan
        if plan.isMirror {
            rebuilt = try FolderCopyService().makeMirrorPlan(from: comparison, direction: plan.direction)
        } else if plan.isUpdate {
            rebuilt = try FolderCopyService().makeUpdatePlan(from: comparison, direction: plan.direction)
        } else if let selections = plan.selectionDirections {
            rebuilt = try FolderCopyService().makePlan(from: comparison, selections: selections)
        } else {
            rebuilt = try FolderCopyService().makePlan(from: comparison, direction: plan.direction)
            if let path = plan.selectedRelativePath { rebuilt = try rebuilt.selecting(relativePath: path) }
        }
        guard rebuilt == plan else { throw FolderCopyError.planChanged(plan.destinationRoot) }
        try FolderCopyService().validate(plan)

        // Decide all conflicts before any write. Revalidation after the dialogs
        // makes the user's authorization apply to precisely the previewed items.
        var choices: [CopyConflictChoice] = []
        var remaining: CopyConflictChoice?
        for file in plan.files {
            try Task.checkCancellation()
            if file.destinationFingerprint == nil { choices.append(.keepBoth); continue }
            guard let resolveConflict else { throw FolderCopyError.destinationCollision(file.destinationURL) }
            let decision: CopyConflictDecision
            if let remaining { decision = CopyConflictDecision(choice: remaining) }
            else { decision = await resolveConflict(file.sourceURL, file.destinationURL) }
            try Task.checkCancellation()
            if decision.choice == .cancel { throw CancellationError() }
            if decision.applyToRemaining { remaining = decision.choice }
            choices.append(decision.choice)
        }
        let refreshed = try await FolderComparisonService().compare(plan.comparisonSnapshot)
        guard refreshed.leftTree == plan.leftTreeSnapshot, refreshed.rightTree == plan.rightTreeSnapshot else {
            throw FolderCopyError.planChanged(plan.destinationRoot)
        }
        try FolderCopyService().validate(plan)
        var receipt = FolderCopyReceipt()
        var createdDirectoriesByPath: [String: CreatedDirectory] = [:]
        do {
            for directory in plan.directories {
                try Task.checkCancellation()
                let sourceParent = try openChain(root: plan.sourceRoot, identity: plan.sourceRootIdentity,
                                                 parents: directory.sourceParents, isSource: true)
                let name = directory.sourceURL.lastPathComponent
                let sourceFD = name.withCString { openat(sourceParent.descriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) }
                guard sourceFD >= 0 else { throw sourceFailed(directory.sourceURL, errno) }
                defer { close(sourceFD) }
                var sourceInfo = stat()
                guard fstat(sourceFD, &sourceInfo) == 0 else {
                    throw FileManagerError.readFailed(directory.sourceURL, errno)
                }
                guard FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(sourceInfo))
                        == FolderCopyDirectoryIdentity(fingerprint: directory.sourceFingerprint) else {
                    throw FolderCopyError.sourceChanged(directory.sourceURL)
                }

                let destinationParent: FolderCopyAnchor
                if directory.destinationParentRelativePath.isEmpty {
                    destinationParent = try openChain(root: plan.destinationRoot, identity: plan.destinationRootIdentity, parents: [])
                } else if let created = createdDirectoriesByPath[directory.destinationParentRelativePath] {
                    try Self.validateCreatedDirectory(created)
                    destinationParent = created.anchor
                } else {
                    destinationParent = try openChain(root: plan.destinationRoot, identity: plan.destinationRootIdentity,
                        parents: directory.destinationParents)
                }
                try Self.validateLocation(destinationParent)
                let destinationName = directory.destinationURL.lastPathComponent
                // Update is a content operation. The destination owner must be
                // able to create children and later undo the copied tree even
                // when the source directory is read-only.
                let permissions = mode_t(sourceInfo.st_mode & 0o777) | 0o700
                guard destinationName.withCString({ mkdirat(destinationParent.descriptor, $0, permissions) }) == 0 else {
                    let code = errno
                    throw code == EEXIST ? FolderCopyError.destinationCollision(directory.destinationURL)
                        : FileManagerError.writeFailed(directory.destinationURL, code)
                }
                let descriptor = destinationName.withCString {
                    openat(destinationParent.descriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW)
                }
                guard descriptor >= 0 else {
                    let code = errno
                    guard destinationName.withCString({ unlinkat(destinationParent.descriptor, $0, AT_REMOVEDIR) }) == 0 else {
                        throw FolderCopyError.rollbackFailed(directory.destinationURL)
                    }
                    throw FileManagerError.failedCheck(code, at: directory.destinationURL,
                                                       FolderCopyError.destinationChanged(directory.destinationURL))
                }
                let anchor = FolderCopyAnchor(descriptor, url: directory.destinationURL)
                var createdInfo = stat()
                guard fstat(descriptor, &createdInfo) == 0 else {
                    let code = errno
                    guard destinationName.withCString({ unlinkat(destinationParent.descriptor, $0, AT_REMOVEDIR) }) == 0 else {
                        throw FolderCopyError.rollbackFailed(directory.destinationURL)
                    }
                    throw FileManagerError.checkFailed(directory.destinationURL, code)
                }
                let createdIdentity = FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(createdInfo))
                let created = CreatedDirectory(anchor: anchor, parent: destinationParent, name: destinationName,
                    url: directory.destinationURL, identity: createdIdentity)
                createdDirectoriesByPath[directory.relativePath] = created
                receipt.createdDirectories.append(created)
                progress(.init(kind: .copy, completed: receipt.createdDirectories.count, total: plan.operationCount,
                    completedBytes: 0, totalBytes: plan.totalBytes))
            }
            for (index, file) in plan.files.enumerated() {
                try Task.checkCancellation()
                let choice = choices[index]
                if choice == .skip {
                    progress(.init(kind: .copy, completed: index + 1, total: plan.files.count)); continue
                }
                let reverse = (file.direction ?? plan.direction) != plan.direction
                let source = try openChain(root: reverse ? plan.destinationRoot : plan.sourceRoot,
                    identity: reverse ? plan.destinationRootIdentity : plan.sourceRootIdentity,
                    parents: file.sourceParents, isSource: true)
                let parentPath = (file.relativePath as NSString).deletingLastPathComponent
                let destination: FolderCopyAnchor
                let createdDestination: CreatedDirectory?
                if parentPath != ".", let created = createdDirectoriesByPath[parentPath] {
                    try Self.validateCreatedDirectory(created)
                    destination = created.anchor
                    createdDestination = created
                } else {
                    destination = try openChain(root: reverse ? plan.sourceRoot : plan.destinationRoot,
                        identity: reverse ? plan.sourceRootIdentity : plan.destinationRootIdentity, parents: file.destinationParents)
                    createdDestination = nil
                }
                let leaf = file.sourceURL.lastPathComponent
                let sourceFD = leaf.withCString { openat(source.descriptor, $0, O_RDONLY | O_NOFOLLOW) }
                guard sourceFD >= 0 else { throw sourceFailed(file.sourceURL, errno) }
                defer { close(sourceFD) }
                var sourceInfo = stat()
                guard fstat(sourceFD, &sourceInfo) == 0 else { throw FileManagerError.readFailed(file.sourceURL, errno) }
                guard FolderCopyService.fingerprint(sourceInfo) == file.sourceFingerprint,
                      (sourceInfo.st_mode & S_IFMT) == S_IFREG else { throw FolderCopyError.sourceChanged(file.sourceURL) }
                if let expected = file.destinationFingerprint {
                    guard try fingerprint(destination, leaf) == expected else { throw FolderCopyError.destinationChanged(file.destinationURL) }
                } else {
                    var info = stat()
                    let code = leaf.withCString {
                        fstatat(destination.descriptor, $0, &info, AT_SYMLINK_NOFOLLOW) == 0 ? 0 : errno
                    }
                    guard code == ENOENT else {
                        let collision = FolderCopyError.destinationCollision(file.destinationURL)
                        throw code == 0 ? collision : FileManagerError.failedCheck(code, at: file.destinationURL, collision)
                    }
                }
                // Foundation supplies a private same-volume recovery directory.
                // Native Trash remains the permission-aware boundary; raw access
                // to ~/.Trash requires Full Disk Access on modern macOS.
                var trash: FolderCopyAnchor?
                if choice == .replace {
                    let url = try FileManager.default.url(for: .itemReplacementDirectory, in: .userDomainMask, appropriateFor: file.destinationURL, create: true)
                    guard let canonicalRecovery = FolderCopyService.canonicalRoot(url) else { throw FolderCopyError.destinationChanged(url) }
                    trash = try openChain(root: canonicalRecovery, identity: nil, parents: [], removeEmptyDirectory: true)
                    guard fchmod(trash!.descriptor, 0o700) == 0 else {
                        throw FileManagerError.writeFailed(file.destinationURL, errno)
                    }
                    var trashInfo = stat(), destinationInfo = stat()
                    guard fstat(trash!.descriptor, &trashInfo) == 0, fstat(destination.descriptor, &destinationInfo) == 0 else {
                        throw FileManagerError.checkFailed(file.destinationURL, errno)
                    }
                    guard trashInfo.st_dev == destinationInfo.st_dev else { throw FolderCopyError.destinationChanged(file.destinationURL) }
                }
                let temporary = ".range-commander-copy-\(UUID().uuidString)"
                let output = temporary.withCString { openat(destination.descriptor, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600) }
                guard output >= 0 else { throw FileManagerError.writeFailed(file.destinationURL, errno) }
                defer { close(output) }
                var staged = stat()
                guard fstat(output, &staged) == 0 else { throw FileManagerError.checkFailed(file.destinationURL, errno) }
                var stagedFingerprint = FolderCopyService.fingerprint(staged)
                var hasTemporary = true
                defer { if hasTemporary { try? remove(destination, temporary, expected: stagedFingerprint) } }
                let byteOffset = plan.files.prefix(index).reduce(Int64(0)) { $0 + $1.size }
                do {
                    try FileOperationEngine.copyContents(
                        from: sourceFD, to: output,
                        sparse: SparseCopy(size: file.size) { FileManagerError.readFailed(file.sourceURL, $0) },
                        failure: { FileManagerError.copying(file.sourceURL, to: file.destinationURL, $0) }
                    ) { copied in
                        progress(.init(kind: .copy, completed: plan.directories.count + index, total: plan.operationCount,
                            completedBytes: byteOffset + copied, totalBytes: plan.totalBytes))
                    }
                } catch {
                    _ = fstat(output, &staged); stagedFingerprint = FolderCopyService.fingerprint(staged)
                    throw error
                }
                guard fstat(output, &staged) == 0 else { throw FileManagerError.checkFailed(file.destinationURL, errno) }
                stagedFingerprint = FolderCopyService.fingerprint(staged)
                var afterSource = stat()
                guard fstat(sourceFD, &afterSource) == 0 else { throw FileManagerError.readFailed(file.sourceURL, errno) }
                guard FolderCopyService.fingerprint(afterSource) == file.sourceFingerprint else {
                    throw FolderCopyError.sourceChanged(file.sourceURL)
                }
                try Task.checkCancellation()
                if let createdDestination {
                    try Self.validateCreatedDirectory(createdDestination)
                } else {
                    try Self.validateLocation(destination)
                }
                if choice == .replace, let original = file.destinationFingerprint, let trash {
                    guard try fingerprint(destination, leaf) == original else { throw FolderCopyError.destinationChanged(file.destinationURL) }
                    try rename(destination, temporary, destination, leaf, UInt32(RENAME_SWAP), for: file.destinationURL)
                    hasTemporary = false // now contains the original; never delete blindly
                    guard sameFile(try fingerprint(destination, temporary), original) else {
                        try rename(destination, temporary, destination, leaf, UInt32(RENAME_SWAP), for: file.destinationURL)
                        hasTemporary = true
                        throw FolderCopyError.destinationChanged(file.destinationURL)
                    }
                    // Record recovery before moving the original; failure is rollbackable.
                    let pending = Item(anchor: destination, destination: file.destinationURL, name: leaf, copied: stagedFingerprint,
                        backupAnchor: destination, backupName: temporary, original: original)
                    receipt.items.append(pending)
                    let trashName = "\(file.destinationURL.lastPathComponent)-\(UUID().uuidString)"
                    try rename(destination, temporary, trash, trashName, UInt32(RENAME_EXCL), for: file.destinationURL)
                    receipt.items[receipt.items.count - 1] = Item(anchor: destination, destination: file.destinationURL,
                        name: leaf, copied: stagedFingerprint, backupAnchor: trash, backupName: trashName, original: original)
                } else {
                    var name = leaf
                    if file.destinationFingerprint != nil {
                        let ext = file.destinationURL.pathExtension
                        let stem = ext.isEmpty ? leaf : file.destinationURL.deletingPathExtension().lastPathComponent
                        var number = 2
                        while true {
                            name = "\(stem) (\(number))" + (ext.isEmpty ? "" : ".\(ext)")
                            do {
                                try rename(destination, temporary, destination, name, UInt32(RENAME_EXCL), for: file.destinationURL)
                                break
                            } catch FileManagerError.moveFailed(_, EEXIST) { number += 1 }
                        }
                    } else {
                        do {
                            try rename(destination, temporary, destination, name, UInt32(RENAME_EXCL), for: file.destinationURL)
                        } catch FileManagerError.moveFailed(_, EEXIST) {
                            throw FolderCopyError.destinationCollision(file.destinationURL)
                        }
                    }
                    hasTemporary = false
                    receipt.items.append(Item(anchor: destination, destination: file.destinationURL.deletingLastPathComponent().appendingPathComponent(name),
                        name: name, copied: stagedFingerprint, backupAnchor: nil, backupName: nil, original: nil))
                }
                progress(.init(kind: .copy, completed: plan.directories.count + index + 1, total: plan.operationCount,
                    completedBytes: plan.files.prefix(index + 1).reduce(Int64(0)) { $0 + $1.size },
                    totalBytes: plan.totalBytes))
            }
            try Task.checkCancellation()
            for index in receipt.items.indices {
                let item = receipt.items[index]
                guard let backup = item.backupAnchor, let name = item.backupName, let original = item.original else { continue }
                try receipt.validate(item)
                guard let trashed = try calls.trash(backup.url.appendingPathComponent(name)) else {
                    throw FolderCopyError.rollbackFailed(item.destination)
                }
                receipt.items[index].trashURL = trashed
                guard sameFile(try pathFingerprint(trashed), original) else { throw FolderCopyError.rollbackFailed(item.destination) }
                try Task.checkCancellation()
            }
            return receipt
        } catch {
            var failed: URL?
            for item in receipt.items.reversed() {
                do { try receipt.restore(item) } catch {
                    failed = failed ?? item.trashURL ?? item.backupName.flatMap { item.backupAnchor?.url.appendingPathComponent($0) } ?? item.destination
                }
            }
            for directory in receipt.createdDirectories.reversed() {
                do { try receipt.removeCreatedDirectory(directory) } catch {
                    failed = failed ?? directory.url
                }
            }
            if let failed { throw FolderCopyError.rollbackFailed(failed) }
            throw error
        }
    }

    private static func executeMirror(_ plan: FolderCopyPlan,
                                      progress: @escaping @Sendable (FileOperationProgress) -> Void,
                                      fault: (@Sendable (String) throws -> Void)? = nil,
                                      store injectedStore: FolderMirrorJournalStore? = nil) async throws -> FolderCopyReceipt {
        let comparisonService = FolderComparisonService()
        let store = try injectedStore ?? FolderMirrorJournalStore()
        let initial = try await comparisonService.compare(plan.comparisonSnapshot)
        guard initial.leftTree == plan.leftTreeSnapshot, initial.rightTree == plan.rightTreeSnapshot,
              try FolderCopyService().makeMirrorPlan(from: initial, direction: plan.direction, journals: store) == plan else {
            throw FolderCopyError.planChanged(plan.destinationRoot)
        }
        try FolderCopyService().validate(plan)
        let journalID = UUID()
        let stagingName = FolderMirrorJournalStore.stagingPrefix + journalID.uuidString
        let destination = try openChain(root: plan.destinationRoot, identity: plan.destinationRootIdentity, parents: [])
        let stagingParentURL = FileDropPlanner.physicalSystemAliasURL(plan.destinationRoot.deletingLastPathComponent())
        let stagingParentSearch = try openChain(root: stagingParentURL, identity: nil, parents: [])
        let stagingParent = try mutationDirectoryAnchor(stagingParentSearch)
        var destinationInfo = stat(), stagingParentInfo = stat()
        guard fstat(destination.descriptor, &destinationInfo) == 0,
              fstat(stagingParent.descriptor, &stagingParentInfo) == 0,
              destinationInfo.st_dev == stagingParentInfo.st_dev else {
            // The plan already refused this; the volume may have changed since.
            throw FolderCopyError.mirrorUnsupported(.volumeRoot, plan.destinationRoot)
        }
        guard stagingName.withCString({ mkdirat(stagingParent.descriptor, $0, 0o700) }) == 0 else {
            throw FolderCopyError.copyFailed(plan.sourceRoot, errno)
        }
        var hasJournal = false
        defer {
            // Recovery cannot find this empty folder without a journal.
            if !hasJournal, (try? store.load(journalID)) == nil {
                _ = stagingName.withCString { unlinkat(stagingParent.descriptor, $0, AT_REMOVEDIR) }
            }
        }
        try fault?("stagingRootCreatedBeforeJournal")
        guard fsync(stagingParent.descriptor) == 0 else {
            throw FolderCopyError.destinationChanged(stagingParentURL.appendingPathComponent(stagingName))
        }
        let stagingURL = stagingParentURL.appendingPathComponent(stagingName, isDirectory: true)
        let stagingFD = stagingName.withCString { openat(stagingParent.descriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) }
        guard stagingFD >= 0 else { throw FolderCopyError.destinationChanged(stagingURL) }
        let staging = FolderCopyAnchor(stagingFD, url: stagingURL)
        var stagingInfo = stat()
        guard fstat(stagingFD, &stagingInfo) == 0 else { throw FolderCopyError.destinationChanged(stagingURL) }
        let stagingIdentity = FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(stagingInfo))
        var journal = FolderMirrorJournal(version: 1, id: journalID, sourceRoot: plan.sourceRoot,
            destinationRoot: plan.destinationRoot, stagingRoot: stagingURL,
            stagingIdentity: stagingIdentity, destinationIdentity: plan.destinationRootIdentity,
            phase: .active, operations: [])
        try store.create(journal)
        hasJournal = true

        let sourceTree = plan.direction == .leftToRight ? plan.leftTreeSnapshot : plan.rightTreeSnapshot
        let destinationTree = plan.direction == .leftToRight ? plan.rightTreeSnapshot : plan.leftTreeSnapshot
        var createdDirectories: [String: FolderCopyDirectoryIdentity] = [:]
        var sequence = 0

        func parentChain(for relativeDirectory: String, inStaging: Bool) throws -> [FolderCopyDirectoryIdentity] {
            if inStaging { return [] }
            if relativeDirectory.isEmpty { return [] }
            var result: [FolderCopyDirectoryIdentity] = []
            var current = ""
            for component in relativeDirectory.split(separator: "/").map(String.init) {
                current = current.isEmpty ? component : current + "/" + component
                if let created = createdDirectories[current] { result.append(created); continue }
                guard let entry = destinationTree.entries[current], entry.type == .directory else {
                    throw FolderCopyError.destinationChanged(plan.destinationRoot.appending(path: current))
                }
                result.append(FolderCopyDirectoryIdentity(fingerprint: entry.fingerprint))
            }
            return result
        }

        func addIntent(kind: FolderMirrorJournal.OperationKind, from: String, to: String,
                       fromStage: Bool, toStage: Bool, fingerprint: FolderComparisonFingerprint? = nil,
                       fromChain: [FolderCopyDirectoryIdentity] = [], toChain: [FolderCopyDirectoryIdentity] = []) throws -> Int {
            let index = journal.operations.count
            journal.operations.append(.init(id: UUID(), kind: kind, phase: fingerprint == nil ? .intent : .prepared,
                fromRelativePath: from, toRelativePath: to, fromIsStaging: fromStage, toIsStaging: toStage,
                expectedFingerprint: fingerprint, fromParentChain: fromChain, toParentChain: toChain))
            try store.update(journal)
            return index
        }

        func setPhase(_ index: Int, _ phase: FolderMirrorJournal.OperationPhase,
                      fingerprint: FolderComparisonFingerprint? = nil,
                      fromChain: [FolderCopyDirectoryIdentity]? = nil,
                      toChain: [FolderCopyDirectoryIdentity]? = nil) throws {
            journal.operations[index].phase = phase
            if let fingerprint { journal.operations[index].expectedFingerprint = fingerprint }
            if let fromChain { journal.operations[index].fromParentChain = fromChain }
            if let toChain { journal.operations[index].toParentChain = toChain }
            try store.update(journal)
        }

        /// Rollback reads the stored journal, and a failed update may still have been stored.
        func hasOnlyIntent(_ index: Int) -> Bool {
            guard let stored = try? store.load(journalID), stored.operations.indices.contains(index) else { return false }
            return stored.operations[index].phase == .intent
        }

        func stageDirectory(_ relativePath: String) throws -> (String, FolderComparisonFingerprint) {
            guard let source = sourceTree.entries[relativePath] else { throw FolderCopyError.sourceChanged(plan.sourceRoot.appending(path: relativePath)) }
            let name = "directory-\(UUID().uuidString)"
            let stageParentChain: [FolderCopyDirectoryIdentity] = []
            let destinationParentPath = (relativePath as NSString).deletingLastPathComponent == "." ? "" : (relativePath as NSString).deletingLastPathComponent
            let targetChain = try parentChain(for: destinationParentPath, inStaging: false)
            let stageIndex = try addIntent(kind: .stageDirectory, from: name, to: "", fromStage: true, toStage: false,
                                           fromChain: stageParentChain)
            let sourceIdentity = FolderCopyDirectoryIdentity(fingerprint: source.fingerprint)
            let sourceParent = try openDirectory(root: plan.sourceRoot, identity: plan.sourceRootIdentity,
                relativePath: destinationParentPath, tree: sourceTree, created: [:])
            let sourceName = (relativePath as NSString).lastPathComponent
            let sourceFD = sourceName.withCString { openat(sourceParent.descriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) }
            guard sourceFD >= 0 else { throw FolderCopyError.sourceChanged(plan.sourceRoot.appending(path: relativePath)) }
            defer { close(sourceFD) }
            var sourceInfo = stat()
            guard fstat(sourceFD, &sourceInfo) == 0,
                  FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(sourceInfo)) == sourceIdentity else {
                throw FolderCopyError.sourceChanged(plan.sourceRoot.appending(path: relativePath))
            }
            let mode = mode_t(sourceInfo.st_mode & 0o777) | 0o700
            guard name.withCString({ mkdirat(staging.descriptor, $0, mode) }) == 0 else { throw FolderCopyError.destinationChanged(stagingURL.appendingPathComponent(name)) }
            var info = stat()
            guard name.withCString({ fstatat(staging.descriptor, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 else { throw FolderCopyError.destinationChanged(stagingURL.appendingPathComponent(name)) }
            let fingerprint = FolderCopyService.fingerprint(info)
            let identity = FolderCopyDirectoryIdentity(fingerprint: fingerprint)
            try setPhase(stageIndex, .prepared, fingerprint: fingerprint)
            let publishIndex = try addIntent(kind: .publishDirectory, from: name, to: relativePath,
                fromStage: true, toStage: false, fingerprint: fingerprint, fromChain: [], toChain: targetChain)
            try publish(journalIndex: publishIndex, journal: &journal, store: store, staging: staging,
                destinationRoot: plan.destinationRoot, destinationIdentity: plan.destinationRootIdentity,
                fromStage: true, toStage: false, from: name, to: relativePath, fromChain: [], toChain: targetChain,
                expected: fingerprint)
            createdDirectories[relativePath] = identity
            sequence += 1
            progress(.init(kind: .copy, completed: sequence, total: plan.operationCount,
                completedBytes: 0, totalBytes: plan.totalBytes))
            return (relativePath, fingerprint)
        }

        do {
            // Stage all file payloads before touching destination entries.
            var stagedFiles: [(FolderCopyFileSnapshot, String, FolderComparisonFingerprint)] = []
            for file in plan.files {
                try Task.checkCancellation()
                let stageName = "file-\(UUID().uuidString)"
                let stageIndex = try addIntent(kind: .stageFile, from: stageName, to: "",
                    fromStage: true, toStage: false, fromChain: [])
                let sourceParentPath = (file.relativePath as NSString).deletingLastPathComponent == "." ? "" : (file.relativePath as NSString).deletingLastPathComponent
                let sourceParent = try openDirectory(root: plan.sourceRoot, identity: plan.sourceRootIdentity,
                    relativePath: sourceParentPath, tree: sourceTree, created: [:])
                let sourceLeaf = file.sourceURL.lastPathComponent
                let sourceFD = sourceLeaf.withCString { openat(sourceParent.descriptor, $0, O_RDONLY | O_NOFOLLOW) }
                guard sourceFD >= 0 else { throw FolderCopyError.sourceChanged(file.sourceURL) }
                defer { close(sourceFD) }
                var before = stat()
                guard fstat(sourceFD, &before) == 0, FolderCopyService.fingerprint(before) == file.sourceFingerprint,
                      (before.st_mode & S_IFMT) == S_IFREG else { throw FolderCopyError.sourceChanged(file.sourceURL) }
                let output = stageName.withCString { openat(staging.descriptor, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW, 0o600) }
                guard output >= 0 else { throw FolderCopyError.copyFailed(file.sourceURL, errno) }
                defer { close(output) }
                var isPrepared = false
                defer {
                    // Rollback preserves a staged file until the journal has its fingerprint. Until
                    // then, only this open descriptor proves that the file is ours.
                    if !isPrepared, hasOnlyIntent(stageIndex) { removeStagedFile(output, staging, stageName) }
                }
                let completed = sequence, byteOffset = stagedFiles.reduce(Int64(0)) { $0 + $1.0.size }
                try FileOperationEngine.copyContents(
                    from: sourceFD, to: output,
                    sparse: SparseCopy(size: file.size) { FolderCopyError.copyFailed(file.sourceURL, $0) },
                    failure: { FolderCopyError.copyFailed(file.sourceURL, $0) }
                ) { copied in
                    progress(.init(kind: .copy, completed: completed, total: plan.operationCount,
                        completedBytes: byteOffset + copied, totalBytes: plan.totalBytes))
                }
                guard fsync(output) == 0, fsync(staging.descriptor) == 0 else {
                    throw FolderCopyError.copyFailed(file.sourceURL, errno)
                }
                var stagedInfo = stat(), after = stat()
                guard fstat(output, &stagedInfo) == 0, fstat(sourceFD, &after) == 0,
                      FolderCopyService.fingerprint(after) == file.sourceFingerprint else { throw FolderCopyError.sourceChanged(file.sourceURL) }
                let stagedFingerprint = FolderCopyService.fingerprint(stagedInfo)
                try setPhase(stageIndex, .prepared, fingerprint: stagedFingerprint)
                isPrepared = true
                stagedFiles.append((file, stageName, stagedFingerprint))
                try fault?("stagePreparedBeforePublication")
            }
            guard fsync(staging.descriptor) == 0 else { throw FolderCopyError.destinationChanged(stagingURL) }

            let refreshed = try await comparisonService.compare(plan.comparisonSnapshot)
            guard refreshed.leftTree == plan.leftTreeSnapshot, refreshed.rightTree == plan.rightTreeSnapshot,
                  try FolderCopyService().makeMirrorPlan(from: refreshed, direction: plan.direction, journals: store) == plan else {
                throw FolderCopyError.planChanged(plan.destinationRoot)
            }
            try FolderCopyService().validate(plan)

            func quarantine(_ item: FolderCopyQuarantineSnapshot) throws {
                let name = "quarantine-\(UUID().uuidString)"
                let parentPath = (item.relativePath as NSString).deletingLastPathComponent == "." ? "" : (item.relativePath as NSString).deletingLastPathComponent
                let chain = try parentChain(for: parentPath, inStaging: false)
                guard let current = try fingerprintIfPresent(destination, (item.relativePath as NSString).lastPathComponent, root: plan.destinationRoot, relativePath: item.relativePath, tree: destinationTree, created: createdDirectories),
                      sameFile(current, item.fingerprint) else { throw FolderCopyError.destinationChanged(plan.destinationRoot.appending(path: item.relativePath)) }
                let index = try addIntent(kind: .quarantine, from: item.relativePath, to: name,
                    fromStage: false, toStage: true, fingerprint: item.fingerprint, fromChain: chain, toChain: [])
                try publish(journalIndex: index, journal: &journal, store: store, staging: staging,
                    destinationRoot: plan.destinationRoot, destinationIdentity: plan.destinationRootIdentity,
                    fromStage: false, toStage: true, from: item.relativePath, to: name,
                    fromChain: chain, toChain: [], expected: item.fingerprint, fault: fault)
            }

            let sourcePaths = Set(sourceTree.entries.keys)
            for item in plan.mirrorQuarantines where sourcePaths.contains(item.relativePath) {
                try quarantine(item)
            }

            for directory in plan.directories {
                try Task.checkCancellation()
                // The target's parent must have been published parent-first.
                let parentPath = directory.destinationParentRelativePath
                let chain = try parentChain(for: parentPath, inStaging: false)
                let stageName = "directory-\(UUID().uuidString)"
                let index = try addIntent(kind: .stageDirectory, from: stageName, to: "",
                    fromStage: true, toStage: false, fromChain: [])
                guard stageName.withCString({ mkdirat(staging.descriptor, $0, 0o700) }) == 0 else { throw FolderCopyError.copyFailed(directory.sourceURL, errno) }
                var isPrepared = false
                defer {
                    // The same applies to a staged folder. It is ours and still empty.
                    if !isPrepared, hasOnlyIntent(index) {
                        _ = stageName.withCString { unlinkat(staging.descriptor, $0, AT_REMOVEDIR) }
                    }
                }
                let stageFD = stageName.withCString { openat(staging.descriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) }
                guard stageFD >= 0 else { throw FolderCopyError.destinationChanged(stagingURL.appendingPathComponent(stageName)) }
                var info = stat()
                guard fstat(stageFD, &info) == 0 else { close(stageFD); throw FolderCopyError.destinationChanged(stagingURL.appendingPathComponent(stageName)) }
                close(stageFD)
                let fingerprint = FolderCopyService.fingerprint(info)
                guard fsync(staging.descriptor) == 0 else { throw FolderCopyError.copyFailed(directory.sourceURL, errno) }
                try setPhase(index, .prepared, fingerprint: fingerprint)
                isPrepared = true
                let publishIndex = try addIntent(kind: .publishDirectory, from: stageName, to: directory.relativePath,
                    fromStage: true, toStage: false, fingerprint: fingerprint, fromChain: [], toChain: chain)
                try publish(journalIndex: publishIndex, journal: &journal, store: store, staging: staging,
                    destinationRoot: plan.destinationRoot, destinationIdentity: plan.destinationRootIdentity,
                    fromStage: true, toStage: false, from: stageName, to: directory.relativePath,
                    fromChain: [], toChain: chain, expected: fingerprint, fault: fault)
                createdDirectories[directory.relativePath] = FolderCopyDirectoryIdentity(fingerprint: fingerprint)
                sequence += 1
                progress(.init(kind: .copy, completed: sequence, total: plan.operationCount,
                    completedBytes: 0, totalBytes: plan.totalBytes))
            }

            for (file, stageName, fingerprint) in stagedFiles {
                try Task.checkCancellation()
                let parentPath = (file.relativePath as NSString).deletingLastPathComponent == "." ? "" : (file.relativePath as NSString).deletingLastPathComponent
                let chain = try parentChain(for: parentPath, inStaging: false)
                let index = try addIntent(kind: .publishFile, from: stageName, to: file.relativePath,
                    fromStage: true, toStage: false, fingerprint: fingerprint, fromChain: [], toChain: chain)
                try publish(journalIndex: index, journal: &journal, store: store, staging: staging,
                    destinationRoot: plan.destinationRoot, destinationIdentity: plan.destinationRootIdentity,
                    fromStage: true, toStage: false, from: stageName, to: file.relativePath,
                    fromChain: [], toChain: chain, expected: fingerprint, fault: fault)
                sequence += 1
                progress(.init(kind: .copy, completed: sequence, total: plan.operationCount,
                    completedBytes: stagedFiles.prefix { $0.0.relativePath <= file.relativePath }.reduce(Int64(0)) { $0 + $1.0.size }, totalBytes: plan.totalBytes))
            }

            for item in plan.mirrorQuarantines where !sourcePaths.contains(item.relativePath) { try quarantine(item) }
            let verified = try await comparisonService.compare(plan.comparisonSnapshot)
            let sourceAfter = plan.direction == .leftToRight ? verified.leftTree : verified.rightTree
            let destinationAfter = plan.direction == .leftToRight ? verified.rightTree : verified.leftTree
            let retainedSource = Set(plan.mirrorRetainedSourcePaths), retainedDestination = Set(plan.mirrorRetainedDestinationPaths)
            guard equivalentContent(sourceAfter, destinationAfter,
                                    ignoringLeft: retainedSource, ignoringRight: retainedDestination) else {
                throw FolderCopyError.planChanged(plan.destinationRoot)
            }
            journal.phase = FolderMirrorJournal.Phase.committed
            try store.update(journal)
            var receipt = FolderCopyReceipt()
            receipt.mirrorJournal = journal
            receipt.mirrorJournalStore = store
            return receipt
        } catch {
            if error is FolderMirrorSimulatedCrash { throw error }
            do { try rollbackMirror(journal, store: store) }
            catch let rollback as FolderCopyError { throw rollback }
            throw error
        }
    }

    private static func removeStagedFile(_ descriptor: Int32, _ staging: FolderCopyAnchor, _ name: String) {
        var created = stat(), current = stat()
        guard fstat(descriptor, &created) == 0,
              name.withCString({ fstatat(staging.descriptor, $0, &current, AT_SYMLINK_NOFOLLOW) }) == 0,
              current.st_dev == created.st_dev, current.st_ino == created.st_ino else { return }
        _ = name.withCString { unlinkat(staging.descriptor, $0, 0) }
    }

    /// Finished mirrors' quarantines that the mirror left in place are not compared.
    private static func equivalentContent(_ left: FolderComparisonTreeSnapshot, _ right: FolderComparisonTreeSnapshot,
                                          ignoringLeft: Set<String>, ignoringRight: Set<String>) -> Bool {
        let leftEntries = left.entries.filter { !FolderCopyService.isWithin($0.key, ignoringLeft) }
        let rightEntries = right.entries.filter { !FolderCopyService.isWithin($0.key, ignoringRight) }
        guard Set(leftEntries.keys) == Set(rightEntries.keys) else { return false }
        for path in leftEntries.keys {
            guard let a = leftEntries[path], let b = rightEntries[path], a.type == b.type else { return false }
            if a.type == .file && a.contentDigest != b.contentDigest { return false }
            if a.type == .symbolicLink && a.symbolicLinkTarget != b.symbolicLinkTarget { return false }
        }
        return true
    }

    private static func publish(journalIndex: Int, journal: inout FolderMirrorJournal,
                                store: FolderMirrorJournalStore, staging: FolderCopyAnchor,
                                destinationRoot: URL, destinationIdentity: FolderCopyDirectoryIdentity,
                                fromStage: Bool, toStage: Bool, from: String, to: String,
                                fromChain: [FolderCopyDirectoryIdentity], toChain: [FolderCopyDirectoryIdentity],
                                expected: FolderComparisonFingerprint,
                                fault: (@Sendable (String) throws -> Void)? = nil) throws {
        let fromRoot = fromStage ? staging.url : destinationRoot
        let toRoot = toStage ? staging.url : destinationRoot
        let fromRootIdentity = fromStage ? FolderCopyDirectoryIdentity(fingerprint: try directoryFingerprint(staging.descriptor)) : destinationIdentity
        let toRootIdentity = toStage ? FolderCopyDirectoryIdentity(fingerprint: try directoryFingerprint(staging.descriptor)) : destinationIdentity
        let fromParent = try openRelativeParent(root: fromRoot, identity: fromRootIdentity, path: from, chain: fromChain)
        let toParent = try openRelativeParent(root: toRoot, identity: toRootIdentity, path: to, chain: toChain)
        let fromName = (from as NSString).lastPathComponent, toName = (to as NSString).lastPathComponent
        guard sameFile(try genericFingerprint(fromParent, fromName), expected) else { throw FolderCopyError.sourceChanged(fromRoot.appending(path: from)) }
        var targetInfo = stat()
        guard toName.withCString({ fstatat(toParent.descriptor, $0, &targetInfo, AT_SYMLINK_NOFOLLOW) }) != 0, errno == ENOENT else {
            throw FolderCopyError.destinationCollision(toRoot.appending(path: to))
        }
        try validateLocation(fromParent); try validateLocation(toParent)
        try fault?("preparedBeforeRename")
        try fault?("preparedBeforeRename.\(journal.operations[journalIndex].kind.rawValue)")
        if journal.operations[journalIndex].kind == .quarantine { try fault?("quarantineBeforeRename") }
        guard fromName.withCString({ a in toName.withCString { b in renameatx_np(fromParent.descriptor, a, toParent.descriptor, b, UInt32(RENAME_EXCL)) } }) == 0,
              fsync(fromParent.descriptor) == 0, fsync(toParent.descriptor) == 0 else {
            throw FolderCopyError.destinationChanged(toRoot.appending(path: to))
        }
        let moved = try genericFingerprint(toParent, toName)
        let movedMatches = journal.operations[journalIndex].kind == .publishDirectory
            ? moved.device == expected.device && moved.inode == expected.inode && (moved.mode & S_IFMT) == S_IFDIR
            : sameFile(moved, expected)
        guard movedMatches else {
            if journal.operations[journalIndex].kind == .quarantine {
                guard toName.withCString({ a in fromName.withCString { b in renameatx_np(toParent.descriptor, a, fromParent.descriptor, b, UInt32(RENAME_EXCL)) } }) == 0,
                      fsync(toParent.descriptor) == 0, fsync(fromParent.descriptor) == 0 else {
                    throw FolderCopyError.rollbackFailed(toRoot.appending(path: to))
                }
                journal.operations[journalIndex].phase = .reversed
                try store.update(journal)
            }
            throw FolderCopyError.destinationChanged(toRoot.appending(path: to))
        }
        try fault?("renamedBeforePublishedResult")
        journal.operations[journalIndex].phase = .published
        try store.update(journal)
        try fault?("publishedAfterJournalUpdate.\(journal.operations[journalIndex].kind.rawValue)")
    }

    private static func directoryFingerprint(_ descriptor: Int32) throws -> FolderComparisonFingerprint {
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw FolderCopyError.destinationChanged(URL(fileURLWithPath: "/")) }
        return FolderCopyService.fingerprint(info)
    }

    private static func genericFingerprint(_ parent: FolderCopyAnchor, _ name: String) throws -> FolderComparisonFingerprint {
        var info = stat()
        guard name.withCString({ fstatat(parent.descriptor, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            throw FolderCopyError.destinationChanged(parent.url.appendingPathComponent(name))
        }
        return FolderCopyService.fingerprint(info)
    }

    private static func openRelativeParent(root: URL, identity: FolderCopyDirectoryIdentity, path: String,
                                           chain: [FolderCopyDirectoryIdentity]) throws -> FolderCopyAnchor {
        let components = path.split(separator: "/").map(String.init)
        guard !components.isEmpty, components.allSatisfy({ $0 != "." && $0 != ".." && !$0.contains("/") }) else {
            throw FolderCopyError.unsupportedRoots
        }
        var current = try openChain(root: root, identity: identity, parents: [])
        do {
            for (index, component) in components.dropLast().enumerated() {
                let next = component.withCString { openat(current.descriptor, $0, O_SEARCH | O_NOFOLLOW) }
                guard next >= 0 else { throw FolderCopyError.destinationChanged(root.appending(path: components.prefix(index + 1).joined(separator: "/"))) }
                var info = stat()
                guard fstat(next, &info) == 0, index < chain.count,
                      FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(info)) == chain[index] else {
                    close(next); throw FolderCopyError.destinationChanged(root.appending(path: components.prefix(index + 1).joined(separator: "/")))
                }
                current = FolderCopyAnchor(next, url: root.appending(path: components.prefix(index + 1).joined(separator: "/")))
            }
            return current
        } catch { throw error }
    }

    private static func openDirectory(root: URL, identity: FolderCopyDirectoryIdentity, relativePath: String,
                                      tree: FolderComparisonTreeSnapshot,
                                      created: [String: FolderCopyDirectoryIdentity]) throws -> FolderCopyAnchor {
        if relativePath.isEmpty { return try openChain(root: root, identity: identity, parents: []) }
        var parents: [FolderCopyDirectorySnapshot] = []
        var current = ""
        for component in relativePath.split(separator: "/").map(String.init) {
            current = current.isEmpty ? component : current + "/" + component
            let expected = created[current] ?? tree.entries[current].flatMap { $0.type == .directory ? FolderCopyDirectoryIdentity(fingerprint: $0.fingerprint) : nil }
            guard let expected else { throw FolderCopyError.destinationChanged(root.appending(path: current)) }
            parents.append(.init(relativePath: current, url: root.appending(path: current), identity: expected))
        }
        return try openChain(root: root, identity: identity, parents: parents)
    }

    private static func fingerprintIfPresent(_ rootAnchor: FolderCopyAnchor, _ name: String, root: URL,
                                             relativePath: String, tree: FolderComparisonTreeSnapshot,
                                             created: [String: FolderCopyDirectoryIdentity]) throws -> FolderComparisonFingerprint? {
        let parentPath = (relativePath as NSString).deletingLastPathComponent == "." ? "" : (relativePath as NSString).deletingLastPathComponent
        let rootIdentity = FolderCopyDirectoryIdentity(fingerprint: try directoryFingerprint(rootAnchor.descriptor))
        let parent = try openDirectory(root: root, identity: rootIdentity, relativePath: parentPath, tree: tree, created: created)
        var info = stat()
        guard name.withCString({ fstatat(parent.descriptor, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            if errno == ENOENT { return nil }
            throw FolderCopyError.destinationChanged(root.appending(path: relativePath))
        }
        return FolderCopyService.fingerprint(info)
    }

    static func rollbackMirror(_ input: FolderMirrorJournal,
                               fault: (@Sendable (String) throws -> Void)? = nil) throws {
        try rollbackMirror(input, store: nil, fault: fault)
    }

    static func rollbackMirror(_ input: FolderMirrorJournal, store injectedStore: FolderMirrorJournalStore?,
                               fault: (@Sendable (String) throws -> Void)? = nil) throws {
        let store = try injectedStore ?? FolderMirrorJournalStore()
        var journal = try store.load(input.id)
        guard journal.version == 1, journal.phase != .rolledBack else { return }
        guard let destination = FolderCopyService.canonicalRoot(journal.destinationRoot),
              let staging = FolderCopyService.canonicalRoot(journal.stagingRoot) else {
            throw FolderCopyError.rollbackFailed(journal.stagingRoot)
        }
        let destinationAnchor = try openChain(root: destination, identity: journal.destinationIdentity, parents: [])
        let stagingAnchor = try openChain(root: staging, identity: journal.stagingIdentity, parents: [])
        // Undo/recovery is all-or-nothing at the validation boundary: validate
        // every journaled rename location before reversing the first one.
        func matches(_ value: FolderComparisonFingerprint, _ expected: FolderComparisonFingerprint,
                     operation: FolderMirrorJournal.Operation) -> Bool {
            switch operation.kind {
            case .stageDirectory, .publishDirectory:
                return value.device == expected.device && value.inode == expected.inode &&
                    (value.mode & S_IFMT) == S_IFDIR
            default:
                return sameFile(value, expected)
            }
        }
        func fingerprintIfPresent(_ parent: FolderCopyAnchor, _ name: String, at url: URL) throws -> FolderComparisonFingerprint? {
            try validateLocation(parent)
            var info = stat()
            if name.withCString({ fstatat(parent.descriptor, $0, &info, AT_SYMLINK_NOFOLLOW) }) == 0 {
                return FolderCopyService.fingerprint(info)
            }
            guard errno == ENOENT else { throw FolderCopyError.rollbackFailed(url) }
            return nil
        }
        var publishedAtDestination = Set<String>()
        var cleanedStagesAwaitingJournalUpdate: [Int] = []
        var missingStagesAwaitingPublicationValidation: [(URL, String)] = []
        for (operationIndex, operation) in journal.operations.enumerated() where operation.phase != .reversed {
            if operation.kind == .stageFile || operation.kind == .stageDirectory {
                let root = operation.fromIsStaging ? staging : destination
                let possible = root.appending(path: operation.fromRelativePath)
                let matchingPublications = journal.operations.filter { candidate in
                    (candidate.kind == .publishFile || candidate.kind == .publishDirectory) &&
                        candidate.fromRelativePath == operation.fromRelativePath
                }
                guard matchingPublications.count <= 1 else { throw FolderCopyError.rollbackFailed(possible) }
                let pairedPublication = matchingPublications.first
                if let pairedPublication {
                    guard operation.fromIsStaging, pairedPublication.fromIsStaging, !pairedPublication.toIsStaging,
                          pairedPublication.kind == (operation.kind == .stageFile ? .publishFile : .publishDirectory),
                          pairedPublication.expectedFingerprint == operation.expectedFingerprint,
                          pairedPublication.expectedFingerprint != nil else {
                        throw FolderCopyError.rollbackFailed(possible)
                    }
                }

                let fromIdentity = operation.fromIsStaging ? journal.stagingIdentity : journal.destinationIdentity
                let fromParent = try openRelativeParent(root: root, identity: fromIdentity,
                    path: operation.fromRelativePath, chain: operation.fromParentChain)
                let fromName = (operation.fromRelativePath as NSString).lastPathComponent
                let current = try fingerprintIfPresent(fromParent, fromName, at: possible)
                guard let expected = operation.expectedFingerprint else {
                    if current != nil || operation.phase != .intent { throw FolderCopyError.rollbackFailed(possible) }
                    continue
                }

                if let current {
                    guard matches(current, expected, operation: operation) else { throw FolderCopyError.rollbackFailed(possible) }
                    if operation.phase == .cleanupStarted,
                       pairedPublication != nil && pairedPublication?.phase != .reversed {
                        throw FolderCopyError.rollbackFailed(possible)
                    }
                    guard operation.phase == .prepared || operation.phase == .cleanupStarted else {
                        throw FolderCopyError.rollbackFailed(possible)
                    }
                } else {
                    switch operation.phase {
                    case .cleanupStarted:
                        guard operation.fromIsStaging,
                              pairedPublication == nil || pairedPublication?.phase == .reversed else {
                            throw FolderCopyError.rollbackFailed(possible)
                        }
                        cleanedStagesAwaitingJournalUpdate.append(operationIndex)
                    case .prepared:
                        guard operation.fromIsStaging,
                              let pairedPublication,
                              pairedPublication.phase == .prepared || pairedPublication.phase == .published else {
                            throw FolderCopyError.rollbackFailed(possible)
                        }
                        missingStagesAwaitingPublicationValidation.append((possible, pairedPublication.toRelativePath))
                    default:
                        throw FolderCopyError.rollbackFailed(possible)
                    }
                }
                continue
            }
            guard let expected = operation.expectedFingerprint else {
                if operation.phase == .intent {
                    let root = operation.fromIsStaging ? staging : destination
                    let fromIdentity = operation.fromIsStaging ? journal.stagingIdentity : journal.destinationIdentity
                    let possible = root.appending(path: operation.fromRelativePath)
                    let parent = try openRelativeParent(root: root, identity: fromIdentity,
                        path: operation.fromRelativePath, chain: operation.fromParentChain)
                    let name = (operation.fromRelativePath as NSString).lastPathComponent
                    if try fingerprintIfPresent(parent, name, at: possible) != nil {
                        throw FolderCopyError.rollbackFailed(possible)
                    }
                    continue
                }
                throw FolderCopyError.rollbackFailed(journal.stagingRoot)
            }
            let fromRoot = operation.fromIsStaging ? staging : destination
            let toRoot = operation.toIsStaging ? staging : destination
            let fromIdentity = operation.fromIsStaging ? journal.stagingIdentity : journal.destinationIdentity
            let toIdentity = operation.toIsStaging ? journal.stagingIdentity : journal.destinationIdentity
            let fromParent = try openRelativeParent(root: fromRoot, identity: fromIdentity,
                path: operation.fromRelativePath, chain: operation.fromParentChain)
            let toParent = try openRelativeParent(root: toRoot, identity: toIdentity,
                path: operation.toRelativePath, chain: operation.toParentChain)
            let fromName = (operation.fromRelativePath as NSString).lastPathComponent
            let toName = (operation.toRelativePath as NSString).lastPathComponent
            let from = try fingerprintIfPresent(fromParent, fromName, at: fromRoot.appending(path: operation.fromRelativePath))
            let to = try fingerprintIfPresent(toParent, toName, at: toRoot.appending(path: operation.toRelativePath))
            let fromMatches = from.map { matches($0, expected, operation: operation) } ?? false
            let toMatches = to.map { matches($0, expected, operation: operation) } ?? false
            let fromOccupiedByLaterPublication: Bool = {
                guard !fromMatches, let from else { return false }
                return journal.operations.enumerated().contains { index, candidate in
                    index > operationIndex && (candidate.kind == .publishFile || candidate.kind == .publishDirectory) &&
                        candidate.toRelativePath == operation.fromRelativePath && !candidate.toIsStaging &&
                        candidate.phase != .reversed && candidate.expectedFingerprint.map {
                            matches(from, $0, operation: candidate)
                        } == true
                }
            }()
            guard fromMatches != toMatches,
                  (fromMatches && to == nil) || (toMatches && (from == nil || fromOccupiedByLaterPublication)) else {
                throw FolderCopyError.rollbackFailed(toRoot.appending(path: operation.toRelativePath))
            }
            if (operation.kind == .publishFile || operation.kind == .publishDirectory),
               !operation.toIsStaging, toMatches {
                publishedAtDestination.insert(operation.toRelativePath)
            }
        }
        for (stageURL, publicationPath) in missingStagesAwaitingPublicationValidation {
            guard publishedAtDestination.contains(publicationPath) else {
                throw FolderCopyError.rollbackFailed(stageURL)
            }
        }
        // A created directory may only contain entries published by this
        // transaction. Otherwise rollback would move user data into recovery.
        for operation in journal.operations where operation.kind == .publishDirectory &&
            !operation.toIsStaging && operation.phase != .reversed {
            guard let expected = operation.expectedFingerprint else {
                throw FolderCopyError.rollbackFailed(destination.appending(path: operation.toRelativePath))
            }
            let parent = try openRelativeParent(root: destination, identity: journal.destinationIdentity,
                path: operation.toRelativePath, chain: operation.toParentChain)
            let name = (operation.toRelativePath as NSString).lastPathComponent
            let value = try? genericFingerprint(parent, name)
            guard let value, matches(value, expected, operation: operation) else {
                continue // The paired move may already have been reversed.
            }
            let directoryFD = name.withCString { openat(parent.descriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) }
            guard directoryFD >= 0 else { throw FolderCopyError.rollbackFailed(destination.appending(path: operation.toRelativePath)) }
            let directoryAnchor = FolderCopyAnchor(directoryFD, url: destination.appending(path: operation.toRelativePath))
            let names = try directoryEntryNames(directoryAnchor)
            let expectedChildren = Set(journal.operations.compactMap { child -> String? in
                guard (child.kind == .publishFile || child.kind == .publishDirectory),
                      !child.toIsStaging, publishedAtDestination.contains(child.toRelativePath),
                      (child.toRelativePath as NSString).deletingLastPathComponent == operation.toRelativePath else { return nil }
                return (child.toRelativePath as NSString).lastPathComponent
            })
            guard names == expectedChildren else {
                throw FolderCopyError.rollbackFailed(destination.appending(path: operation.toRelativePath))
            }
        }
        for index in cleanedStagesAwaitingJournalUpdate {
            journal.operations[index].phase = .reversed
            try store.update(journal)
        }
        var unresolved: URL?
        for index in journal.operations.indices.reversed() {
            var operation = journal.operations[index]
            if operation.phase == .reversed { continue }
            let fromRoot = operation.fromIsStaging ? staging : destination
            let toRoot = operation.toIsStaging ? staging : destination
            let fromIdentity = operation.fromIsStaging ? journal.stagingIdentity : journal.destinationIdentity
            let toIdentity = operation.toIsStaging ? journal.stagingIdentity : journal.destinationIdentity
            let fromPath = operation.fromRelativePath
            let toPath = operation.toRelativePath
            guard let expected = operation.expectedFingerprint else {
                if operation.phase == .intent {
                    // A crash may have happened after a unique staging create but
                    // before its inode was durably recorded. Preserve it for manual recovery.
                    let possible = fromRoot.appending(path: fromPath)
                    do {
                        let parent = try openRelativeParent(root: fromRoot, identity: fromIdentity,
                            path: fromPath, chain: operation.fromParentChain)
                        let name = (fromPath as NSString).lastPathComponent
                        if try fingerprintIfPresent(parent, name, at: possible) != nil { unresolved = unresolved ?? possible }
                        else { operation.phase = .reversed; journal.operations[index] = operation; try store.update(journal) }
                    } catch { unresolved = unresolved ?? possible }
                    continue
                }
                unresolved = unresolved ?? fromRoot.appending(path: fromPath)
                continue
            }
            let fromParent: FolderCopyAnchor
            do {
                fromParent = try openRelativeParent(root: fromRoot, identity: fromIdentity, path: fromPath, chain: operation.fromParentChain)
            } catch { unresolved = unresolved ?? toRoot.appending(path: toPath); continue }
            let fromName = (fromPath as NSString).lastPathComponent
            let fromValue: FolderComparisonFingerprint?
            do { fromValue = try fingerprintIfPresent(fromParent, fromName, at: fromRoot.appending(path: fromPath)) }
            catch { unresolved = unresolved ?? fromRoot.appending(path: fromPath); continue }
            let fromMatches = fromValue.map { matches($0, expected, operation: operation) } ?? false
            if operation.kind == .stageFile || operation.kind == .stageDirectory {
                if fromMatches {
                    do {
                        try validateLocation(fromParent)
                        if operation.phase != .cleanupStarted {
                            operation.phase = .cleanupStarted
                            journal.operations[index] = operation
                            try store.update(journal)
                        }
                        guard let current = try fingerprintIfPresent(fromParent, fromName, at: fromRoot.appending(path: fromPath)),
                              matches(current, expected, operation: operation) else {
                            throw FolderCopyError.rollbackFailed(fromRoot.appending(path: fromPath))
                        }
                        try validateLocation(fromParent)
                        if operation.kind == .stageDirectory {
                            guard fromName.withCString({ unlinkat(fromParent.descriptor, $0, AT_REMOVEDIR) }) == 0 else { throw FolderCopyError.rollbackFailed(fromRoot.appending(path: fromPath)) }
                        } else {
                            guard fromName.withCString({ unlinkat(fromParent.descriptor, $0, 0) }) == 0 else { throw FolderCopyError.rollbackFailed(fromRoot.appending(path: fromPath)) }
                        }
                        guard fsync(fromParent.descriptor) == 0 else { throw FolderCopyError.rollbackFailed(fromRoot.appending(path: fromPath)) }
                        try fault?("stageRemovedBeforeJournalUpdate.\(operation.kind.rawValue)")
                    } catch let crash as FolderMirrorSimulatedCrash { throw crash }
                    catch { unresolved = unresolved ?? fromRoot.appending(path: fromPath); continue }
                } else if fromValue != nil || operation.phase != .cleanupStarted {
                    unresolved = unresolved ?? fromRoot.appending(path: fromPath)
                    continue
                }
            } else {
                let toParent: FolderCopyAnchor
                do { toParent = try openRelativeParent(root: toRoot, identity: toIdentity, path: toPath, chain: operation.toParentChain) }
                catch { unresolved = unresolved ?? toRoot.appending(path: toPath); continue }
                let toName = (toPath as NSString).lastPathComponent
                let toValue: FolderComparisonFingerprint?
                do { toValue = try fingerprintIfPresent(toParent, toName, at: toRoot.appending(path: toPath)) }
                catch { unresolved = unresolved ?? toRoot.appending(path: toPath); continue }
                let toMatches = toValue.map { matches($0, expected, operation: operation) } ?? false
                if toMatches && fromValue == nil {
                    do {
                        try validateLocation(toParent); try validateLocation(fromParent)
                        guard let currentTo = try fingerprintIfPresent(toParent, toName, at: toRoot.appending(path: toPath)),
                              matches(currentTo, expected, operation: operation),
                              try fingerprintIfPresent(fromParent, fromName, at: fromRoot.appending(path: fromPath)) == nil else {
                            throw FolderCopyError.rollbackFailed(toRoot.appending(path: toPath))
                        }
                        try validateLocation(toParent); try validateLocation(fromParent)
                        try fault?("beforeReverseRename")
                        guard toName.withCString({ a in fromName.withCString { b in renameatx_np(toParent.descriptor, a, fromParent.descriptor, b, UInt32(RENAME_EXCL)) } }) == 0,
                              fsync(toParent.descriptor) == 0, fsync(fromParent.descriptor) == 0 else {
                            throw FolderCopyError.rollbackFailed(toRoot.appending(path: toPath))
                        }
                    } catch let crash as FolderMirrorSimulatedCrash { throw crash }
                    catch { unresolved = unresolved ?? toRoot.appending(path: toPath); continue }
                    try fault?("reversedAfterRename")
                } else if !fromMatches || toValue != nil {
                    unresolved = unresolved ?? fromRoot.appending(path: fromPath); continue
                }
            }
            operation.phase = .reversed
            journal.operations[index] = operation
            try store.update(journal)
        }
        if let unresolved { throw FolderCopyError.rollbackFailed(unresolved) }
        guard try directoryEntryNames(stagingAnchor).isEmpty else {
            throw FolderCopyError.rollbackFailed(staging)
        }
        journal.phase = .rolledBack
        try store.update(journal)
        _ = destinationAnchor
        let stagingParentURL = FileDropPlanner.physicalSystemAliasURL(staging.deletingLastPathComponent())
        let stagingParentSearch = try openChain(root: stagingParentURL, identity: nil, parents: [])
        let stagingParent = try mutationDirectoryAnchor(stagingParentSearch)
        let stagingName = staging.lastPathComponent
        var stagingInfo = stat()
        guard stagingName.withCString({ fstatat(stagingParent.descriptor, $0, &stagingInfo, AT_SYMLINK_NOFOLLOW) }) == 0,
              FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(stagingInfo)) == journal.stagingIdentity,
              stagingName.withCString({ unlinkat(stagingParent.descriptor, $0, AT_REMOVEDIR) }) == 0,
              fsync(stagingParent.descriptor) == 0 else {
            _ = stagingAnchor
            throw FolderCopyError.rollbackFailed(staging)
        }
        _ = stagingAnchor
    }

    private static func pathFingerprint(_ url: URL) throws -> FolderComparisonFingerprint {
        var info = stat()
        guard url.path.withCString({ lstat($0, &info) }) == 0, (info.st_mode & S_IFMT) == S_IFREG else {
            throw FolderCopyError.destinationChanged(url)
        }
        return FolderCopyService.fingerprint(info)
    }

    static func directoryEntryNames(_ searchAnchor: FolderCopyAnchor) throws -> Set<String> {
        let readableAnchor = try mutationDirectoryAnchor(searchAnchor, rollbackErrors: true)
        let duplicate = dup(readableAnchor.descriptor)
        guard duplicate >= 0 else {
            let code = errno
            throw FolderCopyError.rollbackSystemFailure(searchAnchor.url, "dup", code)
        }
        guard let stream = fdopendir(duplicate) else {
            let code = errno
            close(duplicate)
            throw FolderCopyError.rollbackSystemFailure(searchAnchor.url, "fdopendir", code)
        }
        defer { closedir(stream) }
        var names = Set<String>()
        while true {
            errno = 0
            guard let entry = readdir(stream) else {
                let code = errno
                guard code == 0 else {
                    throw FolderCopyError.rollbackSystemFailure(searchAnchor.url, "readdir", code)
                }
                break
            }
            let name = withUnsafePointer(to: &entry.pointee.d_name) { pointer in
                pointer.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(cString: $0) }
            }
            if name != "." && name != ".." { names.insert(name) }
        }
        return names
    }

    private static func validateLocation(_ anchor: FolderCopyAnchor) throws {
        let current = try openChain(root: anchor.url, identity: nil, parents: [])
        var original = stat(), now = stat()
        guard fstat(anchor.descriptor, &original) == 0, fstat(current.descriptor, &now) == 0 else {
            throw FileManagerError.checkFailed(anchor.url, errno)
        }
        guard original.st_dev == now.st_dev, original.st_ino == now.st_ino else {
            throw FolderCopyError.destinationChanged(anchor.url)
        }
    }

    private static func mutationDirectoryAnchor(_ searchAnchor: FolderCopyAnchor, rollbackErrors: Bool = false) throws -> FolderCopyAnchor {
        let descriptor = ".".withCString { openat(searchAnchor.descriptor, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW) }
        guard descriptor >= 0 else {
            let code = errno
            if rollbackErrors { throw FolderCopyError.rollbackSystemFailure(searchAnchor.url, "openat", code) }
            throw FolderCopyError.destinationChanged(searchAnchor.url)
        }
        var expected = stat(), actual = stat()
        guard fstat(searchAnchor.descriptor, &expected) == 0 else {
            let code = errno
            close(descriptor)
            if rollbackErrors { throw FolderCopyError.rollbackSystemFailure(searchAnchor.url, "fstat", code) }
            throw FolderCopyError.destinationChanged(searchAnchor.url)
        }
        guard fstat(descriptor, &actual) == 0 else {
            let code = errno
            close(descriptor)
            if rollbackErrors { throw FolderCopyError.rollbackSystemFailure(searchAnchor.url, "fstat", code) }
            throw FolderCopyError.destinationChanged(searchAnchor.url)
        }
        guard expected.st_dev == actual.st_dev, expected.st_ino == actual.st_ino,
              (actual.st_mode & S_IFMT) == S_IFDIR else {
            close(descriptor)
            throw FolderCopyError.destinationChanged(searchAnchor.url)
        }
        return FolderCopyAnchor(descriptor, url: searchAnchor.url)
    }

    private static func sourceFailed(_ source: URL, _ code: Int32) -> Error {
        FileManagerError.isFinding(code) ? FolderCopyError.sourceChanged(source) : FileManagerError.readFailed(source, code)
    }

    private static func openChain(root: URL, identity: FolderCopyDirectoryIdentity?, parents: [FolderCopyDirectorySnapshot],
                                  isSource: Bool = false, removeEmptyDirectory: Bool = false) throws -> FolderCopyAnchor {
        func changed(_ folder: URL) -> FolderCopyError { isSource ? .sourceChanged(folder) : .destinationChanged(folder) }
        // Ancestors need search permission, not read/list permission. In an
        // unsandboxed app macOS can permit our NSIRD child while denying listing
        // its system-owned TemporaryItems parent. O_SEARCH still combines with
        // O_NOFOLLOW, and fstat/descriptor-relative publication remain anchored.
        var current = open("/", O_SEARCH)
        guard current >= 0 else { throw FileManagerError.failedCheck(errno, at: root, changed(root)) }
        do {
            for component in root.pathComponents.dropFirst() {
                let next = component.withCString { openat(current, $0, O_SEARCH | O_NOFOLLOW) }
                guard next >= 0 else { throw FileManagerError.failedCheck(errno, at: root, changed(root)) }
                close(current); current = next
            }
            func check(_ expected: FolderCopyDirectoryIdentity) throws {
                var info = stat()
                guard fstat(current, &info) == 0 else { throw FileManagerError.checkFailed(root, errno) }
                guard FolderCopyDirectoryIdentity(fingerprint: FolderCopyService.fingerprint(info)) == expected else {
                    throw changed(root)
                }
            }
            if let identity { try check(identity) }
            for parent in parents {
                let next = parent.url.lastPathComponent.withCString { openat(current, $0, O_SEARCH | O_NOFOLLOW) }
                guard next >= 0 else { throw FileManagerError.failedCheck(errno, at: parent.url, changed(parent.url)) }
                close(current); current = next; try check(parent.identity)
            }
            return FolderCopyAnchor(current, url: parents.last?.url ?? root, removeEmptyDirectory: removeEmptyDirectory)
        } catch { close(current); throw error }
    }
}
