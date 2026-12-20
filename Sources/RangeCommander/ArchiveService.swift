import Foundation
import Darwin
import LibArchiveBridge

public enum ArchiveFormat: String, CaseIterable, Sendable {
    case zip
    case tar
    case tarGz
    case tarXz
    case sevenZip

    var fileExtension: String {
        switch self {
        case .zip: return "zip"
        case .tar: return "tar"
        case .tarGz: return "tar.gz"
        case .tarXz: return "tar.xz"
        case .sevenZip: return "7z"
        }
    }
}

public enum ArchiveCompressionLevel: String, CaseIterable, Sendable {
    case store
    case fast
    case normal
    case best

    public static func levels(for format: ArchiveFormat) -> [ArchiveCompressionLevel] {
        switch format {
        case .zip, .sevenZip: [.store, .fast, .normal, .best]
        case .tarGz, .tarXz: [.fast, .normal, .best]
        case .tar: []
        }
    }

    /// Plain TAR has no selectable levels; `.normal` is its neutral default.
    func isSupported(for format: ArchiveFormat) -> Bool {
        switch format {
        case .tar: self == .normal
        default: Self.levels(for: format).contains(self)
        }
    }
}

/// A top-level folder created by a completed extraction in the current batch (#223).
public struct ArchiveExtractedFolder: Sendable, Equatable {
    /// Canonical real path of the created folder on disk (resolved without following leaf links).
    public let url: URL
    let identity: FileObjectIdentity

    init(url: URL, identity: FileObjectIdentity) {
        self.url = url
        self.identity = identity
    }
}

public struct ArchiveResult: Sendable, Equatable {
    public let archive: URL
    public let itemCount: Int
    public let createdFolders: [ArchiveExtractedFolder]

    public init(archive: URL, itemCount: Int, createdFolders: [ArchiveExtractedFolder] = []) {
        self.archive = archive
        self.itemCount = itemCount
        self.createdFolders = createdFolders
    }
}

public struct ArchiveTestResult: Sendable, Equatable {
    public let archive: URL
    public let itemCount: Int
    public let bytes: UInt64

    public init(archive: URL, itemCount: Int, bytes: UInt64) {
        self.archive = archive
        self.itemCount = itemCount
        self.bytes = bytes
    }
}

public struct ArchiveProgress: Sendable {
    public let completedItems: Int
    public let totalItems: Int?
    public let operation: Operation
    public var completedBytes: UInt64? = nil
    public var totalBytes: UInt64? = nil

    public enum Operation: Sendable {
        case creating
        case extracting
        case testing
    }
}

public typealias ArchiveProgressHandler = @Sendable (ArchiveProgress) -> Void

/// Where a whole-archive extraction puts the archive's top-level items.
public enum ArchiveExtractionLayout: Sendable, Equatable {
    /// Every top-level item goes straight into the destination folder.
    case asStored
    /// Two or more top-level items go into one new folder named after the archive, see
    /// `ArchiveExtractionNaming.folderName(forArchive:)` (#196). A single top-level item (file, folder
    /// or link) goes straight into the destination folder, as stored. An empty archive creates nothing.
    case ownFolder
    /// Same as `.ownFolder`, additionally picking a Finder-style unique name (`name 2`, `name 3`, ...)
    /// when the own folder collides with a top-level folder created earlier in the same batch (#223).
    case ownFolderInBatch([ArchiveExtractedFolder])
}

enum ArchiveExtractionNaming {
    /// The archive suffixes that `ArchiveIndex.isBrowsableExtension` enters, longest first.
    private static let suffixes = [".tar.lzma", ".tar.bz2", ".tar.gz", ".tar.xz", ".tar.lz", ".tar.z",
                                   ".tbz2", ".tar", ".zip", ".jar", ".tgz", ".txz", ".tbz", ".tlz", ".taz", ".rar", ".7z"]

    /// The archive's name without its archive suffix (any other last extension when it has none of
    /// them), and without leading dots so that the new folder is never hidden. Never empty, never
    /// "." or "..", and never contains "/".
    static func folderName(forArchive archiveName: String) -> String {
        let lowercased = archiveName.lowercased()
        var stem = suffixes.first(where: { lowercased.hasSuffix($0) })
            .map { String(archiveName.dropLast($0.count)) } ?? (archiveName as NSString).deletingPathExtension
        stem = String(stem.drop { $0 == "." }).replacingOccurrences(of: "/", with: ":")
        if stem.isEmpty { stem = String(archiveName.drop { $0 == "." }).replacingOccurrences(of: "/", with: ":") }
        return stem.isEmpty ? L10n.string("archive.create.defaultName") : stem
    }
}

public enum ArchiveServiceError: LocalizedError, Equatable {
    case unsupportedFormat(ArchiveFormat)
    case unsupportedExtension(String)
    case executableUnavailable(String)
    case invalidDestination
    case archiveEntryEscapesDestination(String)
    case archiveContainsLink(String)
    /// A symbolic link whose target is absolute or may lead out of the extracted folder.
    case archiveLinkEscapesDestination(String)
    case destinationCollision(String)
    /// Only for custom move and remove operations. The text is shown as it is.
    case processFailed(String)
    case cleanupFailed(URL)
    case rollbackFailed(URL)
    case cancelled

    // Creating. The last argument is a technical detail, which can be empty.
    case sourceUnavailable(String)
    case sourceItemChanged(String)
    case unsupportedSource(String)
    case invalidSourceName(String)
    case writerUnavailable
    case entryNotArchived(String, String)
    case archiveNotCreated(String, String)
    case temporaryArchiveMissing

    // Extracting. The last argument is a technical detail, which can be empty.
    case archiveUnavailable(String)
    case archiveChanged
    case unreadableArchive(String)
    case unreadableEntry(String, String)
    case entrySizeMismatch(String)
    case stagingUnreadable
    case unexpectedStagingPath

    public var errorDescription: String? { message() }

    func message(locale: Locale = .current) -> String {
        func string(_ key: String, _ argument: String, detail: String = "") -> String {
            L10n.string(key, locale: locale, argument) + (detail.isEmpty ? "" : " (\(detail))")
        }
        return switch self {
        case .unsupportedFormat(let format): string("archive.error.unsupportedOnMac", format.fileExtension)
        case .unsupportedExtension(let extensionName): string("archive.error.unsupportedExtension", extensionName)
        case .executableUnavailable(let path): string("archive.error.executableUnavailable", path)
        case .invalidDestination: L10n.string("archive.error.invalidDestination", locale: locale)
        case .archiveEntryEscapesDestination(let entry): string("archive.error.unsafeEntry", entry)
        case .archiveContainsLink(let entry): string("archive.error.link", entry)
        case .archiveLinkEscapesDestination(let entry): string("archive.error.linkOutside", entry)
        case .destinationCollision(let entry): string("archive.error.destinationCollision", entry)
        case .processFailed(let message): message
        case .cleanupFailed(let url): string("archive.error.cleanup", url.path)
        case .rollbackFailed(let url): string("archive.error.rollback", url.path)
        case .cancelled: L10n.string("archive.error.cancelled", locale: locale)
        case .sourceUnavailable(let path): string("archive.error.sourceUnavailable", path)
        case .sourceItemChanged(let path): string("archive.error.sourceItemChanged", path)
        case .unsupportedSource(let path): string("archive.error.unsupportedSource", path)
        case .invalidSourceName(let folder): string("archive.error.invalidSourceName", folder)
        case .writerUnavailable: L10n.string("archive.error.writerUnavailable", locale: locale)
        case .entryNotArchived(let path, let detail): string("archive.error.entryNotArchived", path, detail: detail)
        case .archiveNotCreated(let path, let detail): string("archive.error.archiveNotCreated", path, detail: detail)
        case .temporaryArchiveMissing: L10n.string("archive.service.temporaryArchiveMissing", locale: locale)
        case .archiveUnavailable(let path): string("archive.error.archiveUnavailable", path)
        case .archiveChanged: L10n.string("archive.error.archiveChanged", locale: locale)
        case .unreadableArchive(let detail):
            L10n.string("archive.error.unreadableArchive", locale: locale) + (detail.isEmpty ? "" : " (\(detail))")
        case .unreadableEntry(let path, let detail): string("archive.error.unreadableEntry", path, detail: detail)
        case .entrySizeMismatch(let path): string("archive.error.entrySizeMismatch", path)
        case .stagingUnreadable: L10n.string("archive.error.stagingRead", locale: locale)
        case .unexpectedStagingPath: L10n.string("archive.error.stagingPath", locale: locale)
        }
    }
}

/// Structured failures specific to read-only archive testing (#221) so callers can
/// distinguish unsupported formats/features from damaged archives and name the first
/// failing member.
public enum ArchiveTestError: LocalizedError, Equatable {
    /// Unrecognized format, raw/empty stream, or an archive feature/method libarchive cannot decode.
    case unsupportedFormat(String)
    /// Damaged archive at archive level (malformed or truncated header/stream).
    case damagedArchive(String)
    /// Damaged member data (CRC/checksum error, truncated/corrupt compressed stream, size mismatch).
    case damagedEntry(path: String, detail: String)
    /// The archive file changed while it was being tested.
    case archiveChanged

    /// Stable English reasons from our own checks. The raw detail stays English; presentation
    /// translates it with `localizedDetail(_:locale:)` (#254).
    static let zipCentralDirectoryDamaged = "ZIP central directory is missing or damaged"
    static let tarHeaderDamaged = "TAR header is damaged"
    /// Also the prefix of the stream-verification details from the C bridge, e.g.
    /// "Compressed data is damaged (CRC mismatch)".
    static let compressedDataDamaged = "Compressed data is damaged"

    /// Translates the reasons above for display; every other detail (from libarchive or zlib) is
    /// returned unchanged. For the C bridge's "Compressed data is damaged (…)" only the prefix is
    /// translated and the parenthesized detail is kept as is.
    static func localizedDetail(_ detail: String, locale: Locale = .current) -> String {
        switch detail {
        case zipCentralDirectoryDamaged:
            return L10n.string("archive.test.error.zipCentralDirectory", locale: locale)
        case tarHeaderDamaged:
            return L10n.string("archive.test.error.tarHeader", locale: locale)
        default:
            guard detail.hasPrefix(compressedDataDamaged) else { return detail }
            let rest = detail.dropFirst(compressedDataDamaged.count)
            guard rest.isEmpty || rest.hasPrefix(" (") else { return detail }
            return L10n.string("archive.test.error.compressedData", locale: locale) + rest
        }
    }

    public var errorDescription: String? { message() }

    func message(locale: Locale = .current) -> String {
        switch self {
        case .unsupportedFormat(let detail):
            let base = L10n.string("archive.test.error.unsupportedFormat", locale: locale)
            return detail.isEmpty ? base : "\(base) (\(detail))"
        case .damagedArchive(let detail):
            let base = L10n.string("archive.test.error.damaged", locale: locale)
            return detail.isEmpty ? base : "\(base) (\(Self.localizedDetail(detail, locale: locale)))"
        case .damagedEntry(let path, let detail):
            let base = L10n.string("archive.test.error.damagedEntry", locale: locale, path)
            return detail.isEmpty ? base : "\(base) (\(detail))"
        case .archiveChanged:
            return L10n.string("archive.test.error.changed", locale: locale)
        }
    }
}

public protocol ArchiveService: Sendable {
    func createArchive(
        _ sources: [URL],
        format: ArchiveFormat,
        level: ArchiveCompressionLevel,
        destination: URL,
        progress: ArchiveProgressHandler?
    ) async throws -> ArchiveResult
    func extractArchive(
        _ archive: URL,
        to destination: URL,
        progress: ArchiveProgressHandler?
    ) async throws -> ArchiveResult
    func extractArchive(
        _ archive: URL,
        to destination: URL,
        layout: ArchiveExtractionLayout,
        progress: ArchiveProgressHandler?
    ) async throws -> ArchiveResult
    func testArchive(
        _ archive: URL,
        progress: ArchiveProgressHandler?
    ) async throws -> ArchiveTestResult
}

public extension ArchiveService {
    func createArchive(
        _ sources: [URL],
        format: ArchiveFormat,
        destination: URL,
        progress: ArchiveProgressHandler?
    ) async throws -> ArchiveResult {
        try await createArchive(sources, format: format, level: .normal, destination: destination, progress: progress)
    }

    func createArchive(_ sources: [URL], format: ArchiveFormat, destination: URL) async throws -> ArchiveResult {
        try await createArchive(sources, format: format, level: .normal, destination: destination, progress: nil)
    }

    func extractArchive(_ archive: URL, to destination: URL) async throws -> ArchiveResult {
        try await extractArchive(archive, to: destination, progress: nil)
    }

    /// Services without their own layout handling extract as stored.
    func extractArchive(_ archive: URL, to destination: URL, layout: ArchiveExtractionLayout,
                        progress: ArchiveProgressHandler?) async throws -> ArchiveResult {
        try await extractArchive(archive, to: destination, progress: progress)
    }

    func testArchive(_ archive: URL) async throws -> ArchiveTestResult {
        try await testArchive(archive, progress: nil)
    }

    /// Services without a custom test implementation delegate to the read-only libarchive verifier.
    func testArchive(_ archive: URL, progress: ArchiveProgressHandler?) async throws -> ArchiveTestResult {
        try await SystemArchiveService().testArchive(archive, progress: progress)
    }
}

typealias ArchiveMoveOperation = (URL, URL) throws -> Void
typealias ArchiveRemoveOperation = (URL) throws -> Void

/// Archive backend using the vendored libarchive reader and writer.
public final class SystemArchiveService: ArchiveService, @unchecked Sendable {
    public typealias ProgressHandler = ArchiveProgressHandler

    private let expansionApproved: Bool
    /// For encrypted ZIP entries, during this one operation only.
    private let password: ArchivePassword?
    private let defaultProgress: ProgressHandler?
    private let fileManager: FileManager
    private let moveItemOperation: ArchiveMoveOperation
    private let removeItemOperation: ArchiveRemoveOperation
    private let quarantineCalls: FileQuarantine.Calls
    /// Reads the next entry of a folder while an archive is created. Tests replace it to inject errors.
    typealias DirectoryReader = @Sendable (UnsafeMutablePointer<DIR>) -> UnsafeMutablePointer<dirent>?
    private let readDirectory: DirectoryReader
    /// Invoked right before compressed stream verification during extraction. Inert in production; tests use it to inject cancellation.
    private let beforeGzipVerification: (@Sendable () -> Void)?
    /// Free bytes of the staging volume during extraction. Tests replace it to simulate a full volume.
    private let availableSpace: ArchiveSafetyPolicy.SpaceReader

    public convenience init(progress: ProgressHandler? = nil, fileManager: FileManager = .default, expansionApproved: Bool = false) {
        self.init(
            progress: progress,
            fileManager: fileManager,
            moveItem: nil,
            removeItem: nil,
            expansionApproved: expansionApproved
        )
    }

    init(
        progress: ProgressHandler? = nil,
        fileManager: FileManager = .default,
        moveItem: ArchiveMoveOperation? = nil,
        removeItem: ArchiveRemoveOperation? = nil,
        expansionApproved: Bool = false,
        quarantineCalls: FileQuarantine.Calls = FileQuarantine.Calls(),
        readDirectory: DirectoryReader? = nil,
        password: ArchivePassword? = nil,
        beforeGzipVerification: (@Sendable () -> Void)? = nil,
        availableSpace: ArchiveSafetyPolicy.SpaceReader? = nil
    ) {
        self.availableSpace = availableSpace ?? { try ArchiveSafetyPolicy.availableBytes($0, at: $1) }
        self.password = password
        self.quarantineCalls = quarantineCalls
        self.readDirectory = readDirectory ?? { readdir($0) }
        self.beforeGzipVerification = beforeGzipVerification
        self.expansionApproved = expansionApproved
        self.defaultProgress = progress
        self.fileManager = fileManager
        self.moveItemOperation = moveItem ?? { source, target in
            try fileManager.moveItem(at: source, to: target)
        }
        self.removeItemOperation = removeItem ?? { url in
            try fileManager.removeItem(at: url)
        }
    }

    public func createArchive(
        _ sources: [URL],
        format: ArchiveFormat,
        level: ArchiveCompressionLevel,
        destination: URL,
        progress: ProgressHandler? = nil
    ) async throws -> ArchiveResult {
        let destination = destination.standardizedFileURL
        var temporaryArchive: URL?
        var published = false
        let reportProgress = progress ?? defaultProgress

        do {
            try checkCancellation()
            guard level.isSupported(for: format) else {
                throw ArchiveServiceError.writerUnavailable
            }
            guard !sources.isEmpty, destination.path != "/" else {
                throw ArchiveServiceError.invalidDestination
            }
            guard !Self.itemExists(destination) else {
                throw ArchiveServiceError.destinationCollision(destination.lastPathComponent)
            }
            try writing(to: destination) { try ensureParentDirectory(for: destination) }
            // A link is archived as a link, so a dangling one is available too.
            if let missing = sources.first(where: { !Self.itemExists($0) }) {
                throw ArchiveServiceError.sourceUnavailable(missing.path)
            }
            reportProgress?(.init(completedItems: 0, totalItems: sources.count, operation: .creating))

            let temporary = temporaryArchiveURL(for: destination, format: format)
            temporaryArchive = temporary
            try writeArchive(sources, format: format, level: level, to: temporary, reportedAs: destination)
            try checkCancellation()
            guard fileManager.fileExists(atPath: temporary.path) else {
                throw ArchiveServiceError.temporaryArchiveMissing
            }
            guard !Self.itemExists(destination) else {
                throw ArchiveServiceError.destinationCollision(destination.lastPathComponent)
            }

            try checkCancellation()
            try writing(to: destination) { try moveItemOperation(temporary, destination) }
            published = true
            try checkCancellation()

            reportProgress?(.init(completedItems: sources.count, totalItems: sources.count, operation: .creating))
            try checkCancellation()
            return ArchiveResult(archive: destination, itemCount: sources.count)
        } catch {
            var rollbackFailure: URL?
            if published {
                if fileManager.fileExists(atPath: destination.path),
                   !fileManager.fileExists(atPath: temporaryArchive?.path ?? "") {
                    do {
                        if let temporaryArchive {
                            try moveItemOperation(destination, temporaryArchive)
                        } else {
                            rollbackFailure = destination
                        }
                    } catch {
                        rollbackFailure = destination
                    }
                } else {
                    rollbackFailure = destination
                }
            }

            var cleanupFailure: URL?
            if let temporaryArchive, fileManager.fileExists(atPath: temporaryArchive.path) {
                do {
                    try removeItemOperation(temporaryArchive)
                } catch {
                    cleanupFailure = temporaryArchive
                }
            }

            if let rollbackFailure {
                throw ArchiveServiceError.rollbackFailed(rollbackFailure)
            }
            if let cleanupFailure {
                throw ArchiveServiceError.cleanupFailed(cleanupFailure)
            }
            if isCancellation(error) {
                throw ArchiveServiceError.cancelled
            }
            throw error
        }
    }

    public func extractArchive(
        _ archive: URL,
        to destination: URL,
        progress: ProgressHandler? = nil
    ) async throws -> ArchiveResult {
        try await extractArchive(archive, to: destination, layout: .asStored, progress: progress)
    }

    public func extractArchive(
        _ archive: URL,
        to destination: URL,
        layout: ArchiveExtractionLayout,
        progress: ProgressHandler? = nil
    ) async throws -> ArchiveResult {
        var destination = destination.standardizedFileURL
        let archive = archive.standardizedFileURL
        var destinationCreated = false
        var staging: URL?
        var moved: [(source: URL, target: URL, snapshot: FileTreeSnapshot?)] = []
        let reportProgress = progress ?? defaultProgress

        do {
            try checkCancellation()
            guard fileManager.fileExists(atPath: archive.path) else {
                throw ArchiveServiceError.archiveUnavailable(archive.path)
            }
            let destinationExisted = fileManager.fileExists(atPath: destination.path)
            destinationCreated = !destinationExisted
            try writing(to: destination) { try ensureDirectory(destination) }
            // #213: a folder opened through a link is used by its real path, resolved once here
            // (as in #186). Nothing below it is ever followed, and every later step works in it.
            // Standardizing keeps only the system's own `/var` and `/tmp` spelling, as before.
            let realFolder = try RealFolder.capture(at: destination)
            destination = realFolder.url.standardizedFileURL

            let format = try format(for: archive)
            reportProgress?(.init(completedItems: 0, totalItems: nil, operation: .extracting))
            try checkCancellation()
            let stagingDirectory = destination.appendingPathComponent(
                ".range-commander-extract-\(UUID().uuidString)",
                isDirectory: true
            )
            staging = stagingDirectory
            try writing(to: destination) { try ensureDirectory(stagingDirectory) }
            guard let cancellation = ArchiveScanCancellation() else {
                throw ArchiveBrowserError.readerUnavailable
            }
            let (entryCount, quarantine, markedItems, links, linksIntoDestination) = try await withTaskCancellationHandler {
                try extractArchiveContents(
                    archive,
                    format: format,
                    to: stagingDirectory,
                    reportedAs: destination,
                    expansionApproved: expansionApproved,
                    cancellation: cancellation
                ) { bytes in
                    reportProgress?(.init(completedItems: 0, totalItems: nil, operation: .extracting, completedBytes: bytes))
                }
            } onCancel: {
                cancellation.cancel()
            }
            reportProgress?(.init(completedItems: 0, totalItems: entryCount, operation: .extracting))
            try checkCancellation()

            let stagedItems = try inspectStagingTree(stagingDirectory, destination: destination, links: links)
            let topLevelNames = Set(stagedItems.map { String($0.relativePath.unicodeScalars.prefix { $0 != "/" }) })
            // The own folder is made inside the staging folder and moved like any other item, so the
            // collision check, quarantine checks and rollback below treat it as the one item to move.
            let batchCreatedFolders: [ArchiveExtractedFolder]? = switch layout {
            case .asStored: nil
            case .ownFolder: []
            case .ownFolderInBatch(let folders): folders
            }
            let wrapper: Wrapper?
            if let batchCreatedFolders, topLevelNames.count > 1 {
                let baseName = ArchiveExtractionNaming.folderName(forArchive: archive.lastPathComponent)
                let folderName = Self.resolvedOwnFolderName(
                    baseName,
                    in: destination,
                    batchCreatedFolders: batchCreatedFolders
                )
                wrapper = try wrapTopLevelItems(
                    topLevelNames,
                    of: stagingDirectory,
                    as: folderName,
                    quarantine: quarantine
                )
            } else {
                wrapper = nil
            }
            let plannedMoves = wrapper.map { [(source: $0.url, target: destination.appendingPathComponent($0.name, isDirectory: true))] }
                ?? topLevelNames.sorted().map { name in
                (
                    source: stagingDirectory.appendingPathComponent(name, isDirectory: false),
                    target: destination.appendingPathComponent(name, isDirectory: false)
                )
            }

            // Preflight every destination before the first move. This makes the
            // common collision case fail with an entirely untouched destination.
            // A link there, even a dangling one, is a collision and is never followed.
            for move in plannedMoves where Self.itemExists(move.target) {
                throw ArchiveServiceError.destinationCollision(move.target.lastPathComponent)
            }
            // In the own folder, a target that the archive does not create leads to nothing there:
            // only another spelling of an extracted name could still be followed.
            try ArchiveLinkPolicy.requireNoLinks(on: linksIntoDestination, in: wrapper?.url ?? destination,
                                                 staging: wrapper?.url ?? stagingDirectory)
            // The resolved folder must still be the one that was resolved before anything moves.
            guard realFolder.identity.matches(at: destination) else { throw ArchiveBrowserError.destinationChanged }
            let folder = try quarantine.map { _ in try FileExchange.Directory(destination, expected: nil) }
            let markedByName = wrapper.map { wrapper in
                [wrapper.name: (wrapper.isMarked ? [""] : []) + markedItems.map { "/" + $0 }]
            } ?? Dictionary(grouping: markedItems) { String($0.unicodeScalars.prefix { $0 != "/" }) }
            // FileManager may move an item to the other Unicode form of its name.
            func movedName(_ target: URL) -> String { FileExchange.name(ofPath: FileExchange.fileSystemPath(target)) }
            if let quarantine, let folder {
                for move in plannedMoves {
                    try quarantine.requireFreeAttributeName(for: movedName(move.target), in: folder)
                }
            }

            var createdFolders: [ArchiveExtractedFolder] = []
            for move in plannedMoves {
                try checkCancellation()
                let name = movedName(move.target)
                if let quarantine, let folder { try quarantine.requireFreeAttributeName(for: name, in: folder) }
                let snapshot = try quarantine.map { _ in try FileTreeSnapshot.capture(at: move.source) }
                let emptyFile = FileExchange.EmptyFile(at: move.source, identity: snapshot?.rootIdentity)
                try writing(to: move.target) { try moveItemOperation(move.source, move.target) }
                moved.append((move.source, move.target, snapshot.map { emptyFile?.snapshot($0, movedTo: move.target) ?? $0 }))
                // A folder this extraction just placed, by its real path and identity (#223).
                if let created = Self.existingDirectory(at: move.target) {
                    createdFolders.append(ArchiveExtractedFolder(url: URL(exactPath: created.path), identity: created.identity))
                }
                // This covers everything in a moved folder too.
                if let quarantine, let folder {
                    let paths = (markedByName[name] ?? []).map { name + String($0.unicodeScalars.drop { $0 != "/" }) }
                    try withExtendedLifetime(folder) { try quarantine.verify(paths, in: folder.descriptor) }
                }
                try checkCancellation()
            }
            try checkCancellation()

            if let cleanupFailure = cleanupItem(stagingDirectory) {
                throw ArchiveServiceError.cleanupFailed(cleanupFailure)
            }
            staging = nil
            reportProgress?(.init(completedItems: entryCount, totalItems: entryCount, operation: .extracting))
            // Staging cleanup is the extraction commit point. No cancellation
            // check may follow it because rollback would target deleted staging.
            return ArchiveResult(archive: archive, itemCount: entryCount, createdFolders: createdFolders)
        } catch {
            var rollbackFailure: URL?
            for move in moved.reversed() {
                // Extracted links may dangle, so existence is checked without following them.
                let targetExists = Self.itemExists(move.target)
                let sourceExists = Self.itemExists(move.source)
                if sourceExists {
                    if targetExists { rollbackFailure = rollbackFailure ?? move.source }
                    continue
                }
                guard targetExists else {
                    rollbackFailure = rollbackFailure ?? move.target
                    continue
                }
                // The hidden folder is removed below, so nothing from another app may return there.
                if let snapshot = move.snapshot, !snapshot.matchesCurrent(at: move.target) {
                    rollbackFailure = rollbackFailure ?? move.target
                    continue
                }
                do {
                    try moveItemOperation(move.target, move.source)
                } catch {
                    rollbackFailure = rollbackFailure ?? move.target
                }
            }

            let cleanupFailure = cleanupExtractionArtifacts(
                staging: staging,
                destination: destination,
                destinationCreated: destinationCreated
            )
            if let rollbackFailure {
                throw ArchiveServiceError.rollbackFailed(rollbackFailure)
            }
            if let cleanupFailure {
                throw ArchiveServiceError.cleanupFailed(cleanupFailure)
            }
            if isCancellation(error) {
                throw ArchiveServiceError.cancelled
            }
            throw error
        }
    }

    /// Verifies every member of `archive` by reading its payload through libarchive without
    /// writing anything to disk (#221).
    public func testArchive(
        _ archive: URL,
        progress: ProgressHandler? = nil
    ) async throws -> ArchiveTestResult {
        let reportProgress = progress ?? defaultProgress
        let archiveURL = archive.standardizedFileURL
        try checkCancellation()
        guard let cancellation = ArchiveScanCancellation() else {
            throw ArchiveBrowserError.readerUnavailable
        }
        let expansionApproved = self.expansionApproved
        let password = self.password
        let worker = Task.detached(priority: .userInitiated) {
            try Self.testArchiveContents(
                archiveURL,
                cancellation: cancellation,
                expansionApproved: expansionApproved,
                password: password,
                onBytes: { bytes in
                    reportProgress?(.init(completedItems: 0, totalItems: nil, operation: .testing, completedBytes: bytes))
                }
            )
        }
        do {
            return try await withTaskCancellationHandler {
                try await worker.value
            } onCancel: {
                cancellation.cancel()
                worker.cancel()
            }
        } catch {
            if isCancellation(error) {
                throw ArchiveServiceError.cancelled
            }
            throw error
        }
    }

    /// Read-only archive verification using the same libarchive reader as extraction
    /// (`ArchiveIndex.openReader` + `rc_archive_reader_next_header` / `rc_archive_reader_read_data`).
    /// Writes nothing to disk (no staging folder, no temp files, no extended attributes).
    ///
    /// Writing-related rules of extraction (unsafe entry paths, links, destination collisions,
    /// free space, quarantine) do not apply to a read-only test: a test reads such members' data
    /// and does not call the archive damaged because of them.
    private static func testArchiveContents(
        _ archiveURL: URL,
        cancellation: ArchiveScanCancellation,
        expansionApproved: Bool,
        password: ArchivePassword?,
        onBytes: (@Sendable (UInt64) -> Void)?
    ) throws -> ArchiveTestResult {
        if Task.isCancelled { cancellation.cancel(); throw ArchiveServiceError.cancelled }
        let startIdentity = try ArchiveIndex.identity(of: archiveURL)
        let sourceFD = archiveURL.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard sourceFD >= 0 else {
            let code = errno
            if code == ELOOP { throw ArchiveBrowserError.notRegularFile }
            throw FileManagerError.readFailed(archiveURL, code)
        }
        defer { Darwin.close(sourceFD) }

        var sourceInfo = stat()
        guard fstat(sourceFD, &sourceInfo) == 0 else { throw FileManagerError.readFailed(archiveURL, errno) }
        guard (sourceInfo.st_mode & S_IFMT) == S_IFREG, sourceInfo.st_size >= 0 else {
            throw ArchiveBrowserError.notRegularFile
        }
        guard ArchiveIndex.identity(from: sourceInfo) == startIdentity else {
            throw ArchiveTestError.archiveChanged
        }
        guard UInt64(sourceInfo.st_size) <= ArchiveIndex.maximumArchiveBytes else {
            throw ArchiveBrowserError.archiveTooLarge
        }

        let reader = ArchiveIndex.openReader(sourceFD, cancellation, password: password)
        guard let reader else { throw ArchiveBrowserError.readerUnavailable }
        defer { rc_archive_reader_close(reader) }

        func readerDetail() -> String {
            rc_archive_reader_error(reader).map(String.init(cString:)) ?? ""
        }

        func classifyFailure(memberPath: String?) -> Error {
            if Task.isCancelled { return ArchiveServiceError.cancelled }
            if let encryption = ArchiveBrowserError.encryptionFailure(of: reader) { return encryption }
            let detail = readerDetail()
            let lower = detail.lowercased()
            if lower.contains("cancel") { return ArchiveServiceError.cancelled }
            if lower.contains("codec is unsupported") { return ArchiveBrowserError.unsupportedCompression }
            if lower.contains("memory limit") { return ArchiveBrowserError.decoderMemoryLimit }
            if lower.contains("input limit") { return ArchiveBrowserError.archiveTooLarge }
            if lower.contains("expanded") { return ArchiveBrowserError.expandedDataLimit }
            if let memberPath, lower.contains("exceeds its declared size") {
                return ArchiveServiceError.entrySizeMismatch(memberPath)
            }
            let hasCompressionFilter = rc_archive_reader_has_compression_filter(reader) != 0
            if lower.contains("not a supported archive format")
                || lower.contains("unrecognized archive format") {
                // When a compression filter (e.g. bzip2, gzip, xz) was already detected, failing
                // to recognize the inner archive format indicates a damaged compressed stream.
                if hasCompressionFilter {
                    return ArchiveTestError.damagedArchive(detail)
                }
                return ArchiveTestError.unsupportedFormat(detail)
            }
            if lower.contains("unsupported") {
                return ArchiveTestError.unsupportedFormat(detail)
            }
            if let memberPath {
                return ArchiveTestError.damagedEntry(path: memberPath, detail: detail)
            }
            return ArchiveTestError.damagedArchive(detail)
        }

        func verifyZipCentralDirectory() throws {
            guard rc_archive_reader_is_zip(reader) != 0 else { return }
            let cdStatus = rc_archive_reader_zip_central_directory_status(reader)
            if cdStatus == Int32(RC_ZIP_CD_MISSING) || cdStatus == Int32(RC_ZIP_CD_INVALID) {
                throw ArchiveTestError.damagedArchive(ArchiveTestError.zipCentralDirectoryDamaged)
            }
        }

        func verifyCompressedStream() throws {
            try Self.verifyCompressedStreamToEnd(
                sourceFD: sourceFD, reader: reader, archiveURL: archiveURL, cancellation: cancellation
            )
        }

        /// True when the (decompressed) content has the POSIX "ustar" magic of a TAR header.
        func startsLikeTARHeader() -> Bool {
            var header = [UInt8](repeating: 0, count: 512)
            let count = rc_raw_stream_read_prefix(sourceFD, cancellation.pointer, &header, header.count)
            guard count >= 262 else { return false }
            return Array(header[257..<262]) == Array("ustar".utf8)
        }

        let bufferSize = 64 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 16)
        defer { buffer.deallocate() }

        var declaredTotal: UInt64 = 0
        var readTotal: UInt64 = 0
        var nextProgressBytes: UInt64 = 1024 * 1024
        var count = 0
        var totalPathScalars = 0
        onBytes?(0)

        while true {
            if Task.isCancelled { cancellation.cancel(); throw ArchiveServiceError.cancelled }
            var pathPointer: UnsafePointer<CChar>?
            var type: Int32 = 0
            var declared: Int64 = 0
            let status = rc_archive_reader_next_header(reader, &pathPointer, &type, &declared, ArchiveIndex.maximumExpandedBytes)
            if status == 0 { break }
            guard status == 1, let pathPointer, declared >= 0 else {
                let failure = classifyFailure(memberPath: nil)
                let unrecognized: String?
                switch failure {
                case ArchiveTestError.damagedArchive(let detail), ArchiveTestError.unsupportedFormat(let detail):
                    let lowered = detail.lowercased()
                    unrecognized = lowered.contains("unrecognized archive format")
                        || lowered.contains("not a supported archive format") ? detail : nil
                default:
                    unrecognized = nil
                }
                if let detail = unrecognized {
                    // No format recognized the content. Under a recognized compression the stream
                    // decides first (this throws when it is damaged). Content that then starts like
                    // a TAR header ("ustar" magic) is a TAR whose first header is damaged; anything
                    // else is intact but not an archive.
                    try verifyCompressedStream()
                    if startsLikeTARHeader() { throw ArchiveTestError.damagedArchive(ArchiveTestError.tarHeaderDamaged) }
                    throw ArchiveTestError.unsupportedFormat(detail)
                }
                throw failure
            }
            count += 1
            if count == 1 {
                try verifyZipCentralDirectory()
            }
            guard count <= ArchiveIndex.maximumEntries else { throw ArchiveBrowserError.tooManyEntries }
            declaredTotal = try ArchiveSafetyPolicy.add(UInt64(declared), to: declaredTotal)
            if !expansionApproved && ArchiveSafetyPolicy.requiresConfirmation(expanded: declaredTotal, archive: UInt64(sourceInfo.st_size)) {
                throw ArchiveBrowserError.expansionConfirmationRequired(declaredTotal)
            }
            let rawPath = String(cString: pathPointer)
            // libarchive decrypts ZIP entries only; encrypted non-ZIP is unsupported.
            if rc_archive_reader_current_is_encrypted(reader) != 0, rc_archive_reader_is_zip(reader) == 0 {
                throw ArchiveBrowserError.encryptionUnsupported
            }
            totalPathScalars += rawPath.unicodeScalars.count
            guard rawPath.unicodeScalars.count <= ArchiveIndex.maximumPathScalars else {
                throw ArchiveBrowserError.pathTooLong(rawPath)
            }
            guard totalPathScalars <= ArchiveIndex.maximumTotalPathScalars else {
                throw ArchiveBrowserError.pathDataLimit
            }

            let isRegular = type == Int32(RC_TAR_ENTRY_REGULAR)
            var copied: UInt64 = 0
            while true {
                if Task.isCancelled { cancellation.cancel(); throw ArchiveServiceError.cancelled }
                let readCount = rc_archive_reader_read_data(reader, buffer, bufferSize, ArchiveIndex.maximumExpandedBytes)
                if readCount == 0 { break }
                guard readCount > 0 else {
                    throw classifyFailure(memberPath: rawPath)
                }
                let amount = UInt64(readCount)
                copied += amount
                if isRegular {
                    guard copied <= UInt64(declared) else { throw ArchiveServiceError.entrySizeMismatch(rawPath) }
                }
                guard copied <= ArchiveIndex.maximumExpandedBytes else { throw ArchiveBrowserError.expandedDataLimit }
                readTotal = try ArchiveSafetyPolicy.add(amount, to: readTotal)
                if readTotal >= nextProgressBytes {
                    nextProgressBytes = readTotal + 1024 * 1024
                    onBytes?(readTotal)
                }
            }
            if isRegular {
                guard copied == UInt64(declared) else { throw ArchiveServiceError.entrySizeMismatch(rawPath) }
            }
        }

        if Task.isCancelled { cancellation.cancel(); throw ArchiveServiceError.cancelled }
        if count == 0 {
            try verifyZipCentralDirectory()
        }
        let hasCompressionFilter = rc_archive_reader_has_compression_filter(reader) != 0
        if let formatName = rc_archive_reader_format_name(reader) {
            let detected = String(cString: formatName).lowercased()
            if detected == "raw" || detected == "raw data" || detected == "empty" {
                if hasCompressionFilter {
                    // The compressed stream is intact (or this throws damaged): its content is not an archive.
                    try verifyCompressedStream()
                    throw ArchiveTestError.unsupportedFormat(String(cString: formatName))
                }
                throw ArchiveTestError.unsupportedFormat(String(cString: formatName))
            }
        } else {
            if hasCompressionFilter {
                try verifyCompressedStream()
                throw ArchiveTestError.unsupportedFormat("")
            }
            throw ArchiveTestError.unsupportedFormat("")
        }
        if hasCompressionFilter {
            try verifyCompressedStream()
        }

        // Verify the archive remained the exact same file throughout the test.
        var endFDInfo = stat()
        guard fstat(sourceFD, &endFDInfo) == 0 else { throw FileManagerError.readFailed(archiveURL, errno) }
        let endPathIdentity: ArchiveIndex.SourceIdentity
        do {
            endPathIdentity = try ArchiveIndex.identity(of: archiveURL)
        } catch ArchiveBrowserError.notRegularFile {
            throw ArchiveTestError.archiveChanged
        }
        guard ArchiveIndex.identity(from: endFDInfo) == startIdentity,
              endPathIdentity == startIdentity else {
            throw ArchiveTestError.archiveChanged
        }

        onBytes?(readTotal)
        return ArchiveTestResult(archive: archiveURL, itemCount: count, bytes: readTotal)
    }

    /// Maximum decompressed byte count allowed during whole-stream verification: allows up to 1 GiB
    /// of TAR/PAX header and block-padding overhead above `maximumExpandedBytes` (matching
    /// `libarchive_bridge.c`'s `finish_gzip_stream` bound).
    private static let maximumVerifiedStreamBytes = ArchiveIndex.maximumExpandedBytes + UInt64(1024 * 1024 * 1024)

    /// Decodes a compressed `sourceFD` to its end, because the TAR reader stops at its end-of-archive
    /// blocks before filters check their trailers. Shared by Test Archive and extraction (#221, #230,
    /// #233): single gzip goes through `verifySingleGzipStream`, any other filter through
    /// `rc_verify_compressed_stream_fd`. Does nothing without a compression filter.
    static func verifyCompressedStreamToEnd(
        sourceFD: Int32,
        reader: OpaquePointer,
        archiveURL: URL,
        cancellation: ArchiveScanCancellation,
        beforeVerify: (@Sendable () -> Void)? = nil
    ) throws {
        guard rc_archive_reader_has_compression_filter(reader) != 0 else { return }
        if rc_archive_reader_is_single_gzip_filter(reader) != 0 {
            try Self.verifySingleGzipStream(
                sourceFD: sourceFD,
                reader: reader,
                archiveURL: archiveURL,
                cancellation: cancellation,
                beforeVerify: beforeVerify
            )
            return
        }
        if Task.isCancelled { cancellation.cancel(); throw ArchiveServiceError.cancelled }
        beforeVerify?()
        var verifiedBytes: UInt64 = 0
        var errorBuffer = [CChar](repeating: 0, count: 256)
        let streamStatus = rc_verify_compressed_stream_fd(
            sourceFD,
            cancellation.pointer,
            Self.maximumVerifiedStreamBytes,
            &verifiedBytes,
            &errorBuffer,
            errorBuffer.count
        )
        try Self.throwIfStreamVerifyFailed(streamStatus, errorBuffer: errorBuffer, archiveURL: archiveURL)
    }

    /// Verifies a single-gzip-filter stream on the already-open `sourceFD` from offset 0 through its
    /// gzip CRC32/ISIZE trailer, accepting multi-member streams and trailing zero padding (#221, #230).
    /// Does nothing when `reader` does not use a single gzip filter.
    private static func verifySingleGzipStream(
        sourceFD: Int32,
        reader: OpaquePointer,
        archiveURL: URL,
        cancellation: ArchiveScanCancellation,
        beforeVerify: (@Sendable () -> Void)? = nil
    ) throws {
        guard rc_archive_reader_is_single_gzip_filter(reader) != 0 else { return }
        if Task.isCancelled { cancellation.cancel(); throw ArchiveServiceError.cancelled }
        beforeVerify?()
        var verifiedBytes: UInt64 = 0
        var errorBuffer = [CChar](repeating: 0, count: 256)
        let streamStatus = rc_verify_gzip_stream_fd(
            sourceFD,
            cancellation.pointer,
            maximumVerifiedStreamBytes,
            &verifiedBytes,
            &errorBuffer,
            errorBuffer.count
        )
        try throwIfStreamVerifyFailed(streamStatus, errorBuffer: errorBuffer, archiveURL: archiveURL)
    }

    private static func throwIfStreamVerifyFailed(
        _ streamStatus: Int32,
        errorBuffer: [CChar],
        archiveURL: URL
    ) throws {
        if Task.isCancelled || streamStatus == Int32(RC_STREAM_VERIFY_CANCELLED) {
            throw ArchiveServiceError.cancelled
        }
        switch streamStatus {
        case Int32(RC_STREAM_VERIFY_OK):
            return
        case Int32(RC_STREAM_VERIFY_EXPANDED_LIMIT):
            throw ArchiveBrowserError.expandedDataLimit
        case Int32(RC_STREAM_VERIFY_INPUT_LIMIT):
            throw ArchiveBrowserError.archiveTooLarge
        case Int32(RC_STREAM_VERIFY_IO_ERROR):
            throw FileManagerError.readFailed(archiveURL, EIO)
        default:
            let detail = String(cString: errorBuffer)
            throw ArchiveTestError.damagedArchive(detail.isEmpty ? ArchiveTestError.compressedDataDamaged : detail)
        }
    }

    /// Checks the path by scalars, as the file system reads it: a slash followed by a combining mark
    /// is one Swift Character, but still a separator for `openat` (#271).
    public static func validateEntryPath(_ entry: String) throws {
        let scalars = entry.unicodeScalars
        let isSeparator = { (scalar: Unicode.Scalar) in scalar == "/" || scalar == "\\" }
        guard let first = scalars.first, !isSeparator(first), first != "~",
              !scalars.split(whereSeparator: isSeparator).contains(where: { $0.elementsEqual("..".unicodeScalars) }) else {
            throw ArchiveServiceError.archiveEntryEscapesDestination(entry)
        }
    }

    /// The components of an archive path, split at the slash scalar as `openat` and `mkdirat` split
    /// it at the slash byte (#271). Empty components are kept, so that callers can refuse them.
    static func entryComponents(_ path: String) -> [String] {
        path.unicodeScalars.split(separator: "/", omittingEmptySubsequences: false).map(String.init)
    }

    private func format(for archive: URL) throws -> ArchiveFormat {
        let name = archive.lastPathComponent.lowercased()
        if name.hasSuffix(".tar.gz") || name.hasSuffix(".tgz") { return .tarGz }
        if name.hasSuffix(".tar.xz") || name.hasSuffix(".txz") { return .tarXz }
        if name.hasSuffix(".tar") { return .tar }
        if name.hasSuffix(".zip") { return .zip }
        if name.hasSuffix(".7z") { return .sevenZip }
        return .tar // Reader selection is content-detected; this value only satisfies legacy call sites.
    }

    private struct StagedItem {
        let relativePath: String
        let url: URL
    }

    /// The own folder of an extraction, still in the staging folder.
    private struct Wrapper {
        let url: URL
        /// Its name in the destination folder.
        let name: String
        let isMarked: Bool
    }

    /// Makes a new folder in `staging` and renames the top-level items `names` into it, by the names
    /// that FileManager lists, as the moves to the destination do. These skip the "._name" files in
    /// which exFAT and FAT keep attributes; the volume renames them with their items. The new folder
    /// gets the quarantine of the archive, like its contents.
    private func wrapTopLevelItems(_ names: Set<String>, of staging: URL, as name: String,
                                   quarantine: FileQuarantine?) throws -> Wrapper {
        let stagingFD = FileExchange.OpenFile(open(staging.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        guard stagingFD.descriptor >= 0 else { throw ArchiveServiceError.stagingUnreadable }
        let temporaryName = ".range-commander-folder-\(UUID().uuidString)"
        let reported = URL(exactPath: staging.deletingLastPathComponent().path + "/" + name)
        guard mkdirat(stagingFD.descriptor, temporaryName, 0o777) == 0 else {
            throw FileManagerError.writeFailed(reported, errno)
        }
        let folderFD = FileExchange.OpenFile(openat(stagingFD.descriptor, temporaryName, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        guard folderFD.descriptor >= 0 else {
            throw FileManagerError.failedCheck(errno, at: reported, ArchiveBrowserError.destinationChanged)
        }
        for item in names.sorted() {
            let code = item.withCString {
                renameatx_np(stagingFD.descriptor, $0, folderFD.descriptor, $0, UInt32(RENAME_EXCL)) == 0 ? 0 : errno
            }
            guard code == 0 else { throw FileManagerError.writeFailed(reported, code) }
        }
        let isMarked = try quarantine?.mark(folderFD.descriptor, reported.path) ?? false
        return Wrapper(url: staging.appendingPathComponent(temporaryName, isDirectory: true), name: name, isMarked: isMarked)
    }

    /// `links` are the symbolic links this extraction created, by path, with their checked targets.
    /// Any other link in the staging folder is refused.
    private func inspectStagingTree(_ staging: URL, destination: URL, links: [String: String]) throws -> [StagedItem] {
        let stagingRoot = staging.standardizedFileURL
        let destinationRoot = destination.standardizedFileURL
        guard let enumerator = fileManager.enumerator(
            at: stagingRoot,
            includingPropertiesForKeys: [.isDirectoryKey, .isSymbolicLinkKey],
            options: []
        ) else {
            throw ArchiveServiceError.stagingUnreadable
        }

        var items: [StagedItem] = []
        var foundLinks = 0
        while let url = enumerator.nextObject() as? URL {
            // Standardizing drops "/private" only from paths that exist when followed, so a dangling
            // link keeps it. Its folder exists.
            let standardizedURL = url.deletingLastPathComponent().standardizedFileURL
                .appendingPathComponent(url.lastPathComponent, isDirectory: false)
            guard let relativePath = standardizedURL.path.pathBelow(stagingRoot.path) else {
                throw ArchiveServiceError.unexpectedStagingPath
            }
            try Self.validateEntryPath(relativePath)

            let target = destinationRoot.appendingPathComponent(relativePath, isDirectory: false).standardizedFileURL
            guard target.path == destinationRoot.path || target.path.isPath(below: destinationRoot.path) else {
                throw ArchiveServiceError.archiveEntryEscapesDestination(relativePath)
            }
            var info = stat()
            guard lstat(url.path, &info) == 0 else { throw ArchiveServiceError.stagingUnreadable }
            if info.st_mode & S_IFMT == S_IFLNK {
                // String comparison merges the Unicode forms that Foundation may give the path.
                guard let expected = links[relativePath], Self.linkTarget(at: url.path) == Array(expected.utf8) else {
                    throw ArchiveServiceError.unexpectedStagingPath
                }
                foundLinks += 1
            }

            items.append(StagedItem(relativePath: relativePath, url: url))
        }
        guard foundLinks == links.count else { throw ArchiveServiceError.unexpectedStagingPath }
        return items
    }

    /// The target bytes of the link at `path`, or nil.
    private static func linkTarget(at path: String) -> [UInt8]? {
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = buffer.withUnsafeMutableBufferPointer { raw in
            raw.baseAddress!.withMemoryRebound(to: CChar.self, capacity: raw.count) { readlink(path, $0, raw.count) }
        }
        return count >= 0 && count < buffer.count ? Array(buffer.prefix(count)) : nil
    }

    /// Whether anything, a dangling link too, is at `url`. A failed check counts as existing.
    static func itemExists(_ url: URL) -> Bool {
        var info = stat()
        let code = url.path.withCString { lstat($0, &info) == 0 ? 0 : errno }
        return code != ENOENT && code != ENOTDIR
    }

    /// Returns the canonical real path and identity of an existing directory at `url` without
    /// following a symbolic link at `url` itself. Returns `nil` when `url` is missing, unreadable,
    /// or not a directory (including any symbolic link).
    private static func existingDirectory(at url: URL) -> (path: String, identity: FileObjectIdentity)? {
        var info = stat()
        guard url.path.withCString({ lstat($0, &info) }) == 0 else { return nil }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { return nil }
        let identity = FileObjectIdentity(info)
        guard let resolved = url.path.withCString({ realpath($0, nil) }) else { return nil }
        defer { free(resolved) }
        let path = String(cString: resolved)
        guard identity.matches(at: URL(exactPath: path)) else { return nil }
        return (path, identity)
    }

    /// Resolves a batch own-folder collision with a Finder-style numeric suffix (`name 2`, `name 3`, ...)
    /// only when `baseName` in `destination` is still the exact directory created earlier in this same
    /// batch. Pre-existing items and replaced folders keep `baseName` so preflight raises a collision.
    private static func resolvedOwnFolderName(
        _ baseName: String,
        in destination: URL,
        batchCreatedFolders: [ArchiveExtractedFolder]
    ) -> String {
        guard !batchCreatedFolders.isEmpty else { return baseName }
        let initialTarget = destination.appendingPathComponent(baseName, isDirectory: true)
        guard let existing = existingDirectory(at: initialTarget),
              batchCreatedFolders.contains(where: { $0.url.path == existing.path && $0.identity == existing.identity }) else {
            return baseName
        }
        var suffix = 2
        while suffix < Int.max {
            let candidate = "\(baseName) \(suffix)"
            let candidateURL = destination.appendingPathComponent(candidate, isDirectory: true)
            var info = stat()
            let code = candidateURL.path.withCString { lstat($0, &info) == 0 ? 0 : errno }
            if code == ENOENT || code == ENOTDIR {
                return candidate
            }
            // Any error other than an existing item (lstat == 0) cannot be resolved by incrementing.
            if code != 0 {
                return baseName
            }
            suffix += 1
        }
        return baseName
    }

    private func ensureDirectory(_ url: URL) throws {
        if !fileManager.fileExists(atPath: url.path) {
            try fileManager.createDirectory(at: url, withIntermediateDirectories: true)
        }
        var isDirectory: ObjCBool = false
        guard fileManager.fileExists(atPath: url.path, isDirectory: &isDirectory), isDirectory.boolValue else {
            throw ArchiveServiceError.invalidDestination
        }
    }

    /// Foundation could name a hidden item or leave out the path and the cause. The error names
    /// `destination` and the cause instead.
    private func writing(to destination: URL, _ body: () throws -> Void) throws {
        do { try body() } catch let error as CocoaError {
            throw FileManagerError.posixCode(of: error).map { FileManagerError.writeFailed(destination, $0) } ?? error
        }
    }

    private func ensureParentDirectory(for url: URL) throws { try ensureDirectory(url.deletingLastPathComponent()) }

    private func temporaryArchiveURL(for destination: URL, format: ArchiveFormat) -> URL {
        destination.deletingLastPathComponent().appendingPathComponent(
            ".range-commander-archive-\(UUID().uuidString).\(format.fileExtension)",
            isDirectory: false
        )
    }

    private func cleanupItem(_ url: URL) -> URL? {
        guard Self.itemExists(url) else { return nil }
        do {
            try removeItemOperation(url)
            return nil
        } catch {
            return url
        }
    }

    private func cleanupExtractionArtifacts(
        staging: URL?,
        destination: URL,
        destinationCreated: Bool
    ) -> URL? {
        var failure: URL?
        if let staging, let cleanupFailure = cleanupItem(staging) {
            failure = cleanupFailure
        }

        guard destinationCreated, fileManager.fileExists(atPath: destination.path) else {
            return failure
        }

        do {
            let contents = try fileManager.contentsOfDirectory(
                at: destination,
                includingPropertiesForKeys: [],
                options: []
            )
            if contents.isEmpty {
                try removeItemOperation(destination)
            } else if failure == nil {
                // Never remove content that was not created by this operation.
                failure = destination
            }
        } catch {
            if failure == nil { failure = destination }
        }
        return failure
    }

    private func checkCancellation() throws {
        guard !Task.isCancelled else { throw ArchiveServiceError.cancelled }
        do {
            try Task.checkCancellation()
        } catch {
            throw ArchiveServiceError.cancelled
        }
    }

    private func isCancellation(_ error: Error) -> Bool {
        if Task.isCancelled || error is CancellationError {
            return true
        }
        return (error as? ArchiveServiceError) == .cancelled
    }

    private func commonDirectory(for sources: [URL]) throws -> URL {
        let roots = sources.map { source -> URL in
            var isDirectory: ObjCBool = false
            if fileManager.fileExists(atPath: source.path, isDirectory: &isDirectory), isDirectory.boolValue {
                return source.standardizedFileURL.deletingLastPathComponent()
            }
            return source.standardizedFileURL.deletingLastPathComponent()
        }
        let paths = roots.map { $0.pathComponents }
        guard var common = paths.first else { throw ArchiveServiceError.invalidDestination }
        for path in paths.dropFirst() { common = Array(common.prefix(common.enumerated().prefix(while: { path.indices.contains($0.offset) && path[$0.offset] == $0.element }).count)) }
        return URL(fileURLWithPath: common.joined(separator: "/"), isDirectory: true).standardizedFileURL
    }

    /// What the errors of one new archive need. The archive is written under a temporary name.
    private struct ArchiveWriter {
        let pointer: OpaquePointer
        let root: String
        let archive: URL

        func source(_ archivePath: String) -> URL {
            URL(exactPath: (root.hasSuffix("/") ? root : root + "/") + archivePath)
        }

        /// Call it after a failed libarchive call.
        func failure(_ archivePath: String? = nil) -> Error {
            let code = rc_archive_writer_errno(pointer)
            if code != 0 { return FileManagerError.writeFailed(archive, code) }
            // The 7z writer compresses into a temporary file where libarchive creates it (#222).
            let temporaryCode = rc_archive_writer_temporary_errno(pointer)
            if temporaryCode != 0 {
                // libarchive reads $TMPDIR itself, with /tmp as its fallback.
                let folder = getenv("TMPDIR").map { String(cString: $0) }.flatMap { $0.isEmpty ? nil : $0 } ?? "/tmp"
                return FileManagerError.writeFailed(URL(fileURLWithPath: folder, isDirectory: true), temporaryCode)
            }
            let detail = String(cString: rc_archive_writer_error(pointer))
            return archivePath.map { ArchiveServiceError.entryNotArchived(source($0).path, detail) }
                ?? ArchiveServiceError.archiveNotCreated(archive.path, detail)
        }

        /// The item was already found, so it changed if it is missing now.
        func readFailure(_ archivePath: String, _ code: Int32) -> Error {
            let item = source(archivePath)
            return FileManagerError.isFinding(code) ? ArchiveServiceError.sourceItemChanged(item.path)
                : FileManagerError.readFailed(item, code)
        }
    }

    private func writeArchive(_ sources: [URL], format: ArchiveFormat, level: ArchiveCompressionLevel, to temporary: URL, reportedAs destination: URL) throws {
        let descriptor = temporary.path.withCString {
            Darwin.open($0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
        }
        guard descriptor >= 0 else { throw FileManagerError.writeFailed(destination, errno) }
        defer { Darwin.close(descriptor) }
        let writerFormat: Int32 = switch format {
        case .zip: Int32(RC_ARCHIVE_WRITER_FORMAT_ZIP)
        case .tar: Int32(RC_ARCHIVE_WRITER_FORMAT_TAR)
        case .tarGz: Int32(RC_ARCHIVE_WRITER_FORMAT_TAR_GZ)
        case .tarXz: Int32(RC_ARCHIVE_WRITER_FORMAT_TAR_XZ)
        case .sevenZip: Int32(RC_ARCHIVE_WRITER_FORMAT_7ZIP)
        }
        let writerLevel: Int32 = switch level {
        case .store: Int32(RC_ARCHIVE_WRITER_LEVEL_STORE)
        case .fast: Int32(RC_ARCHIVE_WRITER_LEVEL_FAST)
        case .normal: Int32(RC_ARCHIVE_WRITER_LEVEL_NORMAL)
        case .best: Int32(RC_ARCHIVE_WRITER_LEVEL_BEST)
        }
        guard let pointer = rc_archive_writer_open_fd_with_level(descriptor, writerFormat, writerLevel) else {
            throw ArchiveServiceError.writerUnavailable
        }
        defer { rc_archive_writer_close(pointer) }
        let root = try commonDirectory(for: sources).path
        let writer = ArchiveWriter(pointer: pointer, root: root, archive: destination)
        for source in sources {
            try checkCancellation()
            let path = source.standardizedFileURL.path
            // By scalars: a name that starts with a combining mark hides the slash before it (#271).
            guard let relative = path.pathBelow(root) else { throw ArchiveServiceError.invalidDestination }
            let leaf = source.lastPathComponent
            // `standardizedFileURL` rewrites names to Unicode NFD; the archive keeps the item's own name.
            var components = Self.entryComponents(relative)
            guard !components.contains(where: { $0.isEmpty || $0 == ".." }) else {
                throw ArchiveServiceError.archiveEntryEscapesDestination(relative)
            }
            if components.last == leaf { components[components.count - 1] = leaf }
            let archivePath = components.joined(separator: "/")
            let folder = source.deletingLastPathComponent()
            let parent = folder.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            guard parent >= 0 else { throw FileManagerError.readFailed(folder, errno) }
            defer { Darwin.close(parent) }
            var expected = stat()
            let code = leaf.withCString { fstatat(parent, $0, &expected, AT_SYMLINK_NOFOLLOW) == 0 ? 0 : errno }
            guard code == 0 else { throw writer.readFailure(archivePath, code) }
            try writeArchiveEntry(parentFD: parent, name: leaf, archivePath: archivePath, expected: expected, writer: writer)
        }
        try checkCancellation()
        guard rc_archive_writer_finish(pointer) == 0 else { throw writer.failure() }
        guard fsync(descriptor) == 0 else { throw FileManagerError.writeFailed(destination, errno) }
    }

    private func writeArchiveEntry(parentFD: Int32, name: String, archivePath: String, expected: stat, writer: ArchiveWriter) throws {
        try checkCancellation()
        let type = expected.st_mode & S_IFMT
        if type == S_IFLNK { return try writeLinkEntry(parentFD: parentFD, name: name, archivePath: archivePath, expected: expected, writer: writer) }
        guard type == S_IFREG || type == S_IFDIR else {
            throw ArchiveServiceError.unsupportedSource(writer.source(archivePath).path)
        }
        let descriptor = name.withCString {
            Darwin.openat(parentFD, $0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC | (type == S_IFDIR ? O_DIRECTORY : 0))
        }
        guard descriptor >= 0 else { throw writer.readFailure(archivePath, errno) }
        defer { Darwin.close(descriptor) }
        let changed = ArchiveServiceError.sourceItemChanged(writer.source(archivePath).path)
        var before = stat()
        guard fstat(descriptor, &before) == 0 else { throw writer.readFailure(archivePath, errno) }
        guard before.st_dev == expected.st_dev, before.st_ino == expected.st_ino,
              before.st_mode & S_IFMT == type, before.st_size >= 0 else { throw changed }
        let isDirectory = type == S_IFDIR
        let size = isDirectory ? 0 : Int64(before.st_size)
        guard archivePath.withCString({ rc_archive_writer_add_header(writer.pointer, $0, isDirectory ? 1 : 0, size,
                Int32(before.st_mode & 0o777), Int64(before.st_mtimespec.tv_sec), Int64(before.st_mtimespec.tv_nsec)) }) >= 0 else {
            throw writer.failure(archivePath)
        }
        if isDirectory {
            guard rc_archive_writer_finish_entry(writer.pointer) >= 0 else { throw writer.failure(archivePath) }
            let duplicate = dup(descriptor)
            guard duplicate >= 0, let directory = fdopendir(duplicate) else {
                let code = errno
                if duplicate >= 0 { Darwin.close(duplicate) }
                throw writer.readFailure(archivePath, code)
            }
            defer { closedir(directory) }
            while true {
                // Only errno tells a failed read from the end of the folder. Writing an entry changes it.
                errno = 0
                guard let child = readDirectory(directory) else {
                    let code = errno
                    if code != 0 { throw FileManagerError.readFailed(writer.source(archivePath), code) }
                    break
                }
                let childName = withUnsafePointer(to: &child.pointee.d_name) {
                    $0.withMemoryRebound(to: CChar.self, capacity: Int(NAME_MAX) + 1) { String(validatingUTF8: $0) }
                }
                guard let childBytes = childName else {
                    throw ArchiveServiceError.invalidSourceName(writer.source(archivePath).path)
                }
                guard childBytes != ".", childBytes != ".." else { continue }
                guard !childBytes.isEmpty, !childBytes.contains("/") else {
                    throw ArchiveServiceError.invalidSourceName(writer.source(archivePath).path)
                }
                let childPath = archivePath + "/" + childBytes
                var childInfo = stat()
                let code = childBytes.withCString { fstatat(descriptor, $0, &childInfo, AT_SYMLINK_NOFOLLOW) == 0 ? 0 : errno }
                guard code == 0 else { throw writer.readFailure(childPath, code) }
                try writeArchiveEntry(parentFD: descriptor, name: childBytes, archivePath: childPath, expected: childInfo, writer: writer)
            }
            var after = stat()
            guard fstat(descriptor, &after) == 0 else { throw writer.readFailure(archivePath, errno) }
            guard after.st_dev == before.st_dev, after.st_ino == before.st_ino,
                  after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
                  after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
                  after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
                  after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec else {
                throw changed
            }
        } else {
            let buffer = UnsafeMutableRawPointer.allocate(byteCount: 64 * 1024, alignment: 16)
            defer { buffer.deallocate() }
            while true {
                try checkCancellation()
                let count = Darwin.read(descriptor, buffer, 64 * 1024)
                if count == 0 { break }
                guard count > 0 else {
                    if errno == EINTR { continue }
                    throw writer.readFailure(archivePath, errno)
                }
                var offset = 0
                while offset < count {
                    let written = rc_archive_writer_write_data(writer.pointer, buffer.advanced(by: offset), count - offset)
                    guard written > 0 else { throw writer.failure(archivePath) }
                    offset += Int(written)
                }
            }
            var after = stat()
            guard fstat(descriptor, &after) == 0 else { throw writer.readFailure(archivePath, errno) }
            guard after.st_dev == before.st_dev, after.st_ino == before.st_ino,
                  after.st_size == before.st_size, after.st_mtimespec.tv_sec == before.st_mtimespec.tv_sec,
                  after.st_mtimespec.tv_nsec == before.st_mtimespec.tv_nsec,
                  after.st_ctimespec.tv_sec == before.st_ctimespec.tv_sec,
                  after.st_ctimespec.tv_nsec == before.st_ctimespec.tv_nsec else {
                throw changed
            }
        }
        guard isDirectory || rc_archive_writer_finish_entry(writer.pointer) >= 0 else { throw writer.failure(archivePath) }
    }

    /// Stores the link itself with its exact target; the link is never followed.
    private func writeLinkEntry(parentFD: Int32, name: String, archivePath: String, expected: stat, writer: ArchiveWriter) throws {
        var buffer = [UInt8](repeating: 0, count: Int(PATH_MAX) + 1)
        let count = buffer.withUnsafeMutableBufferPointer { raw in
            raw.baseAddress!.withMemoryRebound(to: CChar.self, capacity: raw.count) { target in
                name.withCString { readlinkat(parentFD, $0, target, raw.count) }
            }
        }
        guard count >= 0 else { throw writer.readFailure(archivePath, errno) }
        // The same link must still be there, unchanged, after its target was read.
        var after = stat()
        let code = name.withCString { fstatat(parentFD, $0, &after, AT_SYMLINK_NOFOLLOW) == 0 ? 0 : errno }
        guard code == 0 else { throw writer.readFailure(archivePath, code) }
        guard after.st_dev == expected.st_dev, after.st_ino == expected.st_ino, after.st_mode & S_IFMT == S_IFLNK,
              after.st_ctimespec.tv_sec == expected.st_ctimespec.tv_sec,
              after.st_ctimespec.tv_nsec == expected.st_ctimespec.tv_nsec,
              Int(after.st_size) == count, count < buffer.count else {
            throw ArchiveServiceError.sourceItemChanged(writer.source(archivePath).path)
        }
        // Archive names and targets are UTF-8.
        guard count > 0, let target = String(validating: buffer.prefix(count), as: UTF8.self) else {
            throw ArchiveServiceError.unsupportedSource(writer.source(archivePath).path)
        }
        guard archivePath.withCString({ path in target.withCString { rc_archive_writer_add_symlink(writer.pointer, path, $0,
                Int32(expected.st_mode & 0o777), Int64(expected.st_mtimespec.tv_sec), Int64(expected.st_mtimespec.tv_nsec)) } }) >= 0,
              rc_archive_writer_finish_entry(writer.pointer) >= 0 else {
            throw writer.failure(archivePath)
        }
    }

    /// Errors name items in `root`, where they appear after the extraction. `stagingURL` can be hidden.
    private func extractArchiveContents(_ archiveURL: URL, format: ArchiveFormat, to stagingURL: URL, reportedAs root: URL, selectedEntries: Set<Data>? = nil, expansionApproved: Bool = false,
                                        cancellation providedCancellation: ArchiveScanCancellation? = nil,
                                        onBytes: (@Sendable (UInt64) -> Void)? = nil) throws
        -> (count: Int, quarantine: FileQuarantine?, markedItems: [String], links: [String: String],
            linksIntoDestination: [ArchiveLinkPolicy.DestinationPath]) {
        let sourceFD = archiveURL.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard sourceFD >= 0 else {
            let code = errno
            // The identity of an archive with selected entries was just checked.
            throw FileManagerError.isFinding(code) && selectedEntries != nil ? ArchiveBrowserError.sourceChanged
                : FileManagerError.readFailed(archiveURL, code)
        }
        defer { Darwin.close(sourceFD) }
        var sourceInfo = stat()
        guard fstat(sourceFD, &sourceInfo) == 0 else { throw FileManagerError.readFailed(archiveURL, errno) }
        guard (sourceInfo.st_mode & S_IFMT) == S_IFREG, sourceInfo.st_size >= 0 else {
            throw ArchiveBrowserError.notRegularFile
        }
        guard UInt64(sourceInfo.st_size) <= ArchiveIndex.maximumArchiveBytes else { throw ArchiveBrowserError.archiveTooLarge }
        let quarantine = try FileQuarantine(of: sourceFD, at: archiveURL, calls: quarantineCalls)
        let stageFD = stagingURL.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard stageFD >= 0 else {
            throw FileManagerError.failedCheck(errno, at: root, ArchiveServiceError.invalidDestination)
        }
        defer { Darwin.close(stageFD) }
        let reservesNames = quarantine?.reservesAttributeNames(in: stageFD) == true
        guard let cancellation = providedCancellation ?? ArchiveScanCancellation() else { throw ArchiveBrowserError.readerUnavailable }
        let reader = ArchiveIndex.openReader(sourceFD, cancellation, password: password)
        guard let reader else { throw ArchiveBrowserError.readerUnavailable }
        defer { rc_archive_reader_close(reader) }
        func output(_ path: String) -> URL { URL(exactPath: (root.path.hasSuffix("/") ? root.path : root.path + "/") + path) }
        // The code comes first, because creating the URL could change errno.
        func writeFailure(_ code: Int32, _ path: String) -> Error { FileManagerError.writeFailed(output(path), code) }
        func readerDetail() -> String { rc_archive_reader_error(reader).map(String.init(cString:)) ?? "" }
        func readFailure(_ path: String) -> Error {
            if Task.isCancelled { return ArchiveServiceError.cancelled }
            return ArchiveBrowserError.encryptionFailure(of: reader) ?? ArchiveServiceError.unreadableEntry(path, readerDetail())
        }
        let bufferSize = 64 * 1024
        let buffer = UnsafeMutableRawPointer.allocate(byteCount: bufferSize, alignment: 16)
        defer { buffer.deallocate() }
        var declaredTotal: UInt64 = 0
        var writtenTotal: UInt64 = 0
        var nextSpaceCheck: UInt64 = 0
        var count = 0
        var totalPathScalars = 0
        var implicitDirectories: Set<String> = []
        var explicitDirectories: Set<String> = []
        var explicitFiles: Set<String> = []
        var directoryMetadata: [String: (mode: UInt32, seconds: Int64, nanoseconds: Int64)] = [:]
        // Symbolic links are created after all other entries, in archive order.
        var links: [(path: String, target: String, entry: String)] = []
        var linkPaths: Set<String> = []
        // The sets above merge two Unicode forms of a name, but a volume may keep both items.
        var created: [CreatedCopyItem] = []

        /// Call it after the last write, see `CreatedCopyItem`.
        func record(_ path: String, _ descriptor: Int32) throws {
            guard quarantine != nil else { return }
            var info = stat()
            let code = fstat(descriptor, &info) == 0 ? 0 : errno
            guard code == 0 else { throw FileManagerError.checkFailed(output(path), code) }
            created.append(CreatedCopyItem(path: "/" + path, info: info))
        }

        func openParent(_ components: [String], of entry: String) throws -> Int32 {
            var current = dup(stageFD)
            guard current >= 0 else { throw FileManagerError.writeFailed(root, errno) }
            var relative = ""
            for component in components.dropLast() {
                relative = relative.isEmpty ? component : relative + "/" + component
                // Nothing is ever written through a link of the archive.
                guard !linkPaths.contains(relative) else {
                    Darwin.close(current)
                    throw ArchiveServiceError.archiveEntryEscapesDestination(entry)
                }
                let isNew = mkdirat(current, component, 0o700) == 0
                if isNew {
                    implicitDirectories.insert(relative)
                } else if errno != EEXIST {
                    let code = errno; Darwin.close(current)
                    throw FileManagerError.writeFailed(output(relative), code)
                } else if !implicitDirectories.contains(relative) && !explicitDirectories.contains(relative) {
                    Darwin.close(current)
                    throw ArchiveServiceError.destinationCollision(relative)
                }
                let next = component.withCString { openat(current, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
                guard next >= 0 else {
                    let code = errno; Darwin.close(current)
                    throw FileManagerError.failedCheck(code, at: output(relative), ArchiveBrowserError.destinationChanged)
                }
                Darwin.close(current)
                current = next
                do { if isNew { try record(relative, next) } } catch { Darwin.close(next); throw error }
            }
            return current
        }

        while true {
            if Task.isCancelled { cancellation.cancel(); throw ArchiveServiceError.cancelled }
            try checkCancellation()
            var pathPointer: UnsafePointer<CChar>?
            var type: Int32 = 0
            var declared: Int64 = 0
            let status: Int32
            status = rc_archive_reader_next_header(reader, &pathPointer, &type, &declared, ArchiveIndex.maximumExpandedBytes)
            if status == 0 { break }
            guard status == 1, let pathPointer, declared >= 0 else {
                if Task.isCancelled { throw ArchiveServiceError.cancelled }
                if let encryption = ArchiveBrowserError.encryptionFailure(of: reader) { throw encryption }
                let detail = readerDetail()
                if detail.lowercased().contains("codec is unsupported") { throw ArchiveBrowserError.unsupportedCompression }
                throw ArchiveServiceError.unreadableArchive(detail)
            }
            count += 1
            guard count <= ArchiveIndex.maximumEntries else { throw ArchiveBrowserError.tooManyEntries }
            declaredTotal = try ArchiveSafetyPolicy.add(UInt64(declared), to: declaredTotal)
            if !expansionApproved && ArchiveSafetyPolicy.requiresConfirmation(expanded: declaredTotal, archive: UInt64(sourceInfo.st_size)) {
                throw ArchiveBrowserError.expansionConfirmationRequired(declaredTotal)
            }
            let rawPath = String(cString: pathPointer)
            let isDirectory = type == Int32(RC_TAR_ENTRY_DIRECTORY)
            // By scalars, like the index (#271).
            var path = rawPath
            if isDirectory && path.unicodeScalars.last == "/" { path.unicodeScalars.removeLast() }
            while path.unicodeScalars.starts(with: "./".unicodeScalars) {
                path.unicodeScalars.removeFirst(2)
            }
            if isDirectory && path == "." {
                while true {
                    if Task.isCancelled { cancellation.cancel(); throw ArchiveServiceError.cancelled }
                    let amount = rc_archive_reader_read_data(reader, buffer, bufferSize, ArchiveIndex.maximumExpandedBytes)
                    if amount == 0 { break }
                    guard amount > 0 else { throw readFailure(rawPath) }
                }
                continue
            }
            if let selectedEntries, !selectedEntries.contains(Data(path.utf8)) {
                // Consume through libarchive even when not selected: integrity,
                // expansion bounds and cancellation still apply to skipped data.
                while true {
                    if Task.isCancelled { cancellation.cancel(); throw ArchiveServiceError.cancelled }
                    let amount = rc_archive_reader_read_data(reader, buffer, bufferSize, ArchiveIndex.maximumExpandedBytes)
                    if amount == 0 { break }
                    guard amount > 0 else { throw readFailure(rawPath) }
                }
                continue
            }
            var entryMode: UInt32 = 0
            var entryMTimeSeconds: Int64 = 0
            var entryMTimeNanoseconds: Int64 = 0
            rc_archive_reader_current_metadata(reader, &entryMode, &entryMTimeSeconds, &entryMTimeNanoseconds)
            // libarchive decrypts ZIP entries only. Whether one needs a password or cannot be
            // decrypted at all (PKWARE strong encryption) shows when its data is read.
            if rc_archive_reader_current_is_encrypted(reader) != 0, rc_archive_reader_is_zip(reader) == 0 {
                throw ArchiveBrowserError.encryptionUnsupported
            }
            totalPathScalars += rawPath.unicodeScalars.count
            guard rawPath.unicodeScalars.count <= 4_096 else { throw ArchiveBrowserError.pathTooLong(rawPath) }
            guard totalPathScalars <= ArchiveIndex.maximumTotalPathScalars else { throw ArchiveBrowserError.pathDataLimit }
            var linkTarget: String?
            if type == Int32(RC_TAR_ENTRY_LINK) {
                var targetPointer: UnsafePointer<CChar>?
                let symlink = rc_archive_reader_current_symlink(reader, &targetPointer)
                // Hard links, links chosen from the browser, links whose target cannot be read
                // safely and encrypted ones keep the earlier refusal.
                guard symlink == 1, selectedEntries == nil, rc_archive_reader_current_is_encrypted(reader) == 0,
                      let targetPointer, let target = String(validatingCString: targetPointer) else {
                    throw ArchiveServiceError.archiveContainsLink(rawPath)
                }
                try ArchiveLinkPolicy.requireRelativeTarget(target, of: rawPath)
                // Targets are checked against each other later, so they count like names.
                totalPathScalars += target.unicodeScalars.count
                linkTarget = target
            } else if type != Int32(RC_TAR_ENTRY_DIRECTORY) && type != Int32(RC_TAR_ENTRY_REGULAR) {
                throw ArchiveBrowserError.unsupportedEntry(rawPath)
            }
            try Self.validateEntryPath(path)
            let components = Self.entryComponents(path)
            guard !components.isEmpty, components.count <= 64,
                  components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.unicodeScalars.contains("\\") }) else {
                throw ArchiveServiceError.archiveEntryEscapesDestination(rawPath)
            }
            // The tests show that "__MACOSX/…/._name" in a ZIP from `ditto`, and so probably from the
            // Finder, never gets here.
            if reservesNames { try FileQuarantine.requireNoReservedName(in: path) }
            let parent = try openParent(components, of: rawPath)
            defer { Darwin.close(parent) }
            let leaf = components[components.count - 1]
            if let linkTarget {
                guard !explicitFiles.contains(path), !implicitDirectories.contains(path), !explicitDirectories.contains(path),
                      linkPaths.insert(path).inserted else {
                    throw ArchiveServiceError.destinationCollision(path)
                }
                links.append((path, linkTarget, rawPath))
            } else if isDirectory {
                guard !explicitFiles.contains(path), !explicitDirectories.contains(path), !linkPaths.contains(path) else {
                    throw ArchiveServiceError.destinationCollision(path)
                }
                if mkdirat(parent, leaf, 0o700) != 0 {
                    let code = errno
                    guard code == EEXIST else { throw writeFailure(code, path) }
                    guard implicitDirectories.contains(path) else { throw ArchiveServiceError.destinationCollision(path) }
                } else {
                    implicitDirectories.insert(path)
                    let folder = FileExchange.OpenFile(openat(parent, leaf, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
                    try withExtendedLifetime(folder) { try record(path, folder.descriptor) }
                }
                explicitDirectories.insert(path)
                directoryMetadata[path] = (entryMode & 0o777, entryMTimeSeconds, entryMTimeNanoseconds)
            } else {
                guard !explicitFiles.contains(path), !implicitDirectories.contains(path), !explicitDirectories.contains(path),
                      !linkPaths.contains(path) else {
                    throw ArchiveServiceError.destinationCollision(path)
                }
                try ArchiveSafetyPolicy.requireSpace(UInt64(declared), available: availableSpace(stageFD, root))
                let outputFD = leaf.withCString {
                    openat(parent, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                }
                guard outputFD >= 0 else { throw writeFailure(errno, path) }
                var copied: UInt64 = 0
                do {
                    while true {
                        if Task.isCancelled { cancellation.cancel(); throw ArchiveServiceError.cancelled }
                        let readCount = rc_archive_reader_read_data(reader, buffer, bufferSize, ArchiveIndex.maximumExpandedBytes)
                        if readCount == 0 { break }
                        guard readCount > 0 else { throw readFailure(rawPath) }
                        copied += UInt64(readCount)
                        guard copied <= UInt64(declared) else { throw ArchiveServiceError.entrySizeMismatch(rawPath) }
                        guard copied <= ArchiveIndex.maximumExpandedBytes else { throw ArchiveBrowserError.expandedDataLimit }
                        if writtenTotal >= nextSpaceCheck {
                            try ArchiveSafetyPolicy.requireSpace(UInt64(declared) - copied + UInt64(readCount), available: availableSpace(stageFD, root))
                            nextSpaceCheck = writtenTotal + 16 * 1024 * 1024
                            onBytes?(writtenTotal)
                        }
                        writtenTotal += UInt64(readCount)
                        let bytes = Data(bytes: buffer, count: Int(readCount))
                        try bytes.withUnsafeBytes { raw in
                            guard let base = raw.baseAddress else { return }
                            var offset = 0
                            while offset < raw.count {
                                let amount = Darwin.write(outputFD, base.advanced(by: offset), raw.count - offset)
                                if amount < 0 && errno == EINTR { continue }
                                guard amount > 0 else { throw writeFailure(errno, path) }
                                offset += amount
                            }
                        }
                    }
                    let safeMode = (entryMode & 0o777) | 0o600
                    guard copied == UInt64(declared) else { throw ArchiveServiceError.entrySizeMismatch(rawPath) }
                    guard fchmod(outputFD, mode_t(safeMode)) == 0 else {
                        throw writeFailure(errno, path)
                    }
                    var times = [
                        timespec(tv_sec: time_t(entryMTimeSeconds), tv_nsec: Int(entryMTimeNanoseconds)),
                        timespec(tv_sec: time_t(entryMTimeSeconds), tv_nsec: Int(entryMTimeNanoseconds))
                    ]
                    guard futimens(outputFD, &times) == 0, fsync(outputFD) == 0 else {
                        throw writeFailure(errno, path)
                    }
                    try record(path, outputFD)
                    explicitFiles.insert(path)
                    Darwin.close(outputFD)
                } catch {
                    Darwin.close(outputFD)
                    throw error
                }
                continue
            }
            while true {
                let readCount = rc_archive_reader_read_data(reader, buffer, bufferSize, ArchiveIndex.maximumExpandedBytes)
                if readCount == 0 { break }
                guard readCount > 0 else { throw readFailure(rawPath) }
            }
        }
        // #230, #233: the TAR reader stops at its end-of-archive blocks, so the end of a compressed
        // stream (gzip trailer, bzip2 stream CRC, xz index and footer) is never decoded. Verify the
        // whole stream on the same descriptor before links are made or anything leaves staging.
        try Self.verifyCompressedStreamToEnd(
            sourceFD: sourceFD,
            reader: reader,
            archiveURL: archiveURL,
            cancellation: cancellation,
            beforeVerify: beforeGzipVerification
        )
        // All files and folders are written. Links come last, and only with targets that stay in the
        // extracted folder through every other link of the archive.
        let linksIntoDestination = try ArchiveLinkPolicy.requireContained(
            links, directories: implicitDirectories.union(explicitDirectories), files: explicitFiles)
        for link in links {
            if Task.isCancelled { cancellation.cancel(); throw ArchiveServiceError.cancelled }
            let components = Self.entryComponents(link.path)
            let parent = try openParent(components, of: link.entry)
            defer { Darwin.close(parent) }
            let leaf = components[components.count - 1]
            // Fails if anything, even another name for it on this volume, is already there.
            guard symlinkat(link.target, parent, leaf) == 0 else {
                let code = errno
                if code == EEXIST { throw ArchiveServiceError.destinationCollision(link.path) }
                throw writeFailure(code, link.path)
            }
        }
        // Everything is written now. Only the times and permissions of folders are set later.
        // Links get no quarantine attribute: what they lead to in the extraction has it.
        let markedItems = try quarantine?.apply(to: created, below: "", in: stageFD) ?? []
        for (path, metadata) in directoryMetadata {
            let components = Self.entryComponents(path)
            let parent = try openParent(components, of: path)
            defer { Darwin.close(parent) }
            let leaf = components[components.count - 1]
            let directoryFD = leaf.withCString { openat(parent, $0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
            let openError = errno
            guard directoryFD >= 0 else {
                throw FileManagerError.failedCheck(openError, at: output(path), ArchiveBrowserError.destinationChanged)
            }
            defer { Darwin.close(directoryFD) }
            var times = [
                timespec(tv_sec: time_t(metadata.seconds), tv_nsec: Int(metadata.nanoseconds)),
                timespec(tv_sec: time_t(metadata.seconds), tv_nsec: Int(metadata.nanoseconds))
            ]
            let safeMode = metadata.mode | 0o700
            guard fchmod(directoryFD, mode_t(safeMode)) == 0, futimens(directoryFD, &times) == 0 else {
                throw writeFailure(errno, path)
            }
        }
        try quarantine?.verify(markedItems, in: stageFD)
        try FileQuarantine.requireUnchanged(quarantine, of: sourceFD, at: archiveURL, calls: quarantineCalls)
        var pathInfo = stat()
        guard fstat(sourceFD, &sourceInfo) == 0 else { throw FileManagerError.readFailed(archiveURL, errno) }
        let pathError = archiveURL.path.withCString { lstat($0, &pathInfo) == 0 ? 0 : errno }
        guard pathError == 0 else {
            throw FileManagerError.failedCheck(pathError, at: archiveURL, ArchiveServiceError.archiveChanged)
        }
        guard sourceInfo.st_dev == pathInfo.st_dev, sourceInfo.st_ino == pathInfo.st_ino,
              sourceInfo.st_size == pathInfo.st_size,
              sourceInfo.st_mtimespec.tv_sec == pathInfo.st_mtimespec.tv_sec,
              sourceInfo.st_mtimespec.tv_nsec == pathInfo.st_mtimespec.tv_nsec,
              sourceInfo.st_ctimespec.tv_sec == pathInfo.st_ctimespec.tv_sec,
              sourceInfo.st_ctimespec.tv_nsec == pathInfo.st_ctimespec.tv_nsec else {
            throw ArchiveServiceError.archiveChanged
        }
        onBytes?(writtenTotal)
        if let selectedEntries {
            let materialized = explicitFiles.union(implicitDirectories).union(explicitDirectories)
            guard selectedEntries.isSubset(of: Set(materialized.map { Data($0.utf8) })) else {
                throw ArchiveBrowserError.sourceChanged
            }
            return (explicitFiles.count, quarantine, markedItems, [:], [])
        }
        return (count, quarantine, markedItems, Dictionary(links.map { ($0.path, $0.target) }) { first, _ in first },
                linksIntoDestination)
    }

    /// Extract selected regular files and directories into an app-owned directory. Publication is
    /// deliberately delegated to the existing safe copy transaction, not libarchive.
    func stageSelectedEntries(archive: URL, paths: [String], expectedIdentity: ArchiveIndex.SourceIdentity, expansionApproved: Bool = false,
                              cancellation: ArchiveScanCancellation? = nil,
                              onBytes: (@Sendable (UInt64) -> Void)? = nil) throws -> (url: URL, quarantine: FileQuarantine?) {
        try Task.checkCancellation()
        guard !paths.isEmpty, paths.count <= ArchiveCopyService.maximumFiles, Set(paths.map { Data($0.utf8) }).count == paths.count,
              try ArchiveIndex.identity(of: archive) == expectedIdentity else {
            throw ArchiveBrowserError.sourceChanged
        }
        for path in paths { try Self.validateEntryPath(path) }
        let stage = fileManager.temporaryDirectory.appendingPathComponent("range-commander-selected-\(UUID().uuidString)")
        try fileManager.createDirectory(at: stage, withIntermediateDirectories: false, attributes: [.posixPermissions: 0o700])
        do {
            let quarantine = try extractArchiveContents(archive, format: .tar, to: stage, reportedAs: stage, selectedEntries: Set(paths.map { Data($0.utf8) }), expansionApproved: expansionApproved, cancellation: cancellation, onBytes: onBytes).quarantine
            guard try ArchiveIndex.identity(of: archive) == expectedIdentity else { throw ArchiveBrowserError.sourceChanged }
            try Task.checkCancellation()
            return (stage, quarantine)
        } catch {
            try? fileManager.removeItem(at: stage)
            throw error
        }
    }


}

/// Symbolic links that a whole-archive extraction creates (#195). A link may only lead to the
/// extracted folder or below it, also through the archive's other links. Anything else fails the
/// whole extraction.
enum ArchiveLinkPolicy {
    /// The longest target that macOS stores.
    static let maximumTargetBytes = Int(PATH_MAX) - 1
    /// Links followed for one link, like the system's limit.
    static let maximumHops = 32

    /// The checks that need only the target, done as soon as its header is read.
    static func requireRelativeTarget(_ target: String, of entry: String) throws {
        guard !target.isEmpty, target.utf8.count <= maximumTargetBytes else {
            throw ArchiveServiceError.archiveContainsLink(entry)
        }
        // By scalars: a combining mark after the slash would hide it from a Character comparison (#271).
        guard target.unicodeScalars.first != "/", !target.unicodeScalars.contains("\\") else {
            throw ArchiveServiceError.archiveLinkEscapesDestination(entry)
        }
    }

    /// Resolves every target component by component from the link's own folder, following the
    /// archive's other links. `directories` are the folders that the archive creates. A ".." may
    /// only step out of one of them. After any other component (a file, something the archive does
    /// not create, or another spelling that a case- or Unicode-insensitive volume would match),
    /// what is there is unknown, so a ".." is refused. Names are compared byte by byte.
    /// A loop or a chain of more than `maximumHops` links is refused too.
    ///
    /// Archive folders are new and are moved as a whole, so content from before the extraction can
    /// only be reached in the destination folder itself, by a name the archive does not create.
    /// Such a path is returned, with everything that follows it, for `requireNoLinks`.
    static func requireContained(_ links: [(path: String, target: String, entry: String)], directories: Set<String>,
                                 files: Set<String>) throws -> [DestinationPath] {
        guard !links.isEmpty else { return [] }
        do { return try resolveAll(links, directories: directories, files: files) } catch let escape as Escape {
            throw ArchiveServiceError.archiveLinkEscapesDestination(links[escape.index].entry)
        }
    }

    /// The part of a link's path that leads into what was in the destination folder before.
    struct DestinationPath: Sendable { let entry: String; let components: [[UInt8]] }

    /// Walks every path from `requireContained` in the destination folder without following links, just
    /// before the first move. A link anywhere on it is refused. So is a first name that is, under the
    /// volume's case and Unicode rules, an extracted item in `staging`: the archive's own check could
    /// not follow it. A missing name or a file ends the path inside the folder.
    static func requireNoLinks(on paths: [DestinationPath], in destination: URL, staging: URL) throws {
        guard !paths.isEmpty else { return }
        let destinationFD = FileExchange.OpenFile(open(destination.path, O_RDONLY | O_DIRECTORY | O_CLOEXEC))
        let stagingFD = FileExchange.OpenFile(open(staging.path, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC))
        guard destinationFD.descriptor >= 0, stagingFD.descriptor >= 0 else {
            throw FileManagerError.failedCheck(errno, at: destination, ArchiveBrowserError.destinationChanged)
        }
        for path in paths {
            let refused = ArchiveServiceError.archiveLinkEscapesDestination(path.entry)
            var info = stat()
            guard let first = path.components.first else { continue }
            guard status(of: first, in: stagingFD.descriptor, &info) == ENOENT else { throw refused }
            var folder = FileExchange.OpenFile(dup(destinationFD.descriptor))
            guard folder.descriptor >= 0 else { throw refused }
            for (index, name) in path.components.enumerated() {
                let code = status(of: name, in: folder.descriptor, &info)
                if code == ENOENT || code == ENOTDIR { break }
                guard code == 0, info.st_mode & S_IFMT != S_IFLNK else { throw refused }
                guard info.st_mode & S_IFMT == S_IFDIR, index < path.components.count - 1 else { break }
                let next = (name + [0]).withUnsafeBufferPointer {
                    openat(folder.descriptor, UnsafeRawPointer($0.baseAddress!).assumingMemoryBound(to: CChar.self),
                           O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
                }
                guard next >= 0 else { if errno == ENOENT { break }; throw refused }
                folder = FileExchange.OpenFile(next)
            }
        }
        withExtendedLifetime((destinationFD, stagingFD)) {}
    }

    /// `fstatat` without following a link; 0 or the error.
    private static func status(of name: [UInt8], in folder: Int32, _ info: inout stat) -> Int32 {
        (name + [0]).withUnsafeBufferPointer {
            fstatat(folder, UnsafeRawPointer($0.baseAddress!).assumingMemoryBound(to: CChar.self), &info, AT_SYMLINK_NOFOLLOW) == 0 ? 0 : errno
        }
    }

    /// Where a resolution stands: in an archive folder, below something else of the archive, or
    /// below a name in the destination folder that the archive does not create.
    private enum Place { case folder(Int), inside, destination([[UInt8]]) }

    private static func resolveAll(_ links: [(path: String, target: String, entry: String)], directories: Set<String>,
                                   files: Set<String>) throws -> [DestinationPath] {
        var tree = Tree()
        for directory in directories { _ = try tree.folder(components(directory)) }
        for file in files {
            var parts = components(file)
            let leaf = parts.removeLast()
            tree.children[Tree.Key(folder: try tree.folder(parts), name: leaf)] = .file
        }
        var linkFolders: [Int] = []
        for (index, link) in links.enumerated() {
            var parts = components(link.path)
            let leaf = parts.removeLast()
            let folder = try tree.folder(parts)
            linkFolders.append(folder)
            tree.children[Tree.Key(folder: folder, name: leaf)] = .link(index)
        }
        var resolved: [Int: (place: Place, hops: Int)] = [:]
        var visiting = Set<Int>()
        /// Where link `index` leads. Folder 0 is the extracted folder.
        func resolve(_ index: Int, depth: Int) throws -> (place: Place, hops: Int) {
            if let known = resolved[index] { return known }
            guard depth <= maximumHops, visiting.insert(index).inserted else { throw Escape(index: index) }
            var current = Place.folder(linkFolders[index])
            var hops = 1
            for part in components(links[index].target) where part != [46] {
                switch current {
                case .inside:
                    guard part != [46, 46] else { throw Escape(index: index) }
                case .destination(let path):
                    guard part != [46, 46] else { throw Escape(index: index) }
                    current = .destination(path + [part])
                case .folder(let folder):
                    if part == [46, 46] {
                        guard folder != 0 else { throw Escape(index: index) }
                        current = .folder(tree.parent[folder])
                        continue
                    }
                    switch tree.children[Tree.Key(folder: folder, name: part)] {
                    case .folder(let child): current = .folder(child)
                    case .file: current = .inside
                    case .link(let other):
                        let next = try resolve(other, depth: depth + 1)
                        hops += next.hops
                        guard hops <= maximumHops else { throw Escape(index: index) }
                        current = next.place
                    case nil: current = folder == 0 ? .destination([part]) : .inside
                    }
                }
            }
            visiting.remove(index)
            resolved[index] = (current, hops)
            return (current, hops)
        }
        return try links.indices.compactMap { index in
            guard case .destination(let path) = try resolve(index, depth: 0).place else { return nil }
            return DestinationPath(entry: links[index].entry, components: path)
        }
    }

    private struct Escape: Error { let index: Int }

    private enum Node { case folder(Int), file, link(Int) }

    /// The archive's folders and links. Folder 0 is the extracted folder itself.
    private struct Tree {
        struct Key: Hashable { let folder: Int; let name: [UInt8] }
        var children: [Key: Node] = [:]
        var parent: [Int] = [0]

        mutating func folder(_ parts: [[UInt8]]) throws -> Int {
            var current = 0
            for part in parts {
                switch children[Key(folder: current, name: part)] {
                case .folder(let child): current = child
                case .link(let index): throw Escape(index: index)
                case .file: throw Escape(index: 0)
                case nil:
                    parent.append(current)
                    children[Key(folder: current, name: part)] = .folder(parent.count - 1)
                    current = parent.count - 1
                }
            }
            return current
        }
    }

    private static func components(_ path: String) -> [[UInt8]] {
        path.utf8.split(separator: 47, omittingEmptySubsequences: true).map(Array.init)
    }
}

/// Immutable confirmation payload. Nested members keep their archive-relative
/// path; existing top-level names are never merged, replaced or followed.
struct ArchiveSelectionExtractionPlan: Sendable {
    let archive: URL
    let paths: [String]
    let sourceIdentity: ArchiveIndex.SourceIdentity
    let destination: URL
    let destinationIdentity: FileObjectIdentity
    private(set) var expectedBytes: UInt64?
    let expansionApproved: Bool
    /// The open archive's password, for this extraction only.
    let password: ArchivePassword?
    var requiresExpansionConfirmation: Bool {
        !expansionApproved && ArchiveSafetyPolicy.requiresConfirmation(expanded: expectedBytes ?? 0, archive: UInt64(max(sourceIdentity.size, 0)))
    }

    init(archive: URL, paths: [String], destination: URL, sizes: [UInt64]? = nil, expansionApproved: Bool = false,
         password: ArchivePassword? = nil) throws {
        guard !paths.isEmpty, paths.count <= ArchiveCopyService.maximumFiles else { throw ArchiveBrowserError.copySelection }
        for path in paths {
            let parts = SystemArchiveService.entryComponents(path)
            guard !parts.isEmpty, parts.count <= 64,
                  parts.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." && !$0.unicodeScalars.contains("\\") }) else {
                throw ArchiveServiceError.archiveEntryEscapesDestination(path)
            }
        }
        guard Set(paths.map { Data($0.utf8) }).count == paths.count,
              let root = FolderCopyService.canonicalRoot(destination) else { throw ArchiveServiceError.invalidDestination }
        if let sizes {
            guard sizes.count == paths.count else { throw ArchiveBrowserError.copySelection }
            self.expectedBytes = try sizes.reduce(UInt64(0)) { try ArchiveSafetyPolicy.add($1, to: $0) }
        } else { self.expectedBytes = nil }
        self.expansionApproved = expansionApproved
        self.password = password
        self.archive = archive
        self.paths = paths.sorted()
        self.sourceIdentity = try ArchiveIndex.identity(of: archive)
        self.destination = root
        self.destinationIdentity = try FileObjectIdentity.capture(at: root, orThrow: ArchiveBrowserError.destinationChanged)
        try validate()
    }

    var topLevelNames: [String] { Set(paths.compactMap { SystemArchiveService.entryComponents($0).first }).sorted() }

    func retargeted(to destination: URL) throws -> Self {
        guard try ArchiveIndex.identity(of: archive) == sourceIdentity else { throw ArchiveBrowserError.sourceChanged }
        var retry = try Self(archive: archive, paths: paths, destination: destination, expansionApproved: expansionApproved,
                             password: password)
        guard retry.sourceIdentity == sourceIdentity else { throw ArchiveBrowserError.sourceChanged }
        retry.expectedBytes = expectedBytes
        return retry
    }

    func validate() throws {
        guard try ArchiveIndex.identity(of: archive) == sourceIdentity else { throw ArchiveBrowserError.sourceChanged }
        try destinationIdentity.require(at: destination, orThrow: ArchiveBrowserError.destinationChanged)
        guard FolderCopyService.canonicalRoot(destination) == destination else { throw ArchiveBrowserError.destinationChanged }
        for name in topLevelNames where try ArchiveCopyService.destinationExists(name, in: destination) {
            throw ArchiveServiceError.destinationCollision(name)
        }
    }

    @MainActor
    func execute(using operations: any FileOperationRunning,
                 progress: @Sendable @escaping (FileOperationProgress) -> Void,
                 approveExpansion: Bool = false,
                 quarantineCalls: FileQuarantine.Calls = FileQuarantine.Calls(),
                 beforeGzipVerification: (@Sendable () -> Void)? = nil,
                 availableSpace: @escaping ArchiveSafetyPolicy.SpaceReader = { try ArchiveSafetyPolicy.availableBytes($0, at: $1) }) async throws {
        try validate()
        guard !requiresExpansionConfirmation || approveExpansion else {
            throw ArchiveBrowserError.expansionConfirmationRequired(expectedBytes ?? 0)
        }
        let temporary = FileManager.default.temporaryDirectory
        if let expectedBytes {
            let sameVolume = try ArchiveCopyService.directoryIdentity(at: temporary).device == ArchiveCopyService.directoryIdentity(at: destination).device
            try ArchiveSafetyPolicy.requireSpace(expectedBytes, at: temporary, available: availableSpace)
            try ArchiveSafetyPolicy.requireSpace(sameVolume ? expectedBytes * 2 : expectedBytes, at: destination, available: availableSpace)
        }
        guard let cancellation = ArchiveScanCancellation() else {
            throw ArchiveBrowserError.readerUnavailable
        }
        let itemCount = topLevelNames.count
        let worker = Task.detached(priority: .userInitiated) {
            try await withTaskCancellationHandler {
                try SystemArchiveService(
                    quarantineCalls: quarantineCalls,
                    password: password,
                    beforeGzipVerification: beforeGzipVerification,
                    availableSpace: availableSpace
                ).stageSelectedEntries(
                    archive: archive,
                    paths: paths,
                    expectedIdentity: sourceIdentity,
                    expansionApproved: expansionApproved || approveExpansion,
                    cancellation: cancellation
                ) { bytes in
                    progress(.init(kind: .copy, completed: 0, total: itemCount,
                                   completedBytes: Int64(clamping: bytes), totalBytes: expectedBytes.map { Int64(clamping: $0 * 2) }))
                }
            } onCancel: {
                cancellation.cancel()
            }
        }
        let (stage, quarantine) = try await withTaskCancellationHandler(
            operation: { try await worker.value },
            onCancel: {
                // The worker is marked cancelled first, so a read the token stops is reported as a cancel.
                worker.cancel()
                cancellation.cancel()
            }
        )
        defer { try? FileManager.default.removeItem(at: stage) }
        try Task.checkCancellation()
        if let expectedBytes { try ArchiveSafetyPolicy.requireSpace(expectedBytes, at: destination, available: availableSpace) }
        try validate() // No destination write until all collisions/source changes pass.
        if let quarantine {
            let folder = try FileExchange.Directory(destination, expected: destinationIdentity)
            try withExtendedLifetime(folder) { try quarantine.requireNoReservedNames(in: paths, on: folder.descriptor) }
        }
        try await operations.copyAsync(topLevelNames.map { stage.appendingPathComponent($0) },
                                       to: destination, quarantine: quarantine, expectedSourceIdentities: nil,
                                       expectedTargetIdentity: destinationIdentity, progress: { update in
            if let expectedBytes, let copied = update.completedBytes {
                progress(.init(kind: update.kind, completed: update.completed, total: update.total,
                               completedBytes: Int64(clamping: expectedBytes) + copied,
                               totalBytes: Int64(clamping: expectedBytes * 2), bytesPerSecond: update.bytesPerSecond))
            } else { progress(update) }
        }, resolveConflict: nil)
    }
}
