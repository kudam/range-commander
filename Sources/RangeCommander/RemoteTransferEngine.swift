import Foundation
import Darwin

struct RemoteCopyRequest: Sendable, Equatable {
    let id = UUID()
    static func == (lhs: Self, rhs: Self) -> Bool { lhs.id == rhs.id }
    let service: any RemoteTransferService
    let uploading: Bool
    let paths: [URL]
    let target: URL
    let location: RemoteLocation
    func label(_ url: URL, isRemote: Bool) -> String {
        isRemote ? location.displayPath(url.path) : url.path
    }
    var endpointPaths: String {
        paths.map { label($0, isRemote: !uploading) }.joined(separator: ", ")
            + " → " + label(target, isRemote: uploading)
    }
    /// The same endpoints by name, for the Transfers row (#243).
    var shortEndpointPaths: String {
        paths.map(\.lastPathComponent).joined(separator: ", ") + " → " + target.lastPathComponent
    }
    func resultDetails(_ results: [CopyItemResult]) -> String {
        results.map { result in
            "\(result.outcome.title): \(result.destination.lastPathComponent) — \(label(result.source, isRemote: !uploading)) → \(label(result.destination, isRemote: uploading))"
        }.joined(separator: "\n")
    }
    // Capture local identities at admission, before this request waits in the queue.
    let localIdentities: [FileObjectIdentity]
    let sourceTabID: UUID
    let destinationTabID: UUID
    var validateTargetDirectory = false
    /// F6 (#218): each top-level item is copied, checked in its destination and then deleted from its source.
    var isMove = false
    /// An upload of one edited file (#219) requests these bits for it instead of the local copy's.
    var filePermissions: mode_t?
    /// F4's private local copy can have a different Unicode spelling on macOS.
    var editedRemoteName: String?
    /// The edit upload (#236): right before a replacing rename, the target is looked up once more
    /// and replaced only if this accepts what was found (nil: nothing there). Otherwise nothing is
    /// renamed and the staged file stays on the server, named in the failure. FTP applies it also
    /// to the listing its rename reads just before RNTO (#250). Without it (F5, F6) the rename
    /// relies on the conflict check made before the write.
    var replacedTargetCheck: (@Sendable (RemoteEntry?) -> Bool)?

    /// The copy of one top-level item of this request.
    func copyRequest(forItemAt index: Int) -> RemoteCopyRequest {
        RemoteCopyRequest(service: service, uploading: uploading, paths: [paths[index]], target: target, location: location,
                          localIdentities: uploading ? [localIdentities[index]] : localIdentities,
                          sourceTabID: sourceTabID, destinationTabID: destinationTabID,
                          validateTargetDirectory: validateTargetDirectory)
    }
}
struct RemoteConflict: Sendable {
    let source: URL
    let destination: URL
    let sourceInfo: RemoteEntry
    let destinationInfo: RemoteEntry
    var destinationIsRemote = false
}
typealias RemoteConflictResolver = @Sendable (RemoteConflict) async -> CopyConflictDecision

enum RemoteTransferError: LocalizedError {
    case ambiguousNames
    case unsupportedEntry(String), directoryReplacement, interruptedUpload(String, String)
    /// A moved item whose destination is not complete or whose source could not be deleted (#218).
    case destinationIncomplete(String), sourceKept(String, String), linkNotMoved(String)
    /// A file at this server path changed after its deletion began, so it was kept (#235).
    case changedDuringDeletion(String)
    /// The target to be replaced changed while the upload was staged; this staged path stays (#236).
    case targetChangedBeforeReplace(String)
    var errorDescription: String? {
        switch self {
        case .ambiguousNames: L10n.string("remote.transfer.ambiguousNames")
        case .targetChangedBeforeReplace: L10n.string("remote.transfer.targetChanged")
        case .changedDuringDeletion(let path): L10n.string("remote.delete.changed", path)
        case .destinationIncomplete(let path): L10n.string("remote.move.destinationIncomplete", path)
        case .sourceKept(let name, let reason): L10n.string("remote.move.sourceKept", name, reason)
        case .linkNotMoved(let name): L10n.string("remote.move.link", name)
        case .unsupportedEntry(let path): L10n.string("remote.transfer.unsupportedEntry", path)
        case .directoryReplacement: L10n.string("remote.transfer.directoryReplacement")
        case .interruptedUpload(let path, let reason): L10n.string("remote.transfer.partial", path, reason)
        }
    }
}

struct RemoteCopyExecutionFailure: LocalizedError, Sendable {
    let message: String
    let results: [CopyItemResult]
    var wasCancelled = false
    /// The staged upload left on the server because its target changed before the rename (#236).
    var keptStagedPath: String?
    var errorDescription: String? { message }
}

/// One serial job plans a tree, streams it and publishes completed roots. Services
/// own their individual protocol sessions; this engine never shares native handles.
actor RemoteTransferEngine {
    /// `followsLink`: a selected link downloaded as the regular file it leads to (#190).
    struct Item: Sendable {
        let path: String
        let relative: String
        let info: RemoteEntry
        var followsLink = false

        var suffixAfterRoot: String { String(relative.unicodeScalars.drop { $0 != "/" }) }
    }
    let service: any RemoteTransferService
    init(service: any RemoteTransferService) { self.service = service }
    /// Set by an upload when the server refused the local modification time of at least
    /// one file it published (#215). The upload itself is not affected.
    private(set) var modificationTimesNotKept = false
    /// True only when the server confirmed every file time in the upload.
    private(set) var modificationTimesConfirmed = false

    private func recordTime(_ time: RemoteFileTime) {
        if time != .kept { modificationTimesConfirmed = false }
        if time == .notKept { modificationTimesNotKept = true }
    }

    /// The service for one planning, transfer or deletion: FTP records the folders it creates (#197).
    private func operationService() -> any RemoteTransferService { service.scoped(RemoteOperationFolders()) }

    static func localInfo(_ url: URL) throws -> RemoteEntry {
        let attrs = try FileManager.default.attributesOfItem(atPath: url.path)
        return RemoteEntry(name: url.lastPathComponent, isDirectory: attrs[.type] as? FileAttributeType == .typeDirectory,
            size: (attrs[.size] as? NSNumber)?.int64Value, modified: attrs[.modificationDate] as? Date,
            isRegularFile: attrs[.type] as? FileAttributeType == .typeRegular)
    }

    static func localPermissions(_ url: URL) throws -> mode_t {
        var info = stat()
        guard lstat(url.path, &info) == 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
        return info.st_mode & 0o777
    }

    func remoteTree(_ paths: [String], forDeletion: Bool = false) async throws -> [Item] {
        try await remoteTree(paths, forDeletion: forDeletion, operationService())
    }

    private func remoteTree(_ paths: [String], forDeletion: Bool, _ service: any RemoteTransferService) async throws -> [Item] {
        guard RemotePath.ambiguousNames(paths).isEmpty else { throw RemoteTransferError.ambiguousNames }
        // Never plan a deletion from names that the server cannot look up exactly.
        if forDeletion { try await service.requireExactLookup() }
        var items: [Item] = []
        func walk(_ path: String, relative: String, depth: Int, listed: RemoteEntry? = nil) async throws {
            try Task.checkCancellation()
            guard depth < 256, items.count < 100_000 else { throw FTPConnectionError.directoryListingTooLarge }
            try RemotePath.validateName(RemotePath.name(path))
            let found = if let listed { try await service.plannedEntry(path, listed: listed) } else { try await service.stat(path) }
            guard var info = found else { throw SFTPConnectionError.remoteEntryMissing }
            // Only a link the user selected is followed, and only to a regular file. A link
            // inside a tree, and every link being deleted, stays a link (#44).
            let followsLink = !forDeletion && depth == 0 && info.isSymbolicLink
            if followsLink {
                info = try await service.linkedFile(path, link: info)
                guard info.isRegularFile, !info.isDirectory else { throw RemoteLinkError.targetNotFile(RemotePath.name(path)) }
            }
            if !forDeletion && !info.isDirectory && !info.isRegularFile { throw RemoteTransferError.unsupportedEntry(path) }
            items.append(Item(path: path, relative: relative, info: info, followsLink: followsLink))
            if info.isDirectory {
                // Throws, naming this folder, if the server listed anything that was skipped.
                let entries = try await service.list(path)
                guard RemotePath.ambiguousNames(entries.map(\.name)).isEmpty else { throw RemoteTransferError.ambiguousNames }
                var names = Set<String>()
                for entry in entries {
                    try RemotePath.validateName(entry.name)
                    guard names.insert(entry.name).inserted else { throw SFTPConnectionError.invalidRemoteName }
                    try await walk(RemotePath.child(path, entry.name), relative: RemotePath.child(relative, entry.name), depth: depth + 1, listed: entry)
                }
            }
        }
        for path in paths { try await walk(path, relative: RemotePath.name(path), depth: 0) }
        return items
    }

    private func directoryPaths(_ plan: [Item]) -> Set<Data> {
        Set(plan.filter { $0.info.isDirectory }.map { Data($0.path.utf8) })
    }

    private func validateAncestors(of item: Item, directories: Set<Data>, _ service: any RemoteTransferService) async throws {
        var parent = RemotePath.parent(item.path)
        while directories.contains(Data(parent.utf8)) {
            guard try await service.stat(parent)?.isDirectory == true else { throw RemoteTransferError.unsupportedEntry(parent) }
            let next = RemotePath.parent(parent)
            if next == parent { break }
            parent = next
        }
    }

    /// Deletes a planned tree, children first. Used by F8 on a server and by F6 from a server.
    /// A file that changed after its plan, even between the replan below and its own removal, is
    /// kept and the deletion stops with `changedDuringDeletion` (#235). For F8 that is the only
    /// change: such a file was deleted before; now it stays, with the folders that contain it.
    func delete(_ plan: [Item]) async throws {
        let service = operationService()
        // Replan before the first mutation; a changed tree needs a new confirmation.
        let roots = plan.filter { !$0.relative.unicodeScalars.contains("/") }.map(\.path)
        let current = try await remoteTree(roots, forDeletion: true, service)
        guard current.elementsEqual(plan, by: { $0.path.utf8.elementsEqual($1.path.utf8) }), current.map(\.info) == plan.map(\.info) else {
            throw FileManagerError.itemChangedSinceOperation(URL(fileURLWithPath: roots.first ?? "/"))
        }
        let directories = directoryPaths(plan)
        for item in plan.reversed() {
            try Task.checkCancellation()
            try await validateAncestors(of: item, directories: directories, service)
            // lstat again: a directory replaced by a link must never be followed.
            guard let now = try await service.stat(item.path), now.isDirectory == item.info.isDirectory else {
                throw RemoteTransferError.unsupportedEntry(item.path)
            }
            // A folder's own time changes as its children go, so only its type is compared. The
            // loop stops at the first changed file: the folders above it come later in this order
            // and are never attempted, so they stay with it and only the file is reported.
            if !item.info.isDirectory, !now.isUnchanged(fromPlanned: item.info) {
                throw RemoteTransferError.changedDuringDeletion(item.path)
            }
            // A service that reads the file again before removing it compares that read too (#249).
            try await service.remove(item.path, directory: item.info.isDirectory,
                                     expected: item.info.isDirectory ? nil : item.info)
        }
    }

    func copy(_ request: RemoteCopyRequest, runner: any FileOperationRunning,
              progress: @escaping @Sendable (FileOperationProgress) -> Void,
              conflict: @escaping RemoteConflictResolver) async throws -> [CopyItemResult] {
        if !RemotePath.ambiguousNames(request.paths.map(\.lastPathComponent)).isEmpty {
            throw RemoteTransferError.ambiguousNames
        }
        if request.isMove { return try await move(request, runner: runner, progress: progress, conflict: conflict) }
        if request.uploading {
            var siblings: [String: [String]]?
            return try await upload(request, progress: progress, conflict: conflict, operationService(), siblings: &siblings)
        }
        return try await download(request, runner: runner, recordsUndo: true, progress: progress, conflict: conflict,
                                  operationService()).results
    }

    private static func fileBytes(_ items: [Item]) -> Int64 {
        items.reduce(Int64(0)) { $0 + ($1.info.isRegularFile ? max(0, $1.info.size ?? 0) : 0) }
    }

    /// The same kind of item and, for a file, the same size.
    private static func matches(_ found: RemoteEntry, _ expected: RemoteEntry) -> Bool {
        found.isDirectory == expected.isDirectory
            && (expected.isDirectory || (found.isRegularFile && expected.isRegularFile && found.size == expected.size))
    }

    /// F6 to or from a server (#218). One top-level item at a time is copied exactly as `copy` does,
    /// checked in its destination, and only then deleted from its source, so every file stays in at
    /// least one of the two places. Cancellation stops before or during an item's transfer, never
    /// during the check and deletion that follow its publication.
    private func move(_ request: RemoteCopyRequest, runner: any FileOperationRunning,
                      progress: @escaping @Sendable (FileOperationProgress) -> Void,
                      conflict: @escaping RemoteConflictResolver) async throws -> [CopyItemResult] {
        var results: [CopyItemResult] = []
        var siblings: [String: [String]]?
        var timesNotKept = false
        defer { modificationTimesNotKept = timesNotKept }
        do {
            // Every remote source is planned for deletion before anything is downloaded. `delete`
            // compares this plan with the server again and never follows a link (#44, #190).
            var remotePlans: [[Item]] = []
            var sizes: [(count: Int, bytes: Int64)] = []
            for path in request.paths {
                try Task.checkCancellation()
                if request.uploading {
                    let tree = try localTree(path)
                    sizes.append((tree.count, Self.fileBytes(tree)))
                } else {
                    let plan = try await remoteTree([path.path], forDeletion: true)
                    // A selected link would be downloaded as its target file, whose size an FTP
                    // server does not report. The move refuses it before anything changes.
                    if plan.first?.info.isSymbolicLink == true { throw RemoteTransferError.linkNotMoved(path.lastPathComponent) }
                    // A copy refuses a link or special file inside a tree before it changes anything.
                    if let entry = plan.first(where: { !$0.info.isDirectory && !$0.info.isRegularFile }) {
                        throw RemoteTransferError.unsupportedEntry(entry.path)
                    }
                    remotePlans.append(plan)
                    sizes.append((plan.count, Self.fileBytes(plan)))
                }
            }
            let total = sizes.reduce((count: 0, bytes: Int64(0))) { ($0.count + $1.count, $0.bytes + $1.bytes) }
            // Apply to All carries over from one top-level item to the next, as in a copy.
            let remembered = RememberedConflictDecision()
            let resolve: RemoteConflictResolver = { info in
                if let decision = remembered.value { return decision }
                let decision = await conflict(info)
                if decision.applyToRemaining { remembered.value = decision }
                return decision
            }
            var done = (count: 0, bytes: Int64(0))
            for index in request.paths.indices {
                try Task.checkCancellation()
                let source = request.paths[index]
                let offset = done
                let report: @Sendable (FileOperationProgress) -> Void = { value in
                    progress(FileOperationProgress(kind: .move, completed: offset.count + value.completed, total: total.count,
                        completedBytes: offset.bytes + (value.completedBytes ?? 0), totalBytes: total.bytes))
                }
                // A local source is recorded as the transfer reads it. Only an unchanged tree is deleted.
                var localSource: PermanentDeletionSnapshot?
                var uploadedTree: [Item] = []
                if request.uploading {
                    localSource = try PermanentFileDeletion.captureSnapshot(root: source.deletingLastPathComponent(), sources: [source])
                    uploadedTree = try localTree(source)
                }
                var copied: [CopyItemResult] = []
                var downloadPlan: [Item] = []
                var interruption: Error?
                do {
                    if request.uploading {
                        copied = try await upload(request.copyRequest(forItemAt: index), progress: report, conflict: resolve, operationService(), siblings: &siblings)
                    } else {
                        // The server source is deleted below, so an Undo would remove the only copy (#234).
                        (copied, downloadPlan) = try await download(request.copyRequest(forItemAt: index), runner: runner,
                                                                    recordsUndo: false, progress: report, conflict: resolve,
                                                                    operationService())
                    }
                } catch let failure as RemoteCopyExecutionFailure where !failure.results.isEmpty {
                    // Cancelled after the upload published the item: it is finished like any other.
                    copied = failure.results
                    interruption = failure
                }
                if request.uploading { timesNotKept = timesNotKept || modificationTimesNotKept }
                done = (offset.count + sizes[index].count, offset.bytes + sizes[index].bytes)
                guard let published = copied.first, published.outcome != .skipped else {
                    // A skipped item stays in its source.
                    results += copied
                    if let interruption { throw interruption }
                    continue
                }
                let remotePlan = request.uploading ? [] : remotePlans[index]
                let parent = source.deletingLastPathComponent()
                // An unstructured task: a cancellation does not stop the check and deletion halfway.
                let finishing = Task { [self, uploadedTree, downloadPlan, localSource] in
                    if let localSource {
                        try await self.requireRemote(uploadedTree, at: published.destination.path)
                        try PermanentFileDeletion.remove(localSource.targets, from: parent, expectedRootIdentity: localSource.rootIdentity)
                    } else {
                        try Self.requireLocal(downloadPlan, at: published.destination)
                        try await self.delete(remotePlan)
                    }
                }
                do {
                    try await finishing.value
                } catch {
                    // In both places: copied, not moved, also under a new name. A replaced destination stays reported.
                    results.append(published.outcome == .keptBoth
                        ? CopyItemResult(source: published.source, destination: published.destination, outcome: .copied) : published)
                    let reason = (error as? PermanentDeletionFailure)?.cause ?? error.localizedDescription
                    throw RemoteCopyExecutionFailure(
                        message: RemoteTransferError.sourceKept(source.lastPathComponent, reason).localizedDescription, results: results)
                }
                results.append(CopyItemResult(source: published.source, destination: published.destination,
                                              outcome: published.outcome == .copied ? .moved : published.outcome))
                report(FileOperationProgress(kind: .move, completed: sizes[index].count, total: sizes[index].count,
                                             completedBytes: sizes[index].bytes, totalBytes: sizes[index].bytes))
                if let interruption { throw interruption }
            }
            return results
        } catch let failure as RemoteCopyExecutionFailure {
            throw RemoteCopyExecutionFailure(message: failure.message, results: results, wasCancelled: failure.wasCancelled)
        } catch {
            let unsafeRollback = (error as? LocalCopyExecutionFailure).map { $0.disposition != .clean } ?? false
            let cancelled = !unsafeRollback
                && (Task.isCancelled || error is CancellationError || (error as? FTPConnectionError) == .cancelled)
            throw RemoteCopyExecutionFailure(message: cancelled ? L10n.string("transfers.cancelled") : error.localizedDescription,
                                             results: results, wasCancelled: cancelled)
        }
    }

    /// Every item of an uploaded tree is on the server under `path`, each file with its size.
    private func requireRemote(_ tree: [Item], at path: String) async throws {
        // A deletion plan does not follow links, so a link cannot stand in for a file.
        let found = try await remoteTree([path], forDeletion: true)
        let infos = Dictionary(found.map { (Data($0.suffixAfterRoot.utf8), $0.info) }, uniquingKeysWith: { first, _ in first })
        for item in tree {
            let key = item.relative.isEmpty ? "" : "/" + item.relative
            guard let info = infos[Data(key.utf8)], Self.matches(info, item.info) else {
                throw RemoteTransferError.destinationIncomplete(item.relative.isEmpty ? path : path + "/" + item.relative)
            }
        }
    }

    /// Every item of a downloaded plan is under `destination`, each file with its size.
    private static func requireLocal(_ plan: [Item], at destination: URL) throws {
        for item in plan {
            let local = URL(fileURLWithPath: destination.path + item.suffixAfterRoot)
            guard let info = try? localInfo(local), matches(info, item.info) else {
                throw RemoteTransferError.destinationIncomplete(local.path)
            }
        }
    }

    private func download(_ request: RemoteCopyRequest, runner: any FileOperationRunning, recordsUndo: Bool,
                          progress: @escaping @Sendable (FileOperationProgress) -> Void,
                          conflict: @escaping RemoteConflictResolver, _ service: any RemoteTransferService) async throws -> (results: [CopyItemResult], plan: [Item]) {
        guard request.localIdentities.first?.matches(at: request.target) == true else { throw FileManagerError.itemChangedSinceOperation(request.target) }
        // One value for all files and folders, and before anything is downloaded.
        let quarantine = try service.quarantine.make()
        let plan = try await remoteTree(request.paths.map(\.path), forDeletion: false, service)
        let target = try FileExchange.Directory(request.target, expected: request.localIdentities.first)
        try withExtendedLifetime(target) {
            try quarantine.requireNoReservedNames(in: plan.map(\.relative), on: target.descriptor)
        }
        let total = plan.filter { $0.info.isRegularFile }.reduce(Int64(0)) { $0 + max(0, $1.info.size ?? 0) }
        let stage = request.target.appendingPathComponent(".RangeCommander-remote-" + UUID().uuidString)
        try FileManager.default.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        let stageIdentity = try FileObjectIdentity.capture(at: stage)
        defer { if stageIdentity.matches(at: stage) { try? FileManager.default.removeItem(at: stage) } }
        var completedBytes: Int64 = 0
        let directories = directoryPaths(plan)
        for (index, item) in plan.enumerated() {
            try Task.checkCancellation()
            guard stageIdentity.matches(at: stage) else { throw FileManagerError.itemChangedSinceOperation(stage) }
            try await validateAncestors(of: item, directories: directories, service)
            let local = stage.appendingPathComponent(item.relative)
            if item.info.isDirectory {
                guard try await service.stat(item.path)?.isDirectory == true else { throw RemoteTransferError.unsupportedEntry(item.path) }
                try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
            } else {
                let before = completedBytes
                do {
                    try await NetworkTransferProgress.$current.withValue({ bytes in
                        progress(FileOperationProgress(kind: .copy, completed: index, total: plan.count, completedBytes: before + bytes, totalBytes: total))
                    }) {
                        if item.followsLink { try await service.readLinkedFile(item.path, to: local, quarantine: .fixed(quarantine)) }
                        else { try await service.read(item.path, to: local, quarantine: .fixed(quarantine)) }
                    }
                } catch FileManagerError.writeFailed(let path, let code) where path == local {
                    throw FileManagerError.writeFailed(request.target.appendingPathComponent(item.relative), code)
                }
                let received = try Self.localInfo(local).size ?? 0
                if let expected = item.info.size, received != expected { throw SFTPConnectionError.downloadSizeChanged }
                completedBytes += received
                if let date = item.info.modified { try FileManager.default.setAttributes([.modificationDate: date], ofItemAtPath: local.path) }
            }
            progress(FileOperationProgress(kind: .copy, completed: index + 1, total: plan.count, completedBytes: completedBytes, totalBytes: total))
        }
        try Task.checkCancellation()
        let roots = request.paths.map { stage.appendingPathComponent($0.lastPathComponent) }
        let rootInfos = Dictionary(uniqueKeysWithValues: plan.filter { !$0.relative.unicodeScalars.contains("/") }.map { ($0.relative, $0) })
        let results = try await runner.copyAsync(roots, to: request.target, quarantine: quarantine,
            expectedSourceIdentities: roots.map { try FileObjectIdentity.capture(at: $0) },
            expectedTargetIdentity: request.localIdentities[0], recordsUndo: recordsUndo,
            progress: { _ in }, resolveConflict: { source, destination in
                guard let item = rootInfos[source.lastPathComponent] else { return CopyConflictDecision(choice: .cancel) }
                let info = (try? Self.localInfo(destination)) ?? item.info
                return await conflict(RemoteConflict(source: URL(fileURLWithPath: item.path), destination: destination,
                                                     sourceInfo: item.info, destinationInfo: info))
            })
        return (results.map { result in
            CopyItemResult(source: request.paths.first { $0.lastPathComponent == result.source.lastPathComponent } ?? result.source,
                           destination: result.destination, outcome: result.outcome)
        }, plan)
    }

    private func localTree(_ root: URL) throws -> [Item] {
        var items: [Item] = []
        func walk(_ url: URL, relative: String, depth: Int) throws {
            try Task.checkCancellation()
            try RemotePath.validateName(url.lastPathComponent)
            guard depth < 256, items.count < 100_000 else { throw FTPConnectionError.directoryListingTooLarge }
            let info = try Self.localInfo(url)
            guard info.isDirectory || info.isRegularFile else { throw RemoteTransferError.unsupportedEntry(url.path) }
            items.append(Item(path: url.path, relative: relative, info: info))
            if info.isDirectory {
                let children = try FileManager.default.contentsOfDirectory(at: url, includingPropertiesForKeys: nil)
                guard RemotePath.ambiguousNames(children.map(\.lastPathComponent)).isEmpty else {
                    throw RemoteTransferError.ambiguousNames
                }
                for child in children.sorted(by: { $0.path < $1.path }) {
                    try walk(child, relative: relative.isEmpty ? child.lastPathComponent : relative + "/" + child.lastPathComponent, depth: depth + 1)
                }
            }
        }
        try walk(root, relative: "", depth: 0)
        return items
    }

    private func upload(_ request: RemoteCopyRequest, progress: @escaping @Sendable (FileOperationProgress) -> Void,
                        conflict: @escaping RemoteConflictResolver, _ service: any RemoteTransferService,
                        siblings: inout [String: [String]]?) async throws -> [CopyItemResult] {
        modificationTimesNotKept = false
        modificationTimesConfirmed = true
        for (url, identity) in zip(request.paths, request.localIdentities) where !identity.matches(at: url) { throw FileManagerError.itemChangedSinceOperation(url) }
        let trees = try request.paths.map { try localTree($0) }
        try await service.requireExactLookup()
        if request.validateTargetDirectory, try await service.stat(request.target.path)?.isDirectory != true {
            throw TransferDestinationError.missingDirectory(request.location.displayPath(request.target.path))
        }
        let total = trees.flatMap { $0 }.reduce(Int64(0)) { $0 + ($1.info.isRegularFile ? max(0, $1.info.size ?? 0) : 0) }
        let count = trees.reduce(0) { $0 + $1.count }
        var bytes: Int64 = 0, completed = 0
        var results: [CopyItemResult] = []
        var remainingChoice: CopyConflictDecision?
        do {
            for (root, tree) in zip(request.paths, trees) {
                try Task.checkCancellation()
                let name = request.editedRemoteName ?? root.lastPathComponent
                try RemotePath.validateName(name)
                // One extra parent listing per F5/F6 request, only for non-ASCII roots.
                // Swift groups canonical equivalents while the values retain the server bytes.
                let lookup = request.editedRemoteName == nil && RemotePath.needsSiblingLookup(name)
                if lookup, siblings == nil {
                    siblings = Dictionary(grouping: try await service.siblingNames(request.target.path), by: { $0 })
                }
                let matches = lookup ? siblings?[name] ?? [] : []
                guard matches.count <= 1 else { throw RemoteTransferError.ambiguousNames }
                var target = RemotePath.child(request.target.path, matches.first ?? name)
                let identities = try Dictionary(uniqueKeysWithValues: tree.map { ($0.path, try FileObjectIdentity.capture(at: URL(fileURLWithPath: $0.path))) })
                let sourceInfo = tree[0].info
                var replace = false
                var outcome: CopyItemResult.Outcome = .copied
                if let existing = try await service.stat(target) {
                    let decision: CopyConflictDecision
                    if let remainingChoice { decision = remainingChoice }
                    else { decision = await conflict(RemoteConflict(source: root, destination: try RemotePath.url(target, at: request.location), sourceInfo: sourceInfo, destinationInfo: existing, destinationIsRemote: true)) }
                    if decision.applyToRemaining { remainingChoice = decision }
                    switch decision.choice {
                    case .cancel: throw CancellationError()
                    case .skip:
                        results.append(CopyItemResult(source: root, destination: try RemotePath.url(target, at: request.location), outcome: .skipped))
                        completed += tree.count
                        bytes += tree.reduce(0) { $0 + ($1.info.isRegularFile ? max(0, $1.info.size ?? 0) : 0) }
                        progress(FileOperationProgress(kind: .copy, completed: completed, total: count, completedBytes: bytes, totalBytes: total))
                        continue
                    case .keepBoth:
                        let ext = root.pathExtension
                        let stem = ext.isEmpty ? root.lastPathComponent : root.deletingPathExtension().lastPathComponent
                        var suffix = 2
                        repeat {
                            target = RemotePath.child(request.target.path, stem + " (\(suffix))" + (ext.isEmpty ? "" : "." + ext))
                            suffix += 1
                        } while try await service.stat(target) != nil || (lookup && siblings?[RemotePath.name(target)] != nil)
                        outcome = .keptBoth
                    case .replace:
                        guard sourceInfo.isRegularFile, existing.isRegularFile else { throw RemoteTransferError.directoryReplacement }
                        replace = true; outcome = .replaced
                    }
                }
                // A private staging name prevents a cancelled upload from exposing a
                // half-written destination. No remote unlink on failure: SFTP v3 and FTP
                // do not supply a portable pathname identity for safe delayed cleanup.
                let temporary = RemotePath.child(request.target.path, ".RangeCommander-upload-" + UUID().uuidString)
                // Times a service sets only on the final names, after the rename (#215).
                var publishedTimes: [(relative: String, date: Date)] = []
                do {
                    for item in tree {
                        try Task.checkCancellation()
                        let destination = item.relative.isEmpty ? temporary : temporary + "/" + item.relative
                        let local = URL(fileURLWithPath: item.path)
                        var checkPath = local
                        while checkPath.path == root.path || checkPath.path.isPath(below: root.path) {
                            guard identities[checkPath.path]?.matches(at: checkPath) == true else { throw FileManagerError.itemChangedSinceOperation(checkPath) }
                            if checkPath.path == root.path { break }
                            checkPath.deleteLastPathComponent()
                        }
                        let current = try Self.localInfo(local)
                        guard current.isDirectory == item.info.isDirectory, current.isRegularFile == item.info.isRegularFile else { throw FileManagerError.itemChangedSinceOperation(local) }
                        if item.info.isDirectory {
                            // The local folder's bits, but the owner keeps rwx so the
                            // staged folder can still be filled and renamed.
                            try await service.mkdir(destination, permissions: try Self.localPermissions(local) | 0o700)
                        } else {
                            let before = bytes, done = completed
                            let time = try await NetworkTransferProgress.$current.withValue({ received in
                                progress(FileOperationProgress(kind: .copy, completed: done, total: count, completedBytes: before + received, totalBytes: total))
                            }) {
                                if let mode = request.filePermissions { try await service.write(local, to: destination, permissions: mode) }
                                else { try await service.write(local, to: destination) }
                            }
                            if case .afterPublication(let date) = time {
                                publishedTimes.append((item.relative, date))
                            } else {
                                recordTime(time)
                            }
                            bytes += item.info.size ?? 0
                        }
                        completed += 1
                        progress(FileOperationProgress(kind: .copy, completed: completed, total: count, completedBytes: bytes, totalBytes: total))
                    }
                    try Task.checkCancellation()
                    // One more lookup only when the request asks for it (#236). A service that
                    // reads the target again inside its rename applies the same check there (#250);
                    // what can still change after that last read is not detected.
                    if replace, let check = request.replacedTargetCheck {
                        guard check(try await service.stat(target)) else { throw RemoteTransferError.targetChangedBeforeReplace(temporary) }
                        try Task.checkCancellation()
                    }
                    try await service.rename(temporary, to: target, replace: replace,
                                             accepting: replace ? request.replacedTargetCheck : nil)
                } catch {
                    let cancelled = Task.isCancelled || error is CancellationError || (error as? FTPConnectionError) == .cancelled
                    var failure = RemoteCopyExecutionFailure(message: RemoteTransferError.interruptedUpload(temporary, cancelled ? L10n.string("transfers.cancelled") : error.localizedDescription).localizedDescription, results: results,
                        wasCancelled: cancelled)
                    if case .targetChangedBeforeReplace = error as? RemoteTransferError { failure.keptStagedPath = temporary }
                    throw failure
                }
                results.append(CopyItemResult(source: root, destination: try RemotePath.url(target, at: request.location), outcome: outcome))
                if lookup {
                    let published = RemotePath.name(target)
                    siblings?[published] = [published]
                }
                // The root is published. A time that cannot be set leaves it as it is; a
                // cancellation here is still a cancellation, with this root among the results.
                for (relative, date) in publishedTimes {
                    try Task.checkCancellation()
                    let time = try await service.setModificationTime(date, at: relative.isEmpty ? target : target + "/" + relative)
                    recordTime(time)
                }
            }
        } catch let failure as RemoteCopyExecutionFailure {
            throw failure
        } catch {
            // Planning a later root or its conflict lookup may fail before that
            // root has a staging path. Earlier published roots still belong in history.
            let cancelled = Task.isCancelled || error is CancellationError || (error as? FTPConnectionError) == .cancelled
            throw RemoteCopyExecutionFailure(message: cancelled ? L10n.string("transfers.cancelled") : error.localizedDescription,
                results: results, wasCancelled: cancelled)
        }
        return results
    }
}

/// The conflict decision that the user applied to all remaining items of one move (#218).
private final class RememberedConflictDecision: @unchecked Sendable {
    private let lock = NSLock()
    private var decision: CopyConflictDecision?
    var value: CopyConflictDecision? {
        get { lock.lock(); defer { lock.unlock() }; return decision }
        set { lock.lock(); decision = newValue; lock.unlock() }
    }
}
