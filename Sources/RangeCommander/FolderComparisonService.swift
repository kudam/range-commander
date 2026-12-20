import Darwin
import Foundation
import CryptoKit

enum FolderComparisonSide: String, Sendable {
    case left
    case right
}

struct FolderComparisonSnapshot: Equatable, Sendable {
    let leftTabID: UUID
    let leftRoot: URL
    let rightTabID: UUID
    let rightRoot: URL
    let includeHiddenEntries: Bool
    let compareFileContents: Bool
    let modificationTimeTolerance: TimeInterval

    init(leftTabID: UUID, leftRoot: URL, rightTabID: UUID, rightRoot: URL,
         includeHiddenEntries: Bool = false, compareFileContents: Bool = false,
         modificationTimeTolerance: TimeInterval = FolderComparisonService.defaultModificationTimeTolerance) {
        self.leftTabID = leftTabID
        self.leftRoot = leftRoot.standardizedFileURL
        self.rightTabID = rightTabID
        self.rightRoot = rightRoot.standardizedFileURL
        self.includeHiddenEntries = includeHiddenEntries
        self.compareFileContents = compareFileContents
        self.modificationTimeTolerance = max(0, modificationTimeTolerance)
    }
}

enum FolderComparisonItemType: String, Codable, Equatable, Sendable {
    case file
    case directory
    case symbolicLink
    case other
}

enum FolderComparisonDifferenceKind: String, Equatable, Sendable {
    case onlyLeft
    case onlyRight
    case typeMismatch
    case metadataMismatch
}

struct FolderComparisonEntry: Equatable, Identifiable, Sendable {
    let relativePath: String
    let type: FolderComparisonItemType
    let size: Int64?
    let modified: Date?
    let symbolicLinkTarget: String?
    let fingerprint: FolderComparisonFingerprint
    let contentDigest: String?

    var id: String { relativePath }
}

struct FolderComparisonDifference: Equatable, Identifiable, Sendable {
    let relativePath: String
    let kind: FolderComparisonDifferenceKind
    let left: FolderComparisonEntry?
    let right: FolderComparisonEntry?

    var id: String { relativePath }
}

struct FolderComparisonResult: Equatable, Sendable {
    let snapshot: FolderComparisonSnapshot
    let differences: [FolderComparisonDifference]
    let leftTree: FolderComparisonTreeSnapshot
    let rightTree: FolderComparisonTreeSnapshot

    var onlyLeftCount: Int { differences.filter { $0.kind == .onlyLeft }.count }
    var onlyRightCount: Int { differences.filter { $0.kind == .onlyRight }.count }
    var typeMismatchCount: Int { differences.filter { $0.kind == .typeMismatch }.count }
    var metadataMismatchCount: Int { differences.filter { $0.kind == .metadataMismatch }.count }
}

struct FolderComparisonTreeSnapshot: Equatable, Sendable {
    let rootFingerprint: FolderComparisonFingerprint
    let entries: [String: FolderComparisonEntry]
}

enum FolderComparisonPresentationStatus: Equatable {
    case scanning(FolderComparisonProgress?)
    case requestingPermission(FolderComparisonSide, URL)
    case completed(FolderComparisonResult)
    case failed(FolderComparisonError)
    case cancelled
}

struct FolderComparisonPresentation: Identifiable, Equatable {
    let id: UUID
    let snapshot: FolderComparisonSnapshot
    var status: FolderComparisonPresentationStatus
    var copyFlow: FolderCopyFlowState? = nil
    var copyRelativePath: String? = nil
    var copySelections: [String: FolderCopyDirection]? = nil
    var copyIsUpdate = false
    var copyIsMirror = false
    var copyMirrorConsentGranted = false
    var isStale = false
    /// Identifies one comparison run of this sheet; a re-run gets a new token so a late
    /// update from a cancelled run cannot overwrite it.
    var runID = UUID()

    /// Options may change only after the comparison finished and outside a copy flow in progress.
    var canChangeOptions: Bool {
        switch status {
        case .scanning, .requestingPermission: return false
        case .completed, .failed, .cancelled: break
        }
        switch copyFlow {
        case nil, .completed?, .cancelled?, .failed?: return true
        case .choosingDirection?, .choosingUpdateDirection?, .choosingMirrorDirection?, .scanning?,
             .preview?, .awaitingMirrorConsent?, .queued?: return false
        }
    }
}

enum FolderCopyFlowState: Equatable {
    case choosingDirection
    case choosingUpdateDirection
    case choosingMirrorDirection
    case scanning(FolderCopyDirection)
    case preview(FolderCopyPlan)
    case awaitingMirrorConsent(FolderCopyPlan)
    case queued(Int)
    case completed(Int, Int)
    case cancelled
    case failed(String)
}

struct FolderComparisonProgress: Equatable, Sendable {
    let side: FolderComparisonSide
    let scannedEntries: Int
    let currentRelativePath: String
}

enum FolderComparisonError: LocalizedError, Equatable {
    case unsupportedRoot(URL)
    case missingRoot(URL)
    case notDirectory(URL)
    case permissionRequired(URL)
    case permissionCancelled(URL)
    case enumerationFailed(URL)
    case itemReadFailed(URL)
    case itemChanged(URL)
    case invalidEntry(URL)
    case cancelled

    var localizedMessage: String {
        switch self {
        case .unsupportedRoot(let url): L10n.string("comparison.error.unsupported", url.path)
        case .missingRoot(let url): L10n.string("comparison.error.missing", url.path)
        case .notDirectory(let url): L10n.string("comparison.error.notDirectory", url.path)
        case .permissionRequired(let url), .permissionCancelled(let url):
            L10n.string("comparison.error.permission", url.path)
        case .enumerationFailed(let url), .itemReadFailed(let url), .invalidEntry(let url):
            L10n.string("comparison.error.read", url.path)
        case .itemChanged(let url): L10n.string("comparison.error.changed", url.path)
        case .cancelled: L10n.string("comparison.cancelled")
        }
    }

    var errorDescription: String? { localizedMessage }
}

typealias FolderComparisonPermissionRequester = @MainActor (URL, String) -> FolderAccessResult

struct FolderComparisonFileMetadata: Equatable, Sendable {
    let type: FolderComparisonItemType
    let size: Int64?
    let modified: Date?
    let isHidden: Bool
    let fingerprint: FolderComparisonFingerprint
}

struct FolderComparisonFingerprint: Codable, Equatable, Sendable {
    let device: UInt64
    let inode: UInt64
    let mode: UInt16
    let size: Int64
    let modificationSeconds: Int64
    let modificationNanoseconds: Int64
    let changeSeconds: Int64
    let changeNanoseconds: Int64
}

protocol FolderComparisonReading: Sendable {
    func metadata(at url: URL) throws -> FolderComparisonFileMetadata
    func children(at directoryURL: URL, includeHidden: Bool) throws -> [String]
    func symbolicLinkTarget(at url: URL) throws -> String
}

struct LocalFolderComparisonReader: FolderComparisonReading {
    func metadata(at url: URL) throws -> FolderComparisonFileMetadata {
        var info = Darwin.stat()
        let result = url.path.withCString { Darwin.lstat($0, &info) }
        guard result == 0 else {
            if errno == EACCES || errno == EPERM {
                throw FolderComparisonError.permissionRequired(url.standardizedFileURL)
            }
            if errno == ENOENT || errno == ENOTDIR {
                throw FolderComparisonError.missingRoot(url.standardizedFileURL)
            }
            throw FolderComparisonError.itemReadFailed(url.standardizedFileURL)
        }

        let mode = info.st_mode & S_IFMT
        let type: FolderComparisonItemType
        switch mode {
        case S_IFDIR: type = .directory
        case S_IFREG: type = .file
        case S_IFLNK: type = .symbolicLink
        default: type = .other
        }
        let seconds = Int64(info.st_mtimespec.tv_sec)
        let nanoseconds = Int64(info.st_mtimespec.tv_nsec)
        let changeSeconds = Int64(info.st_ctimespec.tv_sec)
        let changeNanoseconds = Int64(info.st_ctimespec.tv_nsec)
        let fileSize = Int64(info.st_size)
        let modified = Date(timeIntervalSince1970: Double(seconds) + Double(nanoseconds) / 1_000_000_000)
        let hidden = url.lastPathComponent.hasPrefix(".") || (
            type != .symbolicLink
                && ((try? url.resourceValues(forKeys: [.isHiddenKey]).isHidden) ?? false)
        )

        return FolderComparisonFileMetadata(
            type: type,
            size: type == .file || type == .symbolicLink ? fileSize : nil,
            modified: type == .directory ? nil : modified,
            isHidden: hidden,
            fingerprint: FolderComparisonFingerprint(
                device: UInt64(info.st_dev),
                inode: UInt64(info.st_ino),
                mode: UInt16(info.st_mode),
                size: fileSize,
                modificationSeconds: seconds,
                modificationNanoseconds: nanoseconds,
                changeSeconds: changeSeconds,
                changeNanoseconds: changeNanoseconds
            )
        )
    }

    func children(at directoryURL: URL, includeHidden: Bool) throws -> [String] {
        do {
            return try FileManager.default.contentsOfDirectory(
                at: directoryURL,
                includingPropertiesForKeys: nil,
                options: includeHidden ? [] : [.skipsHiddenFiles]
            ).map(\.lastPathComponent).sorted()
        } catch {
            if Self.isPermissionError(error) {
                throw FolderComparisonError.permissionRequired(directoryURL.standardizedFileURL)
            }
            throw FolderComparisonError.enumerationFailed(directoryURL.standardizedFileURL)
        }
    }

    func symbolicLinkTarget(at url: URL) throws -> String {
        do {
            return try FileManager.default.destinationOfSymbolicLink(atPath: url.path)
        } catch {
            if Self.isPermissionError(error) {
                throw FolderComparisonError.permissionRequired(url.standardizedFileURL)
            }
            throw FolderComparisonError.itemReadFailed(url.standardizedFileURL)
        }
    }

    private static func isPermissionError(_ error: Error) -> Bool {
        let value = error as NSError
        return (value.domain == NSPOSIXErrorDomain && (value.code == Int(EACCES) || value.code == Int(EPERM)))
            || (value.domain == NSCocoaErrorDomain && value.code == CocoaError.fileReadNoPermission.rawValue)
    }
}

struct FolderComparisonService: Sendable {
    /// Cross-filesystem mtime tolerance covering APFS nanosecond, HFS+/SMB
    /// 1-second, and FAT/exFAT 2-second timestamp granularity.
    static let defaultModificationTimeTolerance: TimeInterval = 2.0

    private let reader: any FolderComparisonReading

    init(reader: any FolderComparisonReading = LocalFolderComparisonReader()) {
        self.reader = reader
    }

    static func modificationDatesMatch(
        _ lhs: Date?,
        _ rhs: Date?,
        tolerance: TimeInterval = defaultModificationTimeTolerance
    ) -> Bool {
        switch (lhs, rhs) {
        case (nil, nil):
            return true
        case let (left?, right?):
            return abs(left.timeIntervalSince(right)) <= max(0, tolerance)
        default:
            return false
        }
    }

    /// Only checks whether the URL is in the supported local namespace.
    /// Inspecting the filesystem here can make a sandboxed folder look missing
    /// before the user has had a chance to grant access; the scan validates that
    /// each captured root exists and is a directory after the explicit action.
    func canInspectRoot(_ url: URL) -> Bool { url.isFileURL }

    func compare(
        _ snapshot: FolderComparisonSnapshot,
        progress: @escaping @Sendable (FolderComparisonProgress) -> Void = { _ in }
    ) async throws -> FolderComparisonResult {
        guard snapshot.leftRoot.isFileURL, snapshot.rightRoot.isFileURL else {
            throw FolderComparisonError.unsupportedRoot(
                snapshot.leftRoot.isFileURL ? snapshot.rightRoot : snapshot.leftRoot
            )
        }

        let left = FolderComparisonTreeScanner(root: snapshot.leftRoot, side: .left, reader: reader,
            includeHiddenEntries: snapshot.includeHiddenEntries, compareFileContents: snapshot.compareFileContents, progress: progress)
        let right = FolderComparisonTreeScanner(root: snapshot.rightRoot, side: .right, reader: reader,
            includeHiddenEntries: snapshot.includeHiddenEntries, compareFileContents: snapshot.compareFileContents, progress: progress)
        async let leftScan = left.scan()
        async let rightScan = right.scan()
        let leftTree = try await leftScan
        let rightTree = try await rightScan

        async let leftVerify: Void = left.verifyUnchanged()
        async let rightVerify: Void = right.verifyUnchanged()
        try await leftVerify
        try await rightVerify

        let leftEntries = leftTree.entries
        let rightEntries = rightTree.entries
        var differences: [FolderComparisonDifference] = []
        for path in Set(leftEntries.keys).union(rightEntries.keys).sorted() {
            try Task.checkCancellation()
            let leftEntry = leftEntries[path]
            let rightEntry = rightEntries[path]
            guard let leftEntry else {
                differences.append(FolderComparisonDifference(
                    relativePath: path, kind: .onlyRight, left: nil, right: rightEntry
                ))
                continue
            }
            guard let rightEntry else {
                differences.append(FolderComparisonDifference(
                    relativePath: path, kind: .onlyLeft, left: leftEntry, right: nil
                ))
                continue
            }
            guard leftEntry.type == rightEntry.type else {
                differences.append(FolderComparisonDifference(
                    relativePath: path, kind: .typeMismatch, left: leftEntry, right: rightEntry
                ))
                continue
            }
            if leftEntry.type == .directory { continue }

            let matches: Bool
            if leftEntry.type == .symbolicLink {
                matches = leftEntry.symbolicLinkTarget == rightEntry.symbolicLinkTarget
            } else if snapshot.compareFileContents, leftEntry.type == .file {
                matches = leftEntry.contentDigest == rightEntry.contentDigest
            } else {
                matches = leftEntry.size == rightEntry.size
                    && Self.modificationDatesMatch(
                        leftEntry.modified,
                        rightEntry.modified,
                        tolerance: snapshot.modificationTimeTolerance
                    )
            }
            if !matches {
                differences.append(FolderComparisonDifference(
                    relativePath: path, kind: .metadataMismatch, left: leftEntry, right: rightEntry
                ))
            }
        }

        return FolderComparisonResult(
            snapshot: snapshot,
            differences: differences,
            leftTree: leftTree,
            rightTree: rightTree
        )
    }
}

private actor FolderComparisonTreeScanner {
    private struct ItemRecord: Sendable {
        let url: URL
        let relativePath: String
        let metadata: FolderComparisonFileMetadata
        let linkTarget: String?
    }

    private struct DirectoryRecord: Sendable {
        let url: URL
        let relativePath: String
        let childNames: [String]
    }

    private let root: URL
    private let side: FolderComparisonSide
    private let reader: any FolderComparisonReading
    private let includeHiddenEntries: Bool
    private let compareFileContents: Bool
    private let progress: @Sendable (FolderComparisonProgress) -> Void
    private var entries: [String: FolderComparisonEntry] = [:]
    private var items: [ItemRecord] = []
    private var directories: [DirectoryRecord] = []
    private var scannedEntries = 0

    init(
        root: URL,
        side: FolderComparisonSide,
        reader: any FolderComparisonReading,
        includeHiddenEntries: Bool,
        compareFileContents: Bool,
        progress: @escaping @Sendable (FolderComparisonProgress) -> Void
    ) {
        self.root = root
        self.side = side
        self.reader = reader
        self.includeHiddenEntries = includeHiddenEntries
        self.compareFileContents = compareFileContents
        self.progress = progress
    }

    func scan() async throws -> FolderComparisonTreeSnapshot {
        try Task.checkCancellation()
        let rootMetadata = try reader.metadata(at: root)
        guard rootMetadata.type == .directory else {
            throw FolderComparisonError.notDirectory(root)
        }
        items.append(ItemRecord(url: root, relativePath: "", metadata: rootMetadata, linkTarget: nil))
        try await scanDirectory(at: root, relativePath: "")
        return FolderComparisonTreeSnapshot(rootFingerprint: rootMetadata.fingerprint, entries: entries)
    }

    func verifyUnchanged() async throws {
        for record in items {
            try Task.checkCancellation()
            let current: FolderComparisonFileMetadata
            do {
                current = try reader.metadata(at: record.url)
            } catch {
                throw Self.asChangeIfMissing(error, url: record.url)
            }
            guard current == record.metadata else {
                throw FolderComparisonError.itemChanged(record.url.standardizedFileURL)
            }
            if record.metadata.type == .symbolicLink,
               try reader.symbolicLinkTarget(at: record.url) != record.linkTarget {
                throw FolderComparisonError.itemChanged(record.url.standardizedFileURL)
            }
        }

        for record in directories {
            try Task.checkCancellation()
            let currentNames: [String]
            do {
                currentNames = try reader.children(at: record.url, includeHidden: includeHiddenEntries)
            } catch {
                throw Self.asChangeIfMissing(error, url: record.url)
            }
            guard currentNames == record.childNames else {
                throw FolderComparisonError.itemChanged(record.url.standardizedFileURL)
            }
        }
    }

    private func scanDirectory(at directoryURL: URL, relativePath: String) async throws {
        try Task.checkCancellation()
        let childNames: [String]
        do {
            childNames = try reader.children(at: directoryURL, includeHidden: includeHiddenEntries)
        } catch {
            throw Self.asChangeIfMissing(error, url: directoryURL)
        }
        directories.append(DirectoryRecord(url: directoryURL, relativePath: relativePath, childNames: childNames))

        for name in childNames {
            try Task.checkCancellation()
            guard !name.isEmpty, name != ".", name != "..", !name.contains("/") else {
                throw FolderComparisonError.invalidEntry(directoryURL.appendingPathComponent(name))
            }
            let childURL = directoryURL.appendingPathComponent(name, isDirectory: false).standardizedFileURL
            let path = relativePath.isEmpty ? name : relativePath + "/" + name
            let metadata: FolderComparisonFileMetadata
            do {
                metadata = try reader.metadata(at: childURL)
            } catch {
                throw Self.asChangeIfMissing(error, url: childURL)
            }
            guard includeHiddenEntries || !metadata.isHidden else { continue }

            let linkTarget = metadata.type == .symbolicLink
                ? try reader.symbolicLinkTarget(at: childURL)
                : nil
            let digest = compareFileContents && metadata.type == .file
                ? try Self.contentDigest(at: childURL, expected: metadata.fingerprint)
                : nil
            items.append(ItemRecord(url: childURL, relativePath: path, metadata: metadata, linkTarget: linkTarget))
            entries[path] = FolderComparisonEntry(
                relativePath: path,
                type: metadata.type,
                size: metadata.size,
                modified: metadata.modified,
                symbolicLinkTarget: linkTarget,
                fingerprint: metadata.fingerprint,
                contentDigest: digest
            )
            scannedEntries += 1
            progress(FolderComparisonProgress(side: side, scannedEntries: scannedEntries, currentRelativePath: path))
            await Task.yield()

            if metadata.type == .directory {
                try await scanDirectory(at: childURL, relativePath: path)
            }
        }
    }

    private static func asChangeIfMissing(_ error: Error, url: URL) -> Error {
        if let comparisonError = error as? FolderComparisonError,
           case .missingRoot = comparisonError {
            return FolderComparisonError.itemChanged(url.standardizedFileURL)
        }
        return error
    }

    private static func contentDigest(at url: URL, expected: FolderComparisonFingerprint) throws -> String {
        let descriptor = url.path.withCString { open($0, O_RDONLY | O_NOFOLLOW) }
        guard descriptor >= 0 else { throw FolderComparisonError.itemReadFailed(url.standardizedFileURL) }
        defer { close(descriptor) }
        var before = stat()
        guard fstat(descriptor, &before) == 0,
              (before.st_mode & S_IFMT) == S_IFREG,
              FolderCopyService.fingerprint(before) == expected else {
            throw FolderComparisonError.itemChanged(url.standardizedFileURL)
        }

        var hasher = SHA256()
        var buffer = [UInt8](repeating: 0, count: 1024 * 1024)
        while true {
            try Task.checkCancellation()
            let count = read(descriptor, &buffer, buffer.count)
            if count == 0 { break }
            guard count > 0 else { throw FolderComparisonError.itemReadFailed(url.standardizedFileURL) }
            hasher.update(data: Data(buffer[0..<count]))
        }
        var after = stat()
        guard fstat(descriptor, &after) == 0, FolderCopyService.fingerprint(after) == expected else {
            throw FolderComparisonError.itemChanged(url.standardizedFileURL)
        }
        return hasher.finalize().map { String(format: "%02x", $0) }.joined()
    }
}
