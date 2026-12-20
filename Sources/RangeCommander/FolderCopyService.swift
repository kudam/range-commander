import Darwin
import Foundation

enum FolderCopyDirection: String, Equatable, Sendable {
    case leftToRight
    case rightToLeft
}

enum FolderCopySkipReason: String, Equatable, Sendable {
    case folderNotCopied
    case symbolicLinkNotCopied
    case unsupportedItem
    case destinationAlreadyExists
    case destinationParentMissing
    case ambiguousDestinationName
    case notSelected
    case typeMismatch
}

struct FolderCopySkippedItem: Equatable, Identifiable, Sendable {
    let relativePath: String
    let reason: FolderCopySkipReason
    var id: String { relativePath }
}

struct FolderCopyDirectoryIdentity: Codable, Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    let mode: UInt16

    init(fingerprint: FolderComparisonFingerprint) {
        device = fingerprint.device
        inode = fingerprint.inode
        mode = fingerprint.mode
    }
}

struct FolderCopyDirectorySnapshot: Equatable, Sendable {
    let relativePath: String
    let url: URL
    let identity: FolderCopyDirectoryIdentity
}

struct FolderCopyFileSnapshot: Equatable, Sendable {
    let relativePath: String
    let sourceURL: URL
    let destinationURL: URL
    let size: Int64
    let sourceFingerprint: FolderComparisonFingerprint
    let sourceParents: [FolderCopyDirectorySnapshot]
    let destinationParents: [FolderCopyDirectorySnapshot]
    var destinationFingerprint: FolderComparisonFingerprint? = nil
    var direction: FolderCopyDirection? = nil
}

struct FolderCopyDirectoryCreationSnapshot: Equatable, Sendable {
    let relativePath: String
    let sourceURL: URL
    let destinationURL: URL
    let sourceFingerprint: FolderComparisonFingerprint
    let sourceParents: [FolderCopyDirectorySnapshot]
    let destinationParents: [FolderCopyDirectorySnapshot]
    let destinationParentRelativePath: String
}

struct FolderCopyQuarantineSnapshot: Equatable, Sendable {
    let relativePath: String
    let fingerprint: FolderComparisonFingerprint
    let type: FolderComparisonItemType
}

struct FolderCopyPlan: Equatable, Sendable {
    let comparisonSnapshot: FolderComparisonSnapshot
    let leftTreeSnapshot: FolderComparisonTreeSnapshot
    let rightTreeSnapshot: FolderComparisonTreeSnapshot
    let direction: FolderCopyDirection
    let sourceRoot: URL
    let destinationRoot: URL
    let sourceRootIdentity: FolderCopyDirectoryIdentity
    let destinationRootIdentity: FolderCopyDirectoryIdentity
    let files: [FolderCopyFileSnapshot]
    let directories: [FolderCopyDirectoryCreationSnapshot]
    let skipped: [FolderCopySkippedItem]
    var isUpdate: Bool = false
    var isMirror: Bool = false
    var mirrorQuarantines: [FolderCopyQuarantineSnapshot] = []
    /// Finished mirrors' quarantines that this mirror leaves untouched, relative to each root.
    var mirrorRetainedSourcePaths: [String] = []
    var mirrorRetainedDestinationPaths: [String] = []
    var selectedRelativePath: String? = nil
    var selectionDirections: [String: FolderCopyDirection]? = nil

    func selecting(relativePath: String) throws -> FolderCopyPlan {
        let selected = files.filter { $0.relativePath == relativePath }
        guard selected.count == 1 else { throw FolderCopyError.noCopyableFiles }
        var plan = FolderCopyPlan(comparisonSnapshot: comparisonSnapshot, leftTreeSnapshot: leftTreeSnapshot,
            rightTreeSnapshot: rightTreeSnapshot, direction: direction, sourceRoot: sourceRoot,
            destinationRoot: destinationRoot, sourceRootIdentity: sourceRootIdentity,
            destinationRootIdentity: destinationRootIdentity, files: selected, directories: [], skipped: [])
        plan.selectedRelativePath = relativePath
        return plan
    }

    var totalBytes: Int64 { files.reduce(0) { $0 + $1.size } }
    var copiedFileCount: Int { files.count }
    var createdDirectoryCount: Int { directories.count }
    var copiedItemCount: Int { files.count + directories.count + (isMirror ? mirrorQuarantines.count : 0) }
    var mirrorQuarantineCount: Int { mirrorQuarantines.count }
    var operationCount: Int { copiedItemCount }
    var skippedCount: Int { skipped.count }
}

/// Why a mirror cannot run. The plan names it with the first affected path, before consent.
enum FolderMirrorRefusal: Equatable, Sendable {
    case nestedVolume, appFolder, symbolicLink, specialItem, volumeRoot

    var messageKey: String {
        switch self {
        case .nestedVolume: "folderMirror.refusal.nestedVolume"
        case .appFolder: "folderMirror.refusal.appFolder"
        case .symbolicLink: "folderMirror.refusal.symbolicLink"
        case .specialItem: "folderMirror.refusal.specialItem"
        case .volumeRoot: "folderMirror.refusal.volumeRoot"
        }
    }
}

enum FolderCopyError: LocalizedError, Equatable {
    case unsupportedRoots
    case mirrorUnsupported(FolderMirrorRefusal, URL)
    /// The folder at a finished mirror's quarantine path is not that quarantine.
    case mirrorQuarantineChanged(URL)
    /// A finished mirror's quarantine is gone, so its Undo cannot run.
    case mirrorUndoUnavailable(URL)
    case overlappingRoots
    case sourceChanged(URL)
    case destinationChanged(URL)
    case destinationCollision(URL)
    case copyFailed(URL, Int32)
    case planChanged(URL)
    case permissionRequired(URL)
    case unreadable(URL)
    case rollbackFailed(URL)
    case rollbackSystemFailure(URL, String, Int32)
    case noCopyableFiles
    case cancelled

    var localizedMessage: String { message() }

    func message(locale: Locale = .current) -> String {
        switch self {
        case .unsupportedRoots: L10n.string("folderCopy.error.unsupported", locale: locale)
        case .mirrorUnsupported(let reason, let url): L10n.string(reason.messageKey, locale: locale, url.path)
        case .mirrorQuarantineChanged(let url): L10n.string("folderMirror.quarantineChanged", locale: locale, url.path)
        case .mirrorUndoUnavailable(let url): L10n.string("folderMirror.undoUnavailable", locale: locale, url.path)
        case .overlappingRoots: L10n.string("folderCopy.error.overlap", locale: locale)
        case .sourceChanged(let url): L10n.string("folderCopy.error.sourceChanged", locale: locale, url.path)
        case .destinationChanged(let url): L10n.string("folderCopy.error.destinationChanged", locale: locale, url.path)
        case .destinationCollision(let url): L10n.string("folderCopy.error.collision", locale: locale, url.path)
        case .copyFailed(let url, let code): FileManagerError.copyFailed(url, code).message(locale: locale)
        case .planChanged(let url): L10n.string("folderCopy.error.planChanged", locale: locale, url.path)
        case .permissionRequired(let url): L10n.string("folderCopy.error.permission", locale: locale, url.path)
        case .unreadable(let url): L10n.string("folderCopy.error.read", locale: locale, url.path)
        case .rollbackFailed(let url): L10n.string("folderCopy.error.rollback", locale: locale, url.path)
        case .rollbackSystemFailure(let url, let operation, let code):
            L10n.string("folderCopy.error.rollbackSystem", locale: locale, operation, url.path, code,
                        FileManagerError.reason(code, locale: locale))
        case .noCopyableFiles: L10n.string("folderCopy.error.empty", locale: locale)
        case .cancelled: L10n.string("folderCopy.cancelled", locale: locale)
        }
    }

    var errorDescription: String? { localizedMessage }
}

struct FolderCopyService: Sendable {
    private let reader: any FolderComparisonReading

    init(reader: any FolderComparisonReading = LocalFolderComparisonReader()) {
        self.reader = reader
    }

    static func fingerprint(_ info: stat) -> FolderComparisonFingerprint {
        FolderComparisonFingerprint(
            device: UInt64(info.st_dev),
            inode: UInt64(info.st_ino),
            mode: UInt16(info.st_mode),
            size: Int64(info.st_size),
            modificationSeconds: Int64(info.st_mtimespec.tv_sec),
            modificationNanoseconds: Int64(info.st_mtimespec.tv_nsec),
            changeSeconds: Int64(info.st_ctimespec.tv_sec),
            changeNanoseconds: Int64(info.st_ctimespec.tv_nsec)
        )
    }

    func canPlan(from snapshot: FolderComparisonSnapshot) -> Bool {
        guard snapshot.leftRoot.isFileURL, snapshot.rightRoot.isFileURL else { return false }
        let rawLeft = snapshot.leftRoot.standardizedFileURL.path
        let rawRight = snapshot.rightRoot.standardizedFileURL.path
        if Self.contains(rawLeft, rawRight) || Self.contains(rawRight, rawLeft) { return false }
        let left = Self.canonicalRoot(snapshot.leftRoot)?.path
            ?? snapshot.leftRoot.resolvingSymlinksInPath().standardizedFileURL.path
        let right = Self.canonicalRoot(snapshot.rightRoot)?.path
            ?? snapshot.rightRoot.resolvingSymlinksInPath().standardizedFileURL.path
        return !Self.contains(left, right) && !Self.contains(right, left)
    }

    func makePlan(from result: FolderComparisonResult, direction: FolderCopyDirection) throws -> FolderCopyPlan {
        let snapshot = result.snapshot
        guard snapshot.leftRoot.isFileURL, snapshot.rightRoot.isFileURL else { throw FolderCopyError.unsupportedRoots }
        guard canPlan(from: snapshot) else { throw FolderCopyError.overlappingRoots }
        let isLeftToRight = direction == .leftToRight
        // Resolve system aliases such as /tmp -> /private/tmp after the read-only
        // comparison has already verified that the final root itself is a directory.
        guard let canonicalLeftRoot = Self.canonicalRoot(snapshot.leftRoot),
              let canonicalRightRoot = Self.canonicalRoot(snapshot.rightRoot) else {
            throw FolderCopyError.unreadable(snapshot.leftRoot)
        }
        let sourceRoot = isLeftToRight ? canonicalLeftRoot : canonicalRightRoot
        let destinationRoot = isLeftToRight ? canonicalRightRoot : canonicalLeftRoot
        let sourceTree = isLeftToRight ? result.leftTree : result.rightTree
        let destinationTree = isLeftToRight ? result.rightTree : result.leftTree
        let sourceRootIdentity = FolderCopyDirectoryIdentity(fingerprint: sourceTree.rootFingerprint)
        let destinationRootIdentity = FolderCopyDirectoryIdentity(fingerprint: destinationTree.rootFingerprint)

        var files: [FolderCopyFileSnapshot] = []
        var skipped: [FolderCopySkippedItem] = []
        var sourceOnlyFiles: [(String, FolderComparisonEntry)] = []
        let sourceOnlyKind: FolderComparisonDifferenceKind = isLeftToRight ? .onlyLeft : .onlyRight

        for difference in result.differences {
            let sourceEntry = isLeftToRight ? difference.left : difference.right
            if difference.kind == sourceOnlyKind, let sourceEntry {
                switch sourceEntry.type {
                case .file:
                    sourceOnlyFiles.append((difference.relativePath, sourceEntry))
                case .directory:
                    skipped.append(FolderCopySkippedItem(relativePath: difference.relativePath, reason: .folderNotCopied))
                case .symbolicLink:
                    skipped.append(FolderCopySkippedItem(relativePath: difference.relativePath, reason: .symbolicLinkNotCopied))
                case .other:
                    skipped.append(FolderCopySkippedItem(relativePath: difference.relativePath, reason: .unsupportedItem))
                }
            } else {
                skipped.append(FolderCopySkippedItem(relativePath: difference.relativePath, reason: .destinationAlreadyExists))
            }
        }

        let destinationPathsByFoldedName = Dictionary(grouping: destinationTree.entries.keys, by: Self.foldedPath)
        let sourcePathsByFoldedName = Dictionary(grouping: sourceOnlyFiles.map(\.0), by: Self.foldedPath)
        let ambiguousSourcePaths = Set(sourcePathsByFoldedName.values.filter { $0.count > 1 }.flatMap { $0 })

        for (path, entry) in sourceOnlyFiles {
            if ambiguousSourcePaths.contains(path) {
                skipped.append(FolderCopySkippedItem(relativePath: path, reason: .ambiguousDestinationName))
                continue
            }
            if destinationPathsByFoldedName[Self.foldedPath(path)] != nil {
                skipped.append(FolderCopySkippedItem(relativePath: path, reason: .ambiguousDestinationName))
                continue
            }
            let components = try Self.validatedComponents(path)
            let parentComponents = Array(components.dropLast())
            guard let sourceParents = Self.parentSnapshots(
                components: parentComponents,
                root: sourceRoot,
                entries: sourceTree.entries
            ), let destinationParents = Self.parentSnapshots(
                components: parentComponents,
                root: destinationRoot,
                entries: destinationTree.entries
            ) else {
                skipped.append(FolderCopySkippedItem(relativePath: path, reason: .destinationParentMissing))
                continue
            }
            let sourceURL = sourceRoot.appending(path: path)
            let destinationURL = destinationRoot.appending(path: path)
            if try destinationMetadata(at: destinationURL) != nil {
                skipped.append(FolderCopySkippedItem(relativePath: path, reason: .destinationAlreadyExists))
                continue
            }
            files.append(FolderCopyFileSnapshot(
                relativePath: path,
                sourceURL: sourceURL,
                destinationURL: destinationURL,
                size: entry.size ?? 0,
                sourceFingerprint: entry.fingerprint,
                sourceParents: sourceParents,
                destinationParents: destinationParents
            ))
        }

        return FolderCopyPlan(
            comparisonSnapshot: snapshot,
            leftTreeSnapshot: result.leftTree,
            rightTreeSnapshot: result.rightTree,
            direction: direction,
            sourceRoot: sourceRoot,
            destinationRoot: destinationRoot,
            sourceRootIdentity: sourceRootIdentity,
            destinationRootIdentity: destinationRootIdentity,
            files: files.sorted { $0.relativePath < $1.relativePath },
            directories: [],
            skipped: skipped.sorted { $0.relativePath < $1.relativePath }
        )
    }

    func makeUpdatePlan(from result: FolderComparisonResult, direction: FolderCopyDirection) throws -> FolderCopyPlan {
        let snapshot = result.snapshot
        guard snapshot.leftRoot.isFileURL, snapshot.rightRoot.isFileURL,
              snapshot.includeHiddenEntries, snapshot.compareFileContents else { throw FolderCopyError.unsupportedRoots }
        guard canPlan(from: snapshot) else { throw FolderCopyError.overlappingRoots }
        let leftToRight = direction == .leftToRight
        guard let leftRoot = Self.canonicalRoot(snapshot.leftRoot), let rightRoot = Self.canonicalRoot(snapshot.rightRoot) else {
            throw FolderCopyError.unreadable(snapshot.leftRoot)
        }
        let sourceRoot = leftToRight ? leftRoot : rightRoot
        let destinationRoot = leftToRight ? rightRoot : leftRoot
        let sourceTree = leftToRight ? result.leftTree : result.rightTree
        let destinationTree = leftToRight ? result.rightTree : result.leftTree
        let sourceIdentity = FolderCopyDirectoryIdentity(fingerprint: sourceTree.rootFingerprint)
        let destinationIdentity = FolderCopyDirectoryIdentity(fingerprint: destinationTree.rootFingerprint)
        var skipped: [FolderCopySkippedItem] = []
        var directories: [FolderCopyDirectoryCreationSnapshot] = []
        var plannedDirectories: Set<String> = []
        var files: [FolderCopyFileSnapshot] = []
        let sourceEntries = sourceTree.entries
        let destinationEntries = destinationTree.entries
        let orderedPaths = sourceEntries.keys.sorted { lhs, rhs in
            let leftDepth = lhs.split(separator: "/").count
            let rightDepth = rhs.split(separator: "/").count
            return leftDepth == rightDepth ? lhs < rhs : leftDepth < rightDepth
        }

        for path in orderedPaths {
            guard let source = sourceEntries[path] else { continue }
            let target = destinationEntries[path]
            if source.type == .directory {
                if target?.type == .directory { continue }
                if target != nil {
                    skipped.append(.init(relativePath: path, reason: .typeMismatch))
                    continue
                }
                let components = try Self.validatedComponents(path)
                let parentPath = components.dropLast().joined(separator: "/")
                guard parentPath.isEmpty || plannedDirectories.contains(parentPath) || destinationEntries[parentPath]?.type == .directory else {
                    skipped.append(.init(relativePath: path, reason: .destinationParentMissing)); continue
                }
                guard let sourceParents = Self.parentSnapshots(components: Array(components.dropLast()), root: sourceRoot, entries: sourceEntries) else {
                    skipped.append(.init(relativePath: path, reason: .destinationParentMissing)); continue
                }
                let destinationParents = destinationEntries[parentPath]?.type == .directory
                    ? (Self.parentSnapshots(components: Array(components.dropLast()), root: destinationRoot, entries: destinationEntries) ?? [])
                    : []
                directories.append(.init(relativePath: path, sourceURL: sourceRoot.appending(path: path),
                    destinationURL: destinationRoot.appending(path: path), sourceFingerprint: source.fingerprint,
                    sourceParents: sourceParents, destinationParents: destinationParents,
                    destinationParentRelativePath: parentPath))
                plannedDirectories.insert(path)
                continue
            }
            guard source.type == .file else {
                skipped.append(.init(relativePath: path, reason: source.type == .symbolicLink ? .symbolicLinkNotCopied : .unsupportedItem))
                continue
            }
            if let target, target.type != .file {
                skipped.append(.init(relativePath: path, reason: .typeMismatch)); continue
            }
            guard target == nil || target?.contentDigest != source.contentDigest else { continue }
            let components = try Self.validatedComponents(path)
            let parentComponents = Array(components.dropLast())
            let parentPath = parentComponents.joined(separator: "/")
            guard parentPath.isEmpty || plannedDirectories.contains(parentPath) || destinationEntries[parentPath]?.type == .directory else {
                skipped.append(.init(relativePath: path, reason: .destinationParentMissing)); continue
            }
            guard let sourceParents = Self.parentSnapshots(components: parentComponents, root: sourceRoot, entries: sourceEntries) else {
                skipped.append(.init(relativePath: path, reason: .destinationParentMissing)); continue
            }
            let destinationParents = destinationEntries[parentPath]?.type == .directory
                ? (Self.parentSnapshots(components: parentComponents, root: destinationRoot, entries: destinationEntries) ?? [])
                : []
            files.append(.init(relativePath: path, sourceURL: sourceRoot.appending(path: path),
                destinationURL: destinationRoot.appending(path: path), size: source.size ?? 0,
                sourceFingerprint: source.fingerprint, sourceParents: sourceParents,
                destinationParents: destinationParents, destinationFingerprint: target?.fingerprint))
        }

        return FolderCopyPlan(comparisonSnapshot: snapshot, leftTreeSnapshot: result.leftTree,
            rightTreeSnapshot: result.rightTree, direction: direction, sourceRoot: sourceRoot,
            destinationRoot: destinationRoot, sourceRootIdentity: sourceIdentity,
            destinationRootIdentity: destinationIdentity, files: files.sorted { $0.relativePath < $1.relativePath },
            directories: directories, skipped: skipped.sorted { $0.relativePath < $1.relativePath }, isUpdate: true)
    }

    func makeMirrorPlan(from result: FolderComparisonResult, direction: FolderCopyDirection,
                        journals: FolderMirrorJournalStore? = nil) throws -> FolderCopyPlan {
        let snapshot = result.snapshot
        guard snapshot.includeHiddenEntries, snapshot.compareFileContents,
              snapshot.leftRoot.isFileURL, snapshot.rightRoot.isFileURL else {
            throw FolderCopyError.unsupportedRoots
        }
        guard canPlan(from: snapshot) else { throw FolderCopyError.overlappingRoots }
        let leftToRight = direction == .leftToRight
        let sourceTree = leftToRight ? result.leftTree : result.rightTree
        let destinationTree = leftToRight ? result.rightTree : result.leftTree
        let sourceRoot = Self.canonicalRoot(leftToRight ? snapshot.leftRoot : snapshot.rightRoot)
        let destinationRoot = Self.canonicalRoot(leftToRight ? snapshot.rightRoot : snapshot.leftRoot)
        guard let sourceRoot, let destinationRoot else { throw FolderCopyError.unreadable(snapshot.leftRoot) }
        let sourceIdentity = FolderCopyDirectoryIdentity(fingerprint: sourceTree.rootFingerprint)
        let destinationIdentity = FolderCopyDirectoryIdentity(fingerprint: destinationTree.rootFingerprint)

        // Removed items are renamed into a quarantine beside the destination, so its
        // parent must be another folder on the destination's volume.
        let quarantineParent = FileDropPlanner.physicalSystemAliasURL(destinationRoot.deletingLastPathComponent())
        guard quarantineParent.standardizedFileURL.path != destinationRoot.standardizedFileURL.path else {
            throw FolderCopyError.mirrorUnsupported(.volumeRoot, destinationRoot)
        }
        var parentInfo = stat()
        guard lstat(quarantineParent.path, &parentInfo) == 0 else { throw FolderCopyError.unreadable(quarantineParent) }
        guard UInt64(parentInfo.st_dev) == destinationIdentity.device else {
            throw FolderCopyError.mirrorUnsupported(.volumeRoot, destinationRoot)
        }

        // A finished mirror's quarantine stays where it is: it is neither copied, moved
        // into another quarantine nor a reason to refuse (#188). The store is read only
        // when a tree has such a folder.
        var loadedJournals: FolderMirrorJournalStore??
        let journalStore: () -> FolderMirrorJournalStore? = {
            if loadedJournals == nil { loadedJournals = .some(journals ?? (try? FolderMirrorJournalStore())) }
            return loadedJournals ?? nil
        }
        let retainedSource = Self.retainedQuarantines(in: sourceTree, other: destinationTree, journals: journalStore)
        let retainedDestination = Self.retainedQuarantines(in: destinationTree, other: sourceTree, journals: journalStore)
        let sourceEntries = sourceTree.entries.filter { !Self.isWithin($0.key, retainedSource) }
        let destinationEntries = destinationTree.entries.filter { !Self.isWithin($0.key, retainedDestination) }

        // A complete mirror is only safe when every entry is visible to this
        // manifest and remains on its root volume. The scanner throws on unreadable
        // entries; device checks reject mount points nested below either root.
        // Sorted paths make every refusal name the same, first affected item.
        for (entries, rootDevice, rootURL) in [(sourceEntries, sourceIdentity.device, sourceRoot),
                                               (destinationEntries, destinationIdentity.device, destinationRoot)] {
            for path in entries.keys.sorted() {
                guard entries[path]?.fingerprint.device == rootDevice else {
                    throw FolderCopyError.mirrorUnsupported(.nestedVolume, rootURL.appending(path: path))
                }
                let components = path.split(separator: "/")
                if let index = components.firstIndex(where: { $0.hasPrefix(".range-commander-") }) {
                    throw FolderCopyError.mirrorUnsupported(.appFolder,
                        rootURL.appending(path: components[...index].joined(separator: "/")))
                }
            }
            let collisions = Dictionary(grouping: entries.keys, by: Self.foldedPath).values.contains { $0.count > 1 }
            guard !collisions else { throw FolderCopyError.destinationCollision(rootURL) }
        }

        for path in sourceEntries.keys.sorted() {
            // Mirror publication deliberately has no symlink/special-file writer.
            guard let type = sourceEntries[path]?.type, type != .file, type != .directory else { continue }
            throw FolderCopyError.mirrorUnsupported(type == .symbolicLink ? .symbolicLink : .specialItem,
                                                    sourceRoot.appending(path: path))
        }
        let sourceNames = Dictionary(uniqueKeysWithValues: Dictionary(grouping: sourceEntries.keys, by: Self.foldedPath)
            .compactMap { folded, paths in paths.count == 1 ? (folded, paths[0]) : nil })
        let destinationNames = Dictionary(uniqueKeysWithValues: Dictionary(grouping: destinationEntries.keys, by: Self.foldedPath)
            .compactMap { folded, paths in paths.count == 1 ? (folded, paths[0]) : nil })
        for (folded, sourcePath) in sourceNames where destinationNames[folded].map({ $0 != sourcePath }) == true {
            throw FolderCopyError.destinationCollision(destinationRoot.appending(path: destinationNames[folded]!))
        }

        var quarantines: [FolderCopyQuarantineSnapshot] = []
        var directories: [FolderCopyDirectoryCreationSnapshot] = []
        var files: [FolderCopyFileSnapshot] = []
        var plannedDirectories: Set<String> = []
        let orderedSourcePaths = sourceEntries.keys.sorted {
            let leftDepth = $0.split(separator: "/").count
            let rightDepth = $1.split(separator: "/").count
            return leftDepth == rightDepth ? $0 < $1 : leftDepth < rightDepth
        }

        for path in orderedSourcePaths {
            guard let source = sourceEntries[path] else { continue }
            let target = destinationEntries[path]
            if let target, target.type != source.type {
                quarantines.append(.init(relativePath: path, fingerprint: target.fingerprint, type: target.type))
            }
            if source.type == .directory {
                if target?.type == .directory { continue }
                let components = try Self.validatedComponents(path)
                let parentComponents = Array(components.dropLast())
                let parentPath = parentComponents.joined(separator: "/")
                guard parentPath.isEmpty || plannedDirectories.contains(parentPath) || sourceEntries[parentPath]?.type == .directory else {
                    throw FolderCopyError.unreadable(sourceRoot.appending(path: path))
                }
                guard let sourceParents = Self.parentSnapshots(components: parentComponents, root: sourceRoot, entries: sourceEntries) else {
                    throw FolderCopyError.unreadable(sourceRoot.appending(path: path))
                }
                let destinationParents = destinationEntries[parentPath]?.type == .directory
                    ? (Self.parentSnapshots(components: parentComponents, root: destinationRoot, entries: destinationEntries) ?? []) : []
                directories.append(.init(relativePath: path, sourceURL: sourceRoot.appending(path: path),
                    destinationURL: destinationRoot.appending(path: path), sourceFingerprint: source.fingerprint,
                    sourceParents: sourceParents, destinationParents: destinationParents,
                    destinationParentRelativePath: parentPath))
                plannedDirectories.insert(path)
                continue
            }
            guard source.type == .file else { throw FolderCopyError.unsupportedRoots }
            if target?.type == .file && target?.contentDigest == source.contentDigest { continue }
            let components = try Self.validatedComponents(path)
            let parentComponents = Array(components.dropLast())
            let parentPath = parentComponents.joined(separator: "/")
            guard parentPath.isEmpty || plannedDirectories.contains(parentPath) || sourceEntries[parentPath]?.type == .directory else {
                throw FolderCopyError.unreadable(sourceRoot.appending(path: path))
            }
            guard let sourceParents = Self.parentSnapshots(components: parentComponents, root: sourceRoot, entries: sourceEntries) else {
                throw FolderCopyError.unreadable(sourceRoot.appending(path: path))
            }
            let destinationParents = destinationEntries[parentPath]?.type == .directory
                ? (Self.parentSnapshots(components: parentComponents, root: destinationRoot, entries: destinationEntries) ?? []) : []
            files.append(.init(relativePath: path, sourceURL: sourceRoot.appending(path: path),
                destinationURL: destinationRoot.appending(path: path), size: source.size ?? 0,
                sourceFingerprint: source.fingerprint, sourceParents: sourceParents,
                destinationParents: destinationParents, destinationFingerprint: nil))
            if let target, target.type == .file {
                quarantines.append(.init(relativePath: path, fingerprint: target.fingerprint, type: target.type))
            }
        }

        // Preserve only maximal destination-only subtrees. Descendants are held
        // inside their parent quarantine, so they are not renamed independently.
        for path in destinationEntries.keys.sorted() where sourceEntries[path] == nil {
            let components = path.unicodeScalars.split(separator: "/").map(String.init)
            let parent = components.dropLast().joined(separator: "/")
            if !parent.isEmpty, sourceEntries[parent] == nil { continue }
            if quarantines.contains(where: { path.isPath(below: $0.relativePath) }) { continue }
            guard let entry = destinationEntries[path] else { continue }
            quarantines.append(.init(relativePath: path, fingerprint: entry.fingerprint, type: entry.type))
        }

        // Type replacements are represented once even if they also form a
        // destination-only subtree.
        var seen = Set<String>()
        quarantines = quarantines.filter { seen.insert($0.relativePath).inserted }
        var plan = FolderCopyPlan(comparisonSnapshot: snapshot, leftTreeSnapshot: result.leftTree,
            rightTreeSnapshot: result.rightTree, direction: direction, sourceRoot: sourceRoot,
            destinationRoot: destinationRoot, sourceRootIdentity: sourceIdentity,
            destinationRootIdentity: destinationIdentity, files: files.sorted { $0.relativePath < $1.relativePath },
            directories: directories, skipped: [], isMirror: true,
            mirrorQuarantines: quarantines.sorted { $0.relativePath < $1.relativePath })
        plan.isUpdate = false
        plan.mirrorRetainedSourcePaths = retainedSource.sorted()
        plan.mirrorRetainedDestinationPaths = retainedDestination.sorted()
        return plan
    }

    /// Folders in `tree` that are finished mirrors' quarantines: a committed record with the
    /// folder's name and identity. Only a path that the other tree lacks can be one.
    private static func retainedQuarantines(in tree: FolderComparisonTreeSnapshot, other: FolderComparisonTreeSnapshot,
                                            journals: () -> FolderMirrorJournalStore?) -> Set<String> {
        var retained = Set<String>()
        for (path, entry) in tree.entries where entry.type == .directory && other.entries[path] == nil {
            let name = (path as NSString).lastPathComponent
            guard name.hasPrefix(FolderMirrorJournalStore.stagingPrefix), let store = journals(),
                  store.isCommittedQuarantine(name: name, identity: FolderCopyDirectoryIdentity(fingerprint: entry.fingerprint))
            else { continue }
            retained.insert(path)
        }
        return retained
    }

    static func isWithin(_ path: String, _ roots: Set<String>) -> Bool {
        !roots.isEmpty && (roots.contains(path) || roots.contains { path.isPath(below: $0) })
    }

    // Selection plans preserve each row's direction. Missing-file bulk plans retain
    // their older conservative behavior; existing files require explicit selection.
    func makePlan(from result: FolderComparisonResult, selections: [String: FolderCopyDirection]) throws -> FolderCopyPlan {
        guard canPlan(from: result.snapshot), !selections.isEmpty else { throw FolderCopyError.noCopyableFiles }
        var plan = try makePlan(from: result, direction: .leftToRight)
        let reverse = try makePlan(from: result, direction: .rightToLeft)
        var files: [FolderCopyFileSnapshot] = []
        var skipped: [FolderCopySkippedItem] = []
        for difference in result.differences {
            let path = difference.relativePath
            guard let direction = selections[path] else {
                skipped.append(.init(relativePath: path, reason: .notSelected)); continue
            }
            let base = direction == .leftToRight ? plan : reverse
            let source = direction == .leftToRight ? difference.left : difference.right
            let target = direction == .leftToRight ? difference.right : difference.left
            guard let source, source.type == .file else {
                skipped.append(.init(relativePath: path, reason: source?.type == .directory ? .folderNotCopied : .unsupportedItem)); continue
            }
            if let target, target.type != .file {
                skipped.append(.init(relativePath: path, reason: .typeMismatch)); continue
            }
            if target == nil {
                if var file = base.files.first(where: { $0.relativePath == path }) {
                    file.direction = direction; files.append(file)
                } else {
                    skipped.append(base.skipped.first(where: { $0.relativePath == path }) ?? .init(relativePath: path, reason: .unsupportedItem))
                }
                continue
            }
            // Only metadata differences between regular files may replace a target.
            guard difference.kind == .metadataMismatch else {
                skipped.append(.init(relativePath: path, reason: .unsupportedItem)); continue
            }
            let sourceTree = direction == .leftToRight ? result.leftTree : result.rightTree
            let targetTree = direction == .leftToRight ? result.rightTree : result.leftTree
            let components = try Self.validatedComponents(path)
            let parents = Array(components.dropLast())
            guard let sourceParents = Self.parentSnapshots(components: parents, root: base.sourceRoot, entries: sourceTree.entries),
                  let destinationParents = Self.parentSnapshots(components: parents, root: base.destinationRoot, entries: targetTree.entries) else {
                skipped.append(.init(relativePath: path, reason: .destinationParentMissing)); continue
            }
            // Case/normalization ambiguity is rejected on either side.
            guard sourceTree.entries.keys.filter({ Self.foldedPath($0) == Self.foldedPath(path) }).count == 1,
                  targetTree.entries.keys.filter({ Self.foldedPath($0) == Self.foldedPath(path) }).count == 1 else {
                skipped.append(.init(relativePath: path, reason: .ambiguousDestinationName)); continue
            }
            files.append(FolderCopyFileSnapshot(relativePath: path, sourceURL: base.sourceRoot.appending(path: path),
                destinationURL: base.destinationRoot.appending(path: path), size: source.size ?? 0,
                sourceFingerprint: source.fingerprint, sourceParents: sourceParents, destinationParents: destinationParents,
                destinationFingerprint: target?.fingerprint, direction: direction))
        }
        plan = FolderCopyPlan(comparisonSnapshot: plan.comparisonSnapshot, leftTreeSnapshot: plan.leftTreeSnapshot,
            rightTreeSnapshot: plan.rightTreeSnapshot, direction: plan.direction, sourceRoot: plan.sourceRoot,
            destinationRoot: plan.destinationRoot, sourceRootIdentity: plan.sourceRootIdentity,
            destinationRootIdentity: plan.destinationRootIdentity, files: files.sorted { $0.relativePath < $1.relativePath },
            directories: [],
            skipped: skipped.sorted { $0.relativePath < $1.relativePath }, selectionDirections: selections)
        return plan
    }

    func validate(_ plan: FolderCopyPlan) throws {
        guard canPlan(from: plan.comparisonSnapshot) else { throw FolderCopyError.overlappingRoots }
        try requireDirectory(plan.sourceRoot, identity: plan.sourceRootIdentity, sourceSide: true)
        try requireDirectory(plan.destinationRoot, identity: plan.destinationRootIdentity, sourceSide: false)

        if plan.isMirror {
            // Mirror validation is based on the complete scanned manifests. The
            // transaction performs a fresh content-hashed comparison immediately
            // before mutation; this fast synchronous gate checks every captured
            // no-follow identity and fails closed on changed or missing entries.
            for (tree, root, isSource) in [
                (plan.leftTreeSnapshot, plan.comparisonSnapshot.leftRoot, plan.direction == .leftToRight),
                (plan.rightTreeSnapshot, plan.comparisonSnapshot.rightRoot, plan.direction == .rightToLeft)
            ] {
                for entry in tree.entries.values {
                    let url = root.appending(path: entry.relativePath)
                    let current = try readMetadata(at: url)
                    guard current.type == entry.type, current.fingerprint == entry.fingerprint else {
                        throw isSource ? FolderCopyError.sourceChanged(url) : FolderCopyError.destinationChanged(url)
                    }
                }
            }
            return
        }

        for directory in plan.directories {
            for parent in directory.sourceParents {
                try requireDirectory(parent.url, identity: parent.identity, sourceSide: true)
            }
            let source = try readMetadata(at: directory.sourceURL)
            guard source.type == .directory, source.fingerprint == directory.sourceFingerprint else {
                throw FolderCopyError.sourceChanged(directory.sourceURL)
            }
            guard try destinationMetadata(at: directory.destinationURL) == nil else {
                throw FolderCopyError.destinationCollision(directory.destinationURL)
            }
        }

        for file in plan.files {
            for directory in file.sourceParents {
                try requireDirectory(directory.url, identity: directory.identity, sourceSide: true)
            }
            for directory in file.destinationParents {
                try requireDirectory(directory.url, identity: directory.identity, sourceSide: false)
            }
            let metadata = try readMetadata(at: file.sourceURL)
            guard metadata.type == .file, (plan.comparisonSnapshot.includeHiddenEntries || !metadata.isHidden),
                  metadata.fingerprint == file.sourceFingerprint else {
                throw FolderCopyError.sourceChanged(file.sourceURL)
            }
            let destination = try destinationMetadata(at: file.destinationURL)
            if let expected = file.destinationFingerprint {
                guard destination?.type == .file, destination?.fingerprint == expected else { throw FolderCopyError.destinationChanged(file.destinationURL) }
            } else if destination != nil { throw FolderCopyError.destinationCollision(file.destinationURL) }
        }
    }

    private func requireDirectory(_ url: URL, identity: FolderCopyDirectoryIdentity, sourceSide: Bool) throws {
        let metadata = try readMetadata(at: url)
        guard metadata.type == .directory, FolderCopyDirectoryIdentity(fingerprint: metadata.fingerprint) == identity else {
            throw sourceSide ? FolderCopyError.sourceChanged(url) : FolderCopyError.destinationChanged(url)
        }
    }

    private func destinationMetadata(at url: URL) throws -> FolderComparisonFileMetadata? {
        do {
            return try reader.metadata(at: url)
        } catch let error as FolderComparisonError {
            if case .missingRoot = error { return nil }
            if case .permissionRequired = error { throw FolderCopyError.permissionRequired(url.standardizedFileURL) }
            throw FolderCopyError.unreadable(url.standardizedFileURL)
        } catch {
            throw FolderCopyError.unreadable(url.standardizedFileURL)
        }
    }

    private func readMetadata(at url: URL) throws -> FolderComparisonFileMetadata {
        do {
            return try reader.metadata(at: url)
        } catch let error as FolderComparisonError {
            if case .permissionRequired = error { throw FolderCopyError.permissionRequired(url.standardizedFileURL) }
            if case .missingRoot = error { throw FolderCopyError.sourceChanged(url.standardizedFileURL) }
            throw FolderCopyError.unreadable(url.standardizedFileURL)
        } catch {
            throw FolderCopyError.unreadable(url.standardizedFileURL)
        }
    }

    private static func parentSnapshots(
        components: [String],
        root: URL,
        entries: [String: FolderComparisonEntry]
    ) -> [FolderCopyDirectorySnapshot]? {
        var snapshots: [FolderCopyDirectorySnapshot] = []
        var path = ""
        for component in components {
            path = path.isEmpty ? component : path + "/" + component
            guard let entry = entries[path], entry.type == .directory else { return nil }
            snapshots.append(FolderCopyDirectorySnapshot(
                relativePath: path,
                url: root.appending(path: path),
                identity: FolderCopyDirectoryIdentity(fingerprint: entry.fingerprint)
            ))
        }
        return snapshots
    }

    private static func validatedComponents(_ path: String) throws -> [String] {
        let components = path.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
        guard !components.isEmpty,
              components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.contains("/") }) else {
            throw FolderCopyError.unsupportedRoots
        }
        return components
    }

    private static func foldedPath(_ path: String) -> String {
        path.precomposedStringWithCanonicalMapping
            .folding(options: [.caseInsensitive, .diacriticInsensitive], locale: Locale(identifier: "en_US_POSIX"))
    }

    private static func contains(_ parent: String, _ child: String) -> Bool {
        child == parent || child.isPath(below: parent)
    }

    static func canonicalRoot(_ url: URL) -> URL? {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        guard url.path.withCString({ realpath($0, &buffer) }) != nil else { return nil }
        let path = String(cString: buffer)
        return URL(fileURLWithPath: path, isDirectory: true)
    }
}
