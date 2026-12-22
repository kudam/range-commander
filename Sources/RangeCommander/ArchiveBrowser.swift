import AppKit
import Foundation
import Darwin
import LibArchiveBridge
import Observation

struct ArchiveItem: Identifiable, Hashable, Sendable {
    enum Kind: String, Hashable, Sendable { case file, directory, link, special }
    /// Stable opaque navigation key. The archive's UTF-8 spelling is preserved in `name`.
    let path: String
    let name: String
    let kind: Kind
    let size: UInt64
    /// The stored modification time; nil for a folder only implied by paths or a time the archive lacks.
    var modified: Date? = nil
    var id: String { path }
    var isDirectory: Bool { kind == .directory }
}

enum ArchiveBrowserError: LocalizedError, Equatable {
    case notRegularFile
    case invalidArchive
    case unsupportedCompression
    case decoderMemoryLimit
    case readerUnavailable
    case undecodableEntry
    case unsafeEntry(String)
    case duplicateEntry(String)
    case unsupportedEntry(String)
    case tooManyEntries
    case pathDataLimit
    case pathTooDeep(String)
    case pathTooLong(String)
    case archiveTooLarge
    case expandedDataLimit
    case sourceChanged
    case cancelled
    case copySelection
    case copyLimits
    case insufficientSpace
    case expansionConfirmationRequired(UInt64)
    case destinationChanged
    case destinationCollision(String)
    case copyFailed(String)
    case rollbackFailed(String)
    /// An encrypted ZIP entry and no password, or one that does not decrypt it.
    case passwordRequired
    case incorrectPassword
    /// Encrypted 7-Zip or RAR data, or a ZIP encryption libarchive cannot decrypt.
    case encryptionUnsupported

    var errorDescription: String? { message() }

    func message(locale: Locale = .current) -> String {
        func string(_ key: String, _ argument: String) -> String { L10n.string(key, locale: locale, argument) }
        return switch self {
        case .notRegularFile: L10n.string("archive.error.notRegular", locale: locale)
        case .invalidArchive: L10n.string("archive.error.invalid", locale: locale)
        case .unsupportedCompression: L10n.string("archive.error.unsupportedCompression", locale: locale)
        case .decoderMemoryLimit: L10n.string("archive.error.decoderMemoryLimit", locale: locale)
        case .readerUnavailable: L10n.string("archive.error.readerUnavailable", locale: locale)
        case .undecodableEntry: L10n.string("archive.error.undecodableEntry", locale: locale)
        case .unsafeEntry(let path): string("archive.browser.error.unsafeEntry", path)
        case .duplicateEntry(let path): string("archive.error.duplicate", path)
        case .unsupportedEntry(let path): string("archive.error.unsupportedEntry", path)
        case .tooManyEntries: L10n.string("archive.error.entryLimit", locale: locale)
        case .pathDataLimit: L10n.string("archive.error.pathDataLimit", locale: locale)
        case .pathTooDeep(let path): string("archive.error.depthLimit", path)
        case .pathTooLong(let path): string("archive.error.pathLimit", path)
        case .archiveTooLarge: L10n.string("archive.error.archiveLimit", locale: locale)
        case .expandedDataLimit: L10n.string("archive.error.expandedLimit", locale: locale)
        case .sourceChanged: L10n.string("archive.error.sourceChanged", locale: locale)
        case .cancelled: L10n.string("archive.browser.error.cancelled", locale: locale)
        case .copySelection: L10n.string("archive.copy.error.selection", locale: locale)
        case .insufficientSpace: L10n.string("archive.error.diskSpace", locale: locale)
        case .expansionConfirmationRequired: L10n.string("archive.expansion.warning", locale: locale)
        case .copyLimits: L10n.string("archive.copy.error.limits", locale: locale)
        case .destinationChanged: L10n.string("archive.copy.error.destinationChanged", locale: locale)
        case .destinationCollision(let name): string("archive.copy.error.collision", name)
        case .copyFailed(let detail): string("archive.copy.error.failed", detail)
        case .rollbackFailed(let path): string("archive.copy.error.rollback", path)
        case .passwordRequired: L10n.string("archive.error.passwordRequired", locale: locale)
        case .incorrectPassword: L10n.string("archive.error.incorrectPassword", locale: locale)
        case .encryptionUnsupported: L10n.string("archive.error.encryptionUnsupported", locale: locale)
        }
    }

    /// The bridge's own reading of a failed header or data read, before any text matching.
    static func encryptionFailure(of reader: OpaquePointer) -> ArchiveBrowserError? {
        switch Int(rc_archive_reader_encryption_failure(reader)) {
        case Int(RC_ARCHIVE_PASSWORD_REQUIRED): .passwordRequired
        case Int(RC_ARCHIVE_PASSWORD_INCORRECT): .incorrectPassword
        case Int(RC_ARCHIVE_ENCRYPTION_UNSUPPORTED): .encryptionUnsupported
        default: nil
        }
    }

    var asksForPassword: Bool { self == .passwordRequired || self == .incorrectPassword }
}

/// A password typed for one open archive or one extraction. It lives only in memory and is
/// handed to libarchive, which keeps its own copy until the reader is freed. No description,
/// dump or error message ever contains it.
struct ArchivePassword: Sendable, Equatable, CustomStringConvertible, CustomDebugStringConvertible, CustomReflectable {
    let value: String
    init?(_ value: String) {
        guard !value.isEmpty else { return nil }
        self.value = value
    }
    var description: String { "ArchivePassword(redacted)" }
    var debugDescription: String { description }
    var customMirror: Mirror { Mirror(self, children: [:]) }
}

final class ArchiveScanCancellation: @unchecked Sendable {
    let pointer: OpaquePointer
    init?() {
        guard let pointer = rc_cancel_token_create() else { return nil }
        self.pointer = pointer
    }
    func cancel() { rc_cancel_token_cancel(pointer) }
    deinit { rc_cancel_token_destroy(pointer) }
}

/// Bounded metadata and streaming payloads protect memory; disk reservations are
/// checked against the open destination volume, including a margin for other apps.
enum ArchiveSafetyPolicy {
    static let diskReserve: UInt64 = 64 * 1024 * 1024
    static func add(_ amount: UInt64, to total: UInt64) throws -> UInt64 {
        guard amount <= ArchiveIndex.maximumExpandedBytes, total <= ArchiveIndex.maximumExpandedBytes - amount else {
            throw ArchiveBrowserError.expandedDataLimit
        }
        return total + amount
    }
    static func requiresConfirmation(expanded: UInt64, archive: UInt64) -> Bool {
        expanded >= 256 * 1024 * 1024 && expanded / max(archive, 1) > 1_000
    }
    static func availableBytes(_ fd: Int32, at url: URL? = nil) throws -> UInt64 {
        var info = statfs()
        guard fstatfs(fd, &info) == 0 else {
            let code = errno
            throw url.map { FileManagerError.checkFailed($0, code) } ?? ArchiveBrowserError.insufficientSpace
        }
        return UInt64(info.f_bavail) * UInt64(info.f_bsize)
    }
    static func requireSpace(_ required: UInt64, available: UInt64) throws {
        guard available >= diskReserve, required <= available - diskReserve else {
            throw ArchiveBrowserError.insufficientSpace
        }
    }
    /// Reads the free bytes behind a folder descriptor. Tests replace it to simulate a full volume.
    typealias SpaceReader = @Sendable (Int32, URL?) throws -> UInt64
    static func requireSpace(_ required: UInt64, at url: URL, available: SpaceReader = { try availableBytes($0, at: $1) }) throws {
        let fd = url.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard fd >= 0 else { throw FileManagerError.failedCheck(errno, at: url, ArchiveBrowserError.destinationChanged) }
        defer { Darwin.close(fd) }
        try requireSpace(required, available: available(fd, url))
    }
}

struct ArchiveIndex: Sendable {
    static let maximumEntries = 250_000
    static let maximumDepth = 64
    static let maximumPathScalars = 4_096
    static let maximumTotalPathScalars = 16_000_000
    static let maximumArchiveBytes: UInt64 = 64 * 1024 * 1024 * 1024
    static let maximumExpandedBytes: UInt64 = 64 * 1024 * 1024 * 1024

    let archiveURL: URL
    let detectedFormat: String
    let detectedFilter: String
    private let contents: [Data: [ArchiveItem]]
    private let namesByPath: [Data: [String]]
    private let rawPathsByPath: [Data: Data]
    let sourceIdentity: SourceIdentity
    let expansionApproved: Bool
    /// The password the index was read with, for previews and copies of this open archive.
    let password: ArchivePassword?
    /// Some ZIP entry names were not UTF-8 and were decoded as CP852 (then CP437).
    var convertedLegacyNames = false

    /// Opens a content-detected reader, with the password for encrypted ZIP entries if any.
    static func openReader(_ fd: Int32, _ cancellation: ArchiveScanCancellation, password: ArchivePassword?) -> OpaquePointer? {
        guard let password else { return rc_archive_reader_open_fd(fd, cancellation.pointer) }
        return password.value.withCString { rc_archive_reader_open_fd_with_passphrase(fd, cancellation.pointer, $0) }
    }

    static func canIndex(_ url: URL) -> Bool {
        guard isSupportedExtension(url), let identity = try? identity(of: url), identity.size >= 0,
              UInt64(identity.size) <= maximumArchiveBytes else { return false }
        return true
    }

    static func canIndexAny(_ url: URL) -> Bool {
        guard let identity = try? identity(of: url), identity.size >= 0, UInt64(identity.size) <= maximumArchiveBytes else { return false }
        let fd = url.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard fd >= 0 else { return false }
        defer { Darwin.close(fd) }
        guard let token = ArchiveScanCancellation(), let reader = rc_archive_reader_open_fd(fd, token.pointer) else { return false }
        defer { rc_archive_reader_close(reader) }
        var path: UnsafePointer<CChar>?
        var type: Int32 = 0
        var size: Int64 = 0
        let status = rc_archive_reader_next_header(reader, &path, &type, &size, maximumExpandedBytes)
        guard status == 0 || status == 1,
              let name = rc_archive_reader_format_name(reader) else { return false }
        guard UInt64(identity.size) <= maximumArchiveBytes || rc_archive_reader_is_zip(reader) != 0 else { return false }
        let detected = String(cString: name).lowercased()
        return detected != "raw" && detected != "raw data"
    }

    static func isSupportedExtension(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return name.hasSuffix(".tar") || name.hasSuffix(".tar.gz") || name.hasSuffix(".tgz")
    }

    /// Archive-only extensions entered by Return or double-click. ZIP-based
    /// documents (docx, epub, …) are deliberately absent: they open in their
    /// default application, and "Open as Archive" enters them explicitly.
    static func isBrowsableExtension(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        let compressedTARs = [".tar.xz", ".tar.bz2", ".tar.lz", ".tar.lzma", ".tar.z"]
        return isSupportedExtension(url) || compressedTARs.contains(where: name.hasSuffix) ||
            ["zip", "jar", "7z", "rar", "txz", "tbz2", "tbz", "tlz", "taz"].contains(url.pathExtension.lowercased())
    }

    static func open(_ url: URL, cancellation: ArchiveScanCancellation? = nil, expansionApproved: Bool = false,
                     password: ArchivePassword? = nil,
                     entryLimit: Int = maximumEntries,
                     onArchiveOpen: (@Sendable () -> Void)? = nil,
                     progress: (@Sendable (Int) -> Void)? = nil) throws -> ArchiveIndex {
        let archiveURL = url.standardizedFileURL
        let strictTAR = isSupportedExtension(archiveURL)
        let before = try identity(of: archiveURL)
        guard before.size >= 0, UInt64(before.size) <= maximumArchiveBytes else {
            throw ArchiveBrowserError.archiveTooLarge
        }
        onArchiveOpen?()
        let descriptor = archiveURL.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard descriptor >= 0 else { throw openingFailed(archiveURL, errno) }
        defer { Darwin.close(descriptor) }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0 else { throw FileManagerError.readFailed(archiveURL, errno) }
        guard Self.identity(from: opened) == before,
              (opened.st_mode & S_IFMT) == S_IFREG else { throw ArchiveBrowserError.sourceChanged }

        let ownedCancellation = cancellation ?? ArchiveScanCancellation()
        guard let ownedCancellation else { throw ArchiveBrowserError.readerUnavailable }
        let reader: OpaquePointer?
        if strictTAR {
            reader = rc_tar_reader_open_fd(descriptor, isGzip(archiveURL) ? 1 : 0, ownedCancellation.pointer)
        } else {
            reader = openReader(descriptor, ownedCancellation, password: password)
        }
        guard let reader else { throw ArchiveBrowserError.readerUnavailable }
        defer {
            if strictTAR { rc_tar_reader_close(reader) }
            else { rc_archive_reader_close(reader) }
        }

        return try readIndex(from: reader, strictTAR: strictTAR, archiveURL: archiveURL,
                             before: before, opened: opened, cancellation: ownedCancellation,
                             expansionApproved: expansionApproved, password: strictTAR ? nil : password,
                             entryLimit: entryLimit, progress: progress)
    }

    /// Opens and indexes an arbitrary file in a single pass when libarchive
    /// recognizes a supported archive format; returns nil for ordinary non-archive files.
    static func openIfArchive(_ url: URL, cancellation: ArchiveScanCancellation? = nil,
                              expansionApproved: Bool = false,
                              entryLimit: Int = maximumEntries,
                              onArchiveOpen: (@Sendable () -> Void)? = nil) throws -> ArchiveIndex? {
        let archiveURL = url.standardizedFileURL
        guard let before = try? identity(of: archiveURL), before.size >= 0,
              UInt64(before.size) <= maximumArchiveBytes else { return nil }
        onArchiveOpen?()
        let descriptor = archiveURL.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard descriptor >= 0 else { return nil }
        defer { Darwin.close(descriptor) }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0,
              Self.identity(from: opened) == before,
              (opened.st_mode & S_IFMT) == S_IFREG else { return nil }

        let ownedCancellation = cancellation ?? ArchiveScanCancellation()
        guard let ownedCancellation,
              let reader = rc_archive_reader_open_fd(descriptor, ownedCancellation.pointer) else { return nil }
        defer { rc_archive_reader_close(reader) }

        var firstPath: UnsafePointer<CChar>?
        var firstType: Int32 = 0
        var firstSize: Int64 = 0
        let firstStatus = rc_archive_reader_next_header(reader, &firstPath, &firstType, &firstSize, maximumExpandedBytes)
        // A recognized compressed stream without an in-process decoder is reported with the
        // codec the bridge named, so the viewer can explain why it shows the raw bytes.
        if firstStatus < 0, classifyBridgeError(reader) == .unsupportedCompression {
            throw UnsupportedCompressionError(codec: unsupportedCodecName(reader))
        }
        guard firstStatus == 0 || firstStatus == 1,
              let formatName = rc_archive_reader_format_name(reader) else { return nil }
        let detected = String(cString: formatName).lowercased()
        guard detected != "raw" && detected != "raw data" && detected != "empty" else { return nil }

        return try readIndex(from: reader, strictTAR: false, archiveURL: archiveURL,
                             before: before, opened: opened, cancellation: ownedCancellation,
                             expansionApproved: expansionApproved, password: nil, entryLimit: entryLimit,
                             progress: nil,
                             firstHeader: firstStatus == 1 ? (firstPath, firstType, firstSize) : nil,
                             alreadyAtEOF: firstStatus == 0)
    }

    private static func readIndex(
        from reader: OpaquePointer,
        strictTAR: Bool,
        archiveURL: URL,
        before: SourceIdentity,
        opened: stat,
        cancellation ownedCancellation: ArchiveScanCancellation,
        expansionApproved: Bool,
        password: ArchivePassword?,
        entryLimit: Int,
        progress: (@Sendable (Int) -> Void)?,
        firstHeader: (UnsafePointer<CChar>?, Int32, Int64)? = nil,
        alreadyAtEOF: Bool = false
    ) throws -> ArchiveIndex {
        var rawEntries: [RawEntry] = []
        rawEntries.reserveCapacity(256)
        var totalScalars = 0
        var declaredTotal: UInt64 = 0
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var pendingFirstHeader = firstHeader
        var eof = alreadyAtEOF
        while !eof {
            if Task.isCancelled { ownedCancellation.cancel() }
            var cPath: UnsafePointer<CChar>?
            var type: Int32 = 0
            var size: Int64 = 0
            if let preloaded = pendingFirstHeader {
                pendingFirstHeader = nil
                cPath = preloaded.0
                type = preloaded.1
                size = preloaded.2
            } else {
                let status: Int32
                if strictTAR {
                    status = rc_tar_reader_next_header(reader, &cPath, &type, &size, maximumExpandedBytes)
                } else {
                    status = rc_archive_reader_next_header(reader, &cPath, &type, &size, maximumExpandedBytes)
                }
                if status == 0 { eof = true; break }
                guard status == 1 else {
                    if Task.isCancelled { throw ArchiveBrowserError.cancelled }
                    throw classifyBridgeError(reader)
                }
            }
            guard rawEntries.count < min(entryLimit, maximumEntries) else { throw ArchiveBrowserError.tooManyEntries }
            guard let cPath else { throw ArchiveBrowserError.invalidArchive }
            let bytes = Array(UnsafeBufferPointer(start: UnsafeRawPointer(cPath).assumingMemoryBound(to: UInt8.self), count: strlen(cPath)))
            guard let rawPath = String(bytes: bytes, encoding: .utf8) else { throw ArchiveBrowserError.undecodableEntry }
            let scalars = rawPath.unicodeScalars.count
            guard scalars <= maximumPathScalars else { throw ArchiveBrowserError.pathTooLong(rawPath) }
            totalScalars += scalars
            guard totalScalars <= maximumTotalPathScalars else { throw ArchiveBrowserError.pathDataLimit }
            let kind: ArchiveItem.Kind
            switch type {
            case Int32(RC_TAR_ENTRY_REGULAR): kind = .file
            case Int32(RC_TAR_ENTRY_DIRECTORY): kind = .directory
            case Int32(RC_TAR_ENTRY_LINK): kind = .link
            default: kind = .special
            }
            var seconds: Int64 = 0
            var nanoseconds: Int64 = 0
            let modified = rc_archive_reader_current_mtime(reader, &seconds, &nanoseconds) == 1
                ? Date(timeIntervalSince1970: TimeInterval(seconds) + TimeInterval(nanoseconds) / 1_000_000_000) : nil
            rawEntries.append(RawEntry(bytes: bytes, display: rawPath, kind: kind, size: UInt64(max(size, 0)), modified: modified))
            declaredTotal = try ArchiveSafetyPolicy.add(UInt64(max(size, 0)), to: declaredTotal)
            if !expansionApproved && ArchiveSafetyPolicy.requiresConfirmation(expanded: declaredTotal, archive: UInt64(before.size)) {
                throw ArchiveBrowserError.expansionConfirmationRequired(declaredTotal)
            }
            do {
                while true {
                    if Task.isCancelled { ownedCancellation.cancel() }
                    let count = buffer.withUnsafeMutableBytes { raw in
                        if strictTAR { return rc_tar_reader_read_data(reader, raw.baseAddress, raw.count, maximumExpandedBytes) }
                        return rc_archive_reader_read_data(reader, raw.baseAddress, raw.count, maximumExpandedBytes)
                    }
                    if count == 0 { break }
                    guard count > 0 else { throw classifyBridgeError(reader) }
                }
            }
            if rawEntries.count % 128 == 0 { progress?(rawEntries.count) }
        }
        progress?(rawEntries.count)
        guard Self.identity(from: opened) == before,
              try identity(of: archiveURL) == before else { throw ArchiveBrowserError.sourceChanged }
        let tree = try buildTree(rawEntries, isZIP: rc_archive_reader_is_zip(reader) != 0)
        guard let formatName = rc_archive_reader_format_name(reader) else { throw ArchiveBrowserError.invalidArchive }
        let filterName = rc_archive_reader_filter_name(reader).map(String.init(cString:)) ?? "none"
        return ArchiveIndex(archiveURL: archiveURL, detectedFormat: String(cString: formatName), detectedFilter: filterName, contents: tree.contents, namesByPath: tree.names, rawPathsByPath: tree.rawPaths, sourceIdentity: before, expansionApproved: expansionApproved, password: password,
                            convertedLegacyNames: rc_archive_reader_converted_names(reader) != 0)
    }

    enum ViewerMemberExtractionResult: Sendable {
        case extracted(URL)
        case unsupportedFormat
        case regularOnly
    }

    /// Extracts a single archive member for F3 preview in one archive read pass.
    /// When `cachedIndex` is supplied (already validated when browsing the archive),
    /// skips re-indexing and stops as soon as the target member is read.
    /// Without `cachedIndex`, validates every archive entry and trailer in the same
    /// single pass so unsafe/corrupt archives still fail closed.
    static func extractMemberForViewer(
        archiveURL: URL,
        memberPath: String,
        expectedIdentity: SourceIdentity? = nil,
        cachedIndex: ArchiveIndex? = nil,
        into directory: URL,
        cancellation: ArchiveScanCancellation? = nil,
        progress: (@Sendable (UInt64) -> Void)? = nil,
        quarantineCalls: FileQuarantine.Calls = FileQuarantine.Calls(),
        onArchiveOpen: (@Sendable () -> Void)? = nil
    ) throws -> ViewerMemberExtractionResult {
        try Task.checkCancellation()
        let standardizedArchive = archiveURL.standardizedFileURL
        try SystemArchiveService.validateEntryPath(memberPath)
        let outputName = (memberPath as NSString).lastPathComponent
        guard !outputName.isEmpty, !outputName.unicodeScalars.contains("/"), !outputName.unicodeScalars.contains("\\") else {
            return .regularOnly
        }

        if let cachedIndex {
            if let expectedIdentity, cachedIndex.sourceIdentity != expectedIdentity {
                throw ArchiveBrowserError.sourceChanged
            }
            guard try identity(of: standardizedArchive) == cachedIndex.sourceIdentity else {
                throw ArchiveBrowserError.sourceChanged
            }
            let parent = (memberPath as NSString).deletingLastPathComponent
            let parentPath = parent == "." ? "" : parent
            let key = cachedIndex.navigationKey(forArchivePath: memberPath)
            let items = try cachedIndex.items(in: parentPath.isEmpty ? "" : cachedIndex.navigationKey(forArchivePath: parentPath))
            guard let item = items.first(where: { $0.path == key }), item.kind == .file else {
                return .regularOnly
            }
            guard item.size <= ArchiveCopyService.maximumFileBytes else {
                throw ArchiveBrowserError.copyLimits
            }
            let targetBytes = cachedIndex.data(fromKey: item.path)
            let targetRawBytes = cachedIndex.rawPathsByPath[targetBytes] ?? targetBytes
            let stagedURL = try extractValidatedSingleMember(
                archiveURL: standardizedArchive,
                expectedIdentity: cachedIndex.sourceIdentity,
                targetRawPath: targetRawBytes,
                expectedSize: item.size,
                expansionApproved: cachedIndex.expansionApproved,
                password: cachedIndex.password,
                outputName: outputName,
                into: directory,
                cancellation: cancellation,
                progress: progress,
                quarantineCalls: quarantineCalls,
                onArchiveOpen: onArchiveOpen
            )
            return .extracted(stagedURL)
        }

        let browsableExtension = isBrowsableExtension(standardizedArchive)
        let before: SourceIdentity
        do {
            before = try identity(of: standardizedArchive)
        } catch {
            if !browsableExtension { return .unsupportedFormat }
            throw error
        }
        if let expectedIdentity, before != expectedIdentity {
            throw ArchiveBrowserError.sourceChanged
        }
        guard before.size >= 0, UInt64(before.size) <= maximumArchiveBytes else {
            if !browsableExtension { return .unsupportedFormat }
            throw ArchiveBrowserError.archiveTooLarge
        }

        onArchiveOpen?()
        let descriptor = standardizedArchive.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard descriptor >= 0 else {
            let code = errno
            if !browsableExtension { return .unsupportedFormat }
            throw openingFailed(standardizedArchive, code)
        }
        defer { Darwin.close(descriptor) }
        var opened = stat()
        guard fstat(descriptor, &opened) == 0 else { throw FileManagerError.readFailed(standardizedArchive, errno) }
        guard Self.identity(from: opened) == before,
              (opened.st_mode & S_IFMT) == S_IFREG else {
            throw ArchiveBrowserError.sourceChanged
        }

        let quarantine = try FileQuarantine(of: descriptor, at: standardizedArchive, calls: quarantineCalls)

        let strictTAR = isSupportedExtension(standardizedArchive)
        guard let cancellation = cancellation ?? ArchiveScanCancellation() else {
            throw ArchiveBrowserError.readerUnavailable
        }
        let reader: OpaquePointer?
        if strictTAR {
            reader = rc_tar_reader_open_fd(descriptor, isGzip(standardizedArchive) ? 1 : 0, cancellation.pointer)
        } else {
            reader = rc_archive_reader_open_fd(descriptor, cancellation.pointer)
        }
        guard let reader else {
            if !browsableExtension { return .unsupportedFormat }
            throw ArchiveBrowserError.readerUnavailable
        }
        defer {
            if strictTAR { rc_tar_reader_close(reader) }
            else { rc_archive_reader_close(reader) }
        }

        let dirFD = directory.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard dirFD >= 0 else {
            throw FileManagerError.failedCheck(errno, at: directory, ArchiveBrowserError.destinationChanged)
        }
        defer { Darwin.close(dirFD) }
        let outputURL = URL(exactPath: directory.path + "/" + outputName)

        let targetNormalizedBytes = Array(memberPath.utf8)
        var rawEntries: [RawEntry] = []
        rawEntries.reserveCapacity(256)
        var totalScalars = 0
        var declaredTotal: UInt64 = 0
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var extractedURL: URL?
        var discardOutput = false
        defer {
            if discardOutput { _ = outputName.withCString { unlinkat(dirFD, $0, 0) } }
        }
        var foundNonRegular = false
        var checkedFirstHeader = false

        while true {
            if Task.isCancelled { cancellation.cancel() }
            try Task.checkCancellation()
            var cPath: UnsafePointer<CChar>?
            var type: Int32 = 0
            var size: Int64 = 0
            let status: Int32 = strictTAR
                ? rc_tar_reader_next_header(reader, &cPath, &type, &size, maximumExpandedBytes)
                : rc_archive_reader_next_header(reader, &cPath, &type, &size, maximumExpandedBytes)
            if !checkedFirstHeader {
                checkedFirstHeader = true
                if !browsableExtension {
                    guard status == 0 || status == 1,
                          let formatName = rc_archive_reader_format_name(reader) else {
                        return .unsupportedFormat
                    }
                    let detected = String(cString: formatName).lowercased()
                    if detected == "raw" || detected == "raw data" || detected == "empty" {
                        return .unsupportedFormat
                    }
                }
            }
            if status == 0 { break }
            guard status == 1 else {
                if Task.isCancelled { throw ArchiveBrowserError.cancelled }
                throw classifyBridgeError(reader)
            }
            guard rawEntries.count < maximumEntries else { throw ArchiveBrowserError.tooManyEntries }
            guard let cPath else { throw ArchiveBrowserError.invalidArchive }
            let bytes = Array(UnsafeBufferPointer(start: UnsafeRawPointer(cPath).assumingMemoryBound(to: UInt8.self), count: strlen(cPath)))
            guard let rawPath = String(bytes: bytes, encoding: .utf8) else { throw ArchiveBrowserError.undecodableEntry }
            let scalars = rawPath.unicodeScalars.count
            guard scalars <= maximumPathScalars else { throw ArchiveBrowserError.pathTooLong(rawPath) }
            totalScalars += scalars
            guard totalScalars <= maximumTotalPathScalars else { throw ArchiveBrowserError.pathDataLimit }
            let kind: ArchiveItem.Kind
            switch type {
            case Int32(RC_TAR_ENTRY_REGULAR): kind = .file
            case Int32(RC_TAR_ENTRY_DIRECTORY): kind = .directory
            case Int32(RC_TAR_ENTRY_LINK): kind = .link
            default: kind = .special
            }
            let declaredSize = UInt64(max(size, 0))
            rawEntries.append(RawEntry(bytes: bytes, display: rawPath, kind: kind, size: declaredSize))
            declaredTotal = try ArchiveSafetyPolicy.add(declaredSize, to: declaredTotal)
            if ArchiveSafetyPolicy.requiresConfirmation(expanded: declaredTotal, archive: UInt64(before.size)) {
                throw ArchiveBrowserError.expansionConfirmationRequired(declaredTotal)
            }

            let isZIP = rc_archive_reader_is_zip(reader) != 0
            let normalizedBytes = Self.normalizedEntryBytes(bytes, isDirectory: kind == .directory, isZIP: isZIP)
            let isTarget = normalizedBytes == targetNormalizedBytes && extractedURL == nil

            var outputFD: Int32 = -1
            if isTarget {
                if kind == .file {
                    guard declaredSize <= ArchiveCopyService.maximumFileBytes else {
                        throw ArchiveBrowserError.copyLimits
                    }
                    try ArchiveSafetyPolicy.requireSpace(declaredSize, available: ArchiveSafetyPolicy.availableBytes(dirFD, at: directory))
                    outputFD = outputName.withCString {
                        openat(dirFD, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                    }
                    guard outputFD >= 0 else { throw FileManagerError.writeFailed(outputURL, errno) }
                } else {
                    foundNonRegular = true
                }
            }

            var written: UInt64 = 0
            var readFailure: Error?
            while true {
                if Task.isCancelled { cancellation.cancel(); readFailure = ArchiveBrowserError.cancelled; break }
                let count = buffer.withUnsafeMutableBytes { raw in
                    strictTAR
                        ? rc_tar_reader_read_data(reader, raw.baseAddress, raw.count, maximumExpandedBytes)
                        : rc_archive_reader_read_data(reader, raw.baseAddress, raw.count, maximumExpandedBytes)
                }
                if count == 0 { break }
                guard count > 0 else { readFailure = classifyBridgeError(reader); break }
                if outputFD >= 0 {
                    let amount = UInt64(count)
                    guard amount <= ArchiveCopyService.maximumFileBytes - written else {
                        readFailure = ArchiveBrowserError.copyLimits
                        break
                    }
                    do {
                        try Self.writeBuffer(buffer, count: Int(count), to: outputFD, at: outputURL)
                        written += amount
                        progress?(written)
                    } catch {
                        readFailure = error
                        break
                    }
                }
            }
            if outputFD >= 0 {
                discardOutput = true
                defer { Darwin.close(outputFD) }
                if let readFailure { throw readFailure }
                guard written == declaredSize else { throw ArchiveBrowserError.invalidArchive }
                try markMember(quarantine, descriptor: outputFD, at: outputURL)
                extractedURL = directory.appendingPathComponent(outputName)
            } else if let readFailure {
                throw readFailure
            }
        }

        guard Self.identity(from: opened) == before,
              try identity(of: standardizedArchive) == before else {
            throw ArchiveBrowserError.sourceChanged
        }
        // Validate the full archive tree (duplicates, traversal, depth, ZIP rules)
        // before exposing any staged bytes to the viewer.
        _ = try buildTree(rawEntries, isZIP: rc_archive_reader_is_zip(reader) != 0)
        if let extractedURL {
            try FileQuarantine.requireUnchanged(quarantine, of: descriptor, at: standardizedArchive, calls: quarantineCalls)
            discardOutput = false
            return .extracted(extractedURL)
        }
        _ = foundNonRegular
        return .regularOnly
    }

    private static func extractValidatedSingleMember(
        archiveURL: URL,
        expectedIdentity: SourceIdentity,
        targetRawPath: Data,
        expectedSize: UInt64,
        expansionApproved: Bool,
        password: ArchivePassword?,
        outputName: String,
        into directory: URL,
        cancellation providedCancellation: ArchiveScanCancellation?,
        progress: (@Sendable (UInt64) -> Void)?,
        quarantineCalls: FileQuarantine.Calls,
        onArchiveOpen: (@Sendable () -> Void)?
    ) throws -> URL {
        try Task.checkCancellation()
        if !expansionApproved && ArchiveSafetyPolicy.requiresConfirmation(expanded: expectedSize, archive: UInt64(max(expectedIdentity.size, 0))) {
            throw ArchiveBrowserError.expansionConfirmationRequired(expectedSize)
        }
        onArchiveOpen?()
        let sourceFD = archiveURL.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard sourceFD >= 0 else {
            let code = errno
            throw FileManagerError.isFinding(code) ? ArchiveBrowserError.sourceChanged
                : FileManagerError.readFailed(archiveURL, code)
        }
        defer { Darwin.close(sourceFD) }
        var before = stat()
        guard fstat(sourceFD, &before) == 0 else { throw FileManagerError.readFailed(archiveURL, errno) }
        guard Self.identity(from: before) == expectedIdentity,
              try identity(of: archiveURL) == expectedIdentity else {
            throw ArchiveBrowserError.sourceChanged
        }

        let quarantine = try FileQuarantine(of: sourceFD, at: archiveURL, calls: quarantineCalls)

        let dirFD = directory.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) }
        guard dirFD >= 0 else {
            throw FileManagerError.failedCheck(errno, at: directory, ArchiveBrowserError.destinationChanged)
        }
        defer { Darwin.close(dirFD) }
        let outputURL = URL(exactPath: directory.path + "/" + outputName)
        try ArchiveSafetyPolicy.requireSpace(expectedSize, available: ArchiveSafetyPolicy.availableBytes(dirFD, at: directory))

        let strictTAR = isSupportedExtension(archiveURL)
        guard let cancellation = providedCancellation ?? ArchiveScanCancellation() else { throw ArchiveBrowserError.readerUnavailable }
        let reader: OpaquePointer? = strictTAR
            ? rc_tar_reader_open_fd(sourceFD, isGzip(archiveURL) ? 1 : 0, cancellation.pointer)
            : openReader(sourceFD, cancellation, password: password)
        guard let reader else { throw ArchiveBrowserError.readerUnavailable }
        defer {
            if strictTAR { rc_tar_reader_close(reader) }
            else { rc_archive_reader_close(reader) }
        }

        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        var extractedURL: URL?
        var discardOutput = false
        defer {
            if discardOutput { _ = outputName.withCString { unlinkat(dirFD, $0, 0) } }
        }
        while true {
            if Task.isCancelled { cancellation.cancel() }
            try Task.checkCancellation()
            var cPath: UnsafePointer<CChar>?
            var type: Int32 = 0
            var declared: Int64 = 0
            let status: Int32 = strictTAR
                ? rc_tar_reader_next_header(reader, &cPath, &type, &declared, maximumExpandedBytes)
                : rc_archive_reader_next_header(reader, &cPath, &type, &declared, maximumExpandedBytes)
            if status == 0 { break }
            guard status == 1, let cPath, declared >= 0 else {
                if Task.isCancelled { throw ArchiveBrowserError.cancelled }
                throw classifyBridgeError(reader)
            }
            let pathBytes = Data(bytes: cPath, count: strlen(cPath))
            let isTarget = pathBytes == targetRawPath
            var outputFD: Int32 = -1
            if isTarget {
                guard type == Int32(RC_TAR_ENTRY_REGULAR), UInt64(declared) == expectedSize else {
                    throw ArchiveBrowserError.sourceChanged
                }
                outputFD = outputName.withCString {
                    openat(dirFD, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o600)
                }
                guard outputFD >= 0 else { throw FileManagerError.writeFailed(outputURL, errno) }
            }
            var written: UInt64 = 0
            var readFailure: Error?
            while true {
                if Task.isCancelled { cancellation.cancel(); readFailure = ArchiveBrowserError.cancelled; break }
                let count = buffer.withUnsafeMutableBytes { raw in
                    strictTAR
                        ? rc_tar_reader_read_data(reader, raw.baseAddress, raw.count, maximumExpandedBytes)
                        : rc_archive_reader_read_data(reader, raw.baseAddress, raw.count, maximumExpandedBytes)
                }
                if count == 0 { break }
                guard count > 0 else { readFailure = classifyBridgeError(reader); break }
                if outputFD >= 0 {
                    let amount = UInt64(count)
                    guard amount <= ArchiveCopyService.maximumFileBytes - written else {
                        readFailure = ArchiveBrowserError.copyLimits
                        break
                    }
                    do {
                        try Self.writeBuffer(buffer, count: Int(count), to: outputFD, at: outputURL)
                        written += amount
                        progress?(written)
                    } catch {
                        readFailure = error
                        break
                    }
                }
            }
            if outputFD >= 0 {
                discardOutput = true
                defer { Darwin.close(outputFD) }
                if let readFailure { throw readFailure }
                guard written == expectedSize else { throw ArchiveBrowserError.invalidArchive }
                try markMember(quarantine, descriptor: outputFD, at: outputURL)
                extractedURL = directory.appendingPathComponent(outputName)
                break
            } else if let readFailure {
                throw readFailure
            }
        }

        var after = stat()
        guard let extractedURL else { throw ArchiveBrowserError.sourceChanged }
        guard fstat(sourceFD, &after) == 0 else { throw FileManagerError.readFailed(archiveURL, errno) }
        guard Self.identity(from: after) == expectedIdentity,
              try identity(of: archiveURL) == expectedIdentity else {
            throw ArchiveBrowserError.sourceChanged
        }
        try FileQuarantine.requireUnchanged(quarantine, of: sourceFD, at: archiveURL, calls: quarantineCalls)
        discardOutput = false
        return extractedURL
    }

    // A private copy can become the source of another extraction, so it must retain the mark.
    private static func markMember(_ quarantine: FileQuarantine?, descriptor: Int32, at url: URL) throws {
        if let quarantine, try !quarantine.mark(descriptor, url.path) {
            throw FileQuarantineError.failed(path: url.path, code: ENOTSUP)
        }
    }

    private static func normalizedEntryBytes(_ path: [UInt8], isDirectory: Bool, isZIP: Bool) -> [UInt8] {
        var body = (isDirectory && path.last == 47) ? Array(path.dropLast()) : path
        if !isZIP {
            while body.starts(with: [46, 47]) {
                body.removeFirst(2)
            }
        }
        return body
    }

    private static func writeBuffer(_ buffer: [UInt8], count: Int, to fd: Int32, at url: URL) throws {
        try buffer.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var offset = 0
            while offset < count {
                let amount = Darwin.write(fd, base.advanced(by: offset), count - offset)
                if amount < 0 && errno == EINTR { continue }
                guard amount > 0 else { throw FileManagerError.writeFailed(url, errno) }
                offset += amount
            }
        }
    }

    func items(in directoryKey: String) throws -> [ArchiveItem] {
        let current: SourceIdentity
        do { current = try Self.identity(of: archiveURL) } catch ArchiveBrowserError.notRegularFile {
            throw ArchiveBrowserError.sourceChanged
        }
        guard current == sourceIdentity else { throw ArchiveBrowserError.sourceChanged }
        return contents[data(fromKey: directoryKey), default: []]
    }

    func navigationKey(forArchivePath path: String) -> String { Self.key(for: Array(path.utf8)) }

    func components(for directoryKey: String) -> [String] {
        namesByPath[data(fromKey: directoryKey), default: []]
    }

    private struct RawEntry { let bytes: [UInt8]; let display: String; let kind: ArchiveItem.Kind; let size: UInt64; var modified: Date? = nil }
    private struct Node { let bytes: [UInt8]; let name: String; var kind: ArchiveItem.Kind; let size: UInt64; var explicit: Bool; var modified: Date? = nil }

    private static func buildTree(_ entries: [RawEntry], isZIP: Bool) throws -> (contents: [Data: [ArchiveItem]], names: [Data: [String]], rawPaths: [Data: Data]) {
        var nodes: [[UInt8]: Node] = [[]: Node(bytes: [], name: "", kind: .directory, size: 0, explicit: true)]
        var rawPaths: [Data: Data] = [:]
        var nodePathBytes = 0
        func checkNodeBudget(_ path: [UInt8]) throws {
            nodePathBytes += path.count
            guard nodes.count < 500_000, nodePathBytes <= 32_000_000 else { throw ArchiveBrowserError.pathDataLimit }
            if Task.isCancelled { throw ArchiveBrowserError.cancelled }
        }
        var zipPaths = Set<String>()
        for entry in entries {
            // Preserve the ZIP browser's rejection of ambiguous canonical names and
            // special entries. Links, in a ZIP as in a TAR, remain inert metadata rows.
            if isZIP {
                guard entry.kind == .file || entry.kind == .directory || entry.kind == .link else {
                    throw ArchiveBrowserError.unsupportedEntry(entry.display)
                }
                let path = entry.display.hasSuffix("/") ? String(entry.display.dropLast()) : entry.display
                guard zipPaths.insert(path).inserted else { throw ArchiveBrowserError.duplicateEntry(entry.display) }
            }
            let path = entry.bytes
            guard !path.isEmpty, path.first != 47, !path.contains(0), !path.contains(92) else {
                throw ArchiveBrowserError.unsafeEntry(entry.display)
            }
            let hasTrailingSlash = path.last == 47
            guard !hasTrailingSlash || entry.kind == .directory else { throw ArchiveBrowserError.unsafeEntry(entry.display) }
            var body = hasTrailingSlash ? Array(path.dropLast()) : path
            if !isZIP {
                while body.starts(with: [46, 47]) {
                    body.removeFirst(2)
                }
                if body == [46] {
                    guard entry.kind == .directory else { throw ArchiveBrowserError.unsafeEntry(entry.display) }
                    continue
                }
            }
            let components = split(body, delimiter: 47)
            guard !components.isEmpty, components.allSatisfy({ !$0.isEmpty && $0 != [46] && $0 != [46, 46] }) else {
                throw ArchiveBrowserError.unsafeEntry(entry.display)
            }
            if components[0].count >= 2, components[0][1] == 58,
               ((65...90).contains(components[0][0]) || (97...122).contains(components[0][0])) {
                throw ArchiveBrowserError.unsafeEntry(entry.display)
            }
            guard components.count <= maximumDepth else { throw ArchiveBrowserError.pathTooDeep(entry.display) }
            var parent: [UInt8] = []
            for component in components.dropLast() {
                let child = joined(parent, component)
                if let existing = nodes[child] {
                    guard existing.kind == .directory else { throw ArchiveBrowserError.duplicateEntry(entry.display) }
                } else {
                    try checkNodeBudget(child)
                    nodes[child] = Node(bytes: child, name: try decode(component), kind: .directory, size: 0, explicit: false)
                }
                parent = child
            }
            let full = body
            if let existing = nodes[full] {
                if entry.kind == .directory && existing.kind == .directory && !existing.explicit {
                    nodes[full] = Node(bytes: full, name: existing.name, kind: .directory, size: 0, explicit: true, modified: entry.modified)
                    rawPaths[Data(full)] = Data(entry.bytes)
                    continue
                }
                throw ArchiveBrowserError.duplicateEntry(entry.display)
            }
            try checkNodeBudget(full)
            nodes[full] = Node(bytes: full, name: try decode(components.last!), kind: entry.kind, size: entry.size, explicit: true,
                               modified: entry.modified)
            rawPaths[Data(full)] = Data(entry.bytes)
        }
        var contents: [Data: [ArchiveItem]] = [:]
        var names: [Data: [String]] = [Data(): []]
        for node in nodes.values where !node.bytes.isEmpty {
            let parts = split(node.bytes, delimiter: 47)
            let parentBytes = parts.dropLast().enumerated().reduce(into: [UInt8]()) { path, pair in
                if pair.offset > 0 { path.append(47) }
                path.append(contentsOf: pair.element)
            }
            let key = key(for: node.bytes)
            contents[Data(parentBytes), default: []].append(ArchiveItem(path: key, name: node.name, kind: node.kind, size: node.size,
                                                                          modified: node.modified))
            names[Data(node.bytes)] = parts.map { (try? decode($0)) ?? "" }
        }
        for key in contents.keys {
            contents[key]?.sort {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                let order = $0.name.localizedStandardCompare($1.name)
                return order == .orderedSame
                    ? Data($0.name.utf8).lexicographicallyPrecedes(Data($1.name.utf8))
                    : order == .orderedAscending
            }
        }
        return (contents, names, rawPaths)
    }

    private static func split(_ bytes: [UInt8], delimiter: UInt8) -> [[UInt8]] {
        var result: [[UInt8]] = [[]]
        for byte in bytes {
            if byte == delimiter { result.append([]) } else { result[result.count - 1].append(byte) }
        }
        return result
    }
    private static func joined(_ path: [UInt8], _ component: [UInt8]) -> [UInt8] {
        path.isEmpty ? component : path + [47] + component
    }
    private static func decode(_ bytes: [UInt8]) throws -> String {
        guard let value = String(bytes: bytes, encoding: .utf8), !value.unicodeScalars.contains(where: { $0.value == 0 }) else {
            throw ArchiveBrowserError.undecodableEntry
        }
        return value
    }
    private static func key(for bytes: [UInt8]) -> String { bytes.map { String(format: "%02x", $0) }.joined() }
    private func data(fromKey key: String) -> Data {
        var bytes: [UInt8] = []; var index = key.startIndex
        while index < key.endIndex {
            let end = key.index(index, offsetBy: 2, limitedBy: key.endIndex) ?? key.endIndex
            if let byte = UInt8(key[index..<end], radix: 16) { bytes.append(byte) }
            index = end
        }
        return Data(bytes)
    }
    private static func isGzip(_ url: URL) -> Bool {
        let name = url.lastPathComponent.lowercased()
        return name.hasSuffix(".tar.gz") || name.hasSuffix(".tgz")
    }
    /// Thrown only by `openIfArchive`: a compressed stream whose decoder is not linked in.
    /// The panel and extraction keep `ArchiveBrowserError.unsupportedCompression`.
    struct UnsupportedCompressionError: LocalizedError, Equatable {
        /// The codec named by the bridge ("Zstandard", "LZ4", "lzop", …), if any.
        let codec: String?
        var errorDescription: String? { ArchiveBrowserError.unsupportedCompression.errorDescription }
    }

    /// Reads the codec from the bridge's "<codec> compression codec is unsupported" detail.
    private static func unsupportedCodecName(_ reader: OpaquePointer) -> String? {
        guard let pointer = rc_archive_reader_error(reader) else { return nil }
        let detail = String(cString: pointer)
        let suffix = " compression codec is unsupported"
        guard detail.hasSuffix(suffix) else { return nil }
        let codec = String(detail.dropLast(suffix.count)).trimmingCharacters(in: .whitespaces)
        guard !codec.isEmpty else { return nil }
        // The bridge cannot tell the two apart from a skippable frame.
        return codec == "Zstandard or LZ4" ? "Zstandard/LZ4" : codec
    }

    private static func classifyBridgeError(_ reader: OpaquePointer) -> ArchiveBrowserError {
        if let encryption = ArchiveBrowserError.encryptionFailure(of: reader) { return encryption }
        guard let pointer = rc_archive_reader_error(reader) else { return .invalidArchive }
        let detail = String(cString: pointer).lowercased()
        if detail.contains("codec is unsupported") { return .unsupportedCompression }
        if detail.contains("memory limit") { return .decoderMemoryLimit }
        if detail.contains("input limit") { return .archiveTooLarge }
        if detail.contains("expanded") || detail.contains("limit") { return .expandedDataLimit }
        if detail.contains("cancel") { return .cancelled }
        return .invalidArchive
    }
    private static func openingFailed(_ archive: URL, _ code: Int32) -> Error {
        if code == ELOOP { return ArchiveBrowserError.notRegularFile }
        return FileManagerError.isFinding(code) ? ArchiveBrowserError.sourceChanged
            : FileManagerError.readFailed(archive, code)
    }
    static func identity(of url: URL) throws -> SourceIdentity {
        var value = stat()
        let code = url.path.withCString { lstat($0, &value) == 0 ? 0 : errno }
        guard code == 0 || FileManagerError.isFinding(code) else { throw FileManagerError.readFailed(url, code) }
        guard code == 0, (value.st_mode & S_IFMT) == S_IFREG else { throw ArchiveBrowserError.notRegularFile }
        return identity(from: value)
    }
    static func identity(from value: stat) -> SourceIdentity { SourceIdentity(value) }
    struct SourceIdentity: Equatable, Sendable {
        let device: UInt64; let inode: UInt64; let size: Int64
        let modifiedSeconds: Int64; let modifiedNanoseconds: Int64
        let changedSeconds: Int64; let changedNanoseconds: Int64
        init(_ value: stat) {
            device = UInt64(value.st_dev); inode = UInt64(value.st_ino); size = Int64(value.st_size)
            modifiedSeconds = Int64(value.st_mtimespec.tv_sec); modifiedNanoseconds = Int64(value.st_mtimespec.tv_nsec)
            changedSeconds = Int64(value.st_ctimespec.tv_sec); changedNanoseconds = Int64(value.st_ctimespec.tv_nsec)
        }
    }
}

enum ArchivePasswordRequest: Equatable { case required, incorrect }

@MainActor
@Observable
final class ArchiveBrowserModel: Identifiable {
    let id = UUID()
    let archiveURL: URL
    private(set) var detectedFormat: String?
    private(set) var detectedFilter: String?
    /// The panel says when ZIP entry names were converted from a legacy code page.
    private(set) var convertedLegacyNames = false
    private(set) var indexedEntries = 0
    private(set) var expansionToConfirm: UInt64?
    /// Set while an encrypted ZIP waits for its password; loading resumes on submit.
    private(set) var passwordRequest: ArchivePasswordRequest?
    private(set) var isLoading = true
    private(set) var errorMessage: String?
    private(set) var currentPath = ""
    private(set) var currentPathComponents: [String] = []
    private(set) var items: [ArchiveItem] = []
    var filterQuery = "" {
        didSet {
            if filterQuery.unicodeScalars.count > 256 {
                filterQuery = String(String.UnicodeScalarView(filterQuery.unicodeScalars.prefix(256)))
            }
        }
    }
    private(set) var isFilterPresented = false
    private(set) var filterFocusRequest = 0
    private(set) var shouldFocusFilterField = false
    private(set) var searchSelectionPath: String?
    private(set) var canGoBack = false
    private(set) var canGoForward = false
    func validateExtractionSource() throws {
        guard !isLoading, errorMessage == nil, let index else { throw ArchiveBrowserError.sourceChanged }
        _ = try index.items(in: currentPath)
    }

    @ObservationIgnored var onLoadCompleted: (() -> Void)?
    @ObservationIgnored var onNavigate: (([String]) -> Void)?
    @ObservationIgnored private var lastReportedPathComponents: [String] = []

    @ObservationIgnored private var index: ArchiveIndex?
    @ObservationIgnored private var backStack: [String] = []
    @ObservationIgnored private var forwardStack: [String] = []
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var workerTask: Task<ArchiveIndex, Error>?
    @ObservationIgnored private var cancellation: ArchiveScanCancellation?
    @ObservationIgnored private var dismissed = false
    @ObservationIgnored private var loadExpansionApproved = false
    /// Kept only while this archive is open; `dismiss()` drops it with the index.
    @ObservationIgnored private var password: ArchivePassword?
    private let initialMemberPath: String?
    var expansionApproved: Bool { index?.expansionApproved ?? false }
    /// The password the visible rows were read with, for extracting them.
    var archivePassword: ArchivePassword? { index?.password }

    @ObservationIgnored var visibleItemsRead: (() -> Void)?
    var visibleItems: [ArchiveItem] {
        visibleItemsRead?()
        guard !filterQuery.isEmpty else { return items }
        return items.filter { QuickSearch.matches(query: filterQuery, name: $0.name) }
    }
    var selectableFilePaths: Set<String> { Set(visibleItems.filter { $0.kind == .file }.map(\.path)) }
    func visibleSelection(from selection: Set<String>) -> Set<String> {
        selection.intersection(Set(visibleItems.map(\.path)))
    }
    func selectedVisibleItems(from selection: Set<String>) -> [ArchiveItem] {
        visibleItems.filter { selection.contains($0.path) }
    }
    var canGoParent: Bool { !currentPath.isEmpty }
    func openFilter(focus: Bool = true) {
        if !isFilterPresented { filterQuery = "" }
        isFilterPresented = true
        shouldFocusFilterField = focus
        if focus { filterFocusRequest += 1 }
    }
    func closeFilter() {
        isFilterPresented = false
        filterQuery = ""
        shouldFocusFilterField = false
    }
    func cancelFilter() {
        if !filterQuery.isEmpty { filterQuery = "" }
        else { closeFilter() }
    }

    init(archiveURL: URL, initialMemberPath: String? = nil) {
        self.archiveURL = archiveURL
        self.initialMemberPath = initialMemberPath
        startLoad(expansionApproved: false)
    }

    func approveExpansion() { expansionToConfirm = nil; startLoad(expansionApproved: true) }
    func submitPassword(_ value: String) {
        guard passwordRequest != nil, !dismissed, let password = ArchivePassword(value) else { return }
        passwordRequest = nil
        self.password = password
        startLoad(expansionApproved: loadExpansionApproved)
    }
    private func startLoad(expansionApproved: Bool) {
        loadExpansionApproved = expansionApproved
        let password = self.password
        let archiveURL = self.archiveURL
        let initialMemberPath = self.initialMemberPath
        let token = ArchiveScanCancellation()
        cancellation = token
        let reportProgress: @Sendable (Int) -> Void = { [weak self] count in
            Task { @MainActor [weak self] in self?.indexedEntries = count }
        }
        let worker = Task.detached(priority: .userInitiated) {
            try ArchiveIndex.open(archiveURL, cancellation: token, expansionApproved: expansionApproved, password: password,
                                  progress: reportProgress)
        }
        workerTask = worker
        loadTask = Task { [weak self] in
            do {
                let index = try await worker.value
                guard let self, !dismissed else { return }
                self.index = index
                self.detectedFormat = index.detectedFormat
                self.detectedFilter = index.detectedFilter
                self.convertedLegacyNames = index.convertedLegacyNames
                if let initialMemberPath {
                    let components = initialMemberPath.split(separator: "/").map(String.init)
                    if !components.isEmpty && components.allSatisfy({ !$0.isEmpty && $0 != "." && $0 != ".." }) {
                        let member = components.joined(separator: "/")
                        let parent = (member as NSString).deletingLastPathComponent
                        let parentPath = parent == "." ? "" : parent
                        self.currentPath = parentPath.isEmpty ? "" : index.navigationKey(forArchivePath: parentPath)
                        self.currentPathComponents = index.components(for: self.currentPath)
                        self.items = try index.items(in: self.currentPath)
                        self.searchSelectionPath = index.navigationKey(forArchivePath: member)
                    } else {
                        self.items = try index.items(in: "")
                    }
                } else {
                    self.items = try index.items(in: "")
                }
                self.isLoading = false
            } catch {
                guard let self, !dismissed else { return }
                if case ArchiveBrowserError.expansionConfirmationRequired(let expanded) = error {
                    self.expansionToConfirm = expanded
                } else if let error = error as? ArchiveBrowserError, error.asksForPassword {
                    // A wrong password is not kept for the next attempt.
                    self.password = nil
                    self.passwordRequest = error == .incorrectPassword ? .incorrect : .required
                } else {
                    self.errorMessage = error.localizedDescription
                    self.isLoading = false
                }
            }
            self?.loadTask = nil
            self?.workerTask = nil
            self?.cancellation = nil
            if self?.expansionToConfirm == nil && self?.passwordRequest == nil { self?.onLoadCompleted?() }
        }
    }
    deinit { cancellation?.cancel() }
    func viewerLoader(for item: ArchiveItem) -> ArchiveContentViewerLoader? {
        guard !isLoading, errorMessage == nil, items.contains(item), let index else { return nil }
        return ArchiveContentViewerLoader(archiveURL: archiveURL,
            memberPath: index.components(for: item.path).joined(separator: "/"),
            expectedIdentity: index.sourceIdentity,
            cachedIndex: index)
    }

    func extractionMembers(for selected: [ArchiveItem]) throws -> [(path: String, size: UInt64)] {
        try validateExtractionSource()
        guard let index, !selected.isEmpty else { throw ArchiveBrowserError.copySelection }
        let visible = Set(visibleItems)
        guard selected.allSatisfy(visible.contains) else {
            throw ArchiveBrowserError.copySelection
        }
        var pending = selected
        var members: [(path: String, size: UInt64)] = []
        while let item = pending.popLast() {
            guard item.kind == .file || item.kind == .directory else {
                throw ArchiveBrowserError.unsupportedEntry(item.name)
            }
            members.append((index.components(for: item.path).joined(separator: "/"), item.kind == .file ? item.size : 0))
            guard members.count <= ArchiveIndex.maximumEntries else { throw ArchiveBrowserError.tooManyEntries }
            if item.isDirectory { pending.append(contentsOf: try index.items(in: item.path)) }
        }
        return members
    }

    func cancelScan() {
        cancellation?.cancel(); workerTask?.cancel()
        if expansionToConfirm != nil || passwordRequest != nil {
            expansionToConfirm = nil; passwordRequest = nil
            errorMessage = ArchiveBrowserError.cancelled.localizedDescription
            isLoading = false; onLoadCompleted?()
        }
    }
    func dismiss() {
        dismissed = true; cancelScan(); loadTask?.cancel(); loadTask = nil; workerTask = nil
        password = nil; index = nil
    }
    func open(_ item: ArchiveItem) {
        guard !isLoading, errorMessage == nil, item.isDirectory, let index,
              let next = itemsAt(item.path, using: index) else { return }
        closeFilter()
        backStack.append(currentPath); currentPath = item.path; forwardStack.removeAll(); items = next
        currentPathComponents = index.components(for: item.path); updateNavigationState()
    }
    func goBack() { navigate(to: backStack.last, direction: .back) }
    func goForward() { navigate(to: forwardStack.last, direction: .forward) }
    func goToRoot() {
        guard currentPath != "", let index, let next = itemsAt("", using: index) else { return }
        closeFilter()
        backStack.append(currentPath); currentPath = ""; forwardStack.removeAll(); items = next
        currentPathComponents = []; updateNavigationState()
    }
    func goToBreadcrumb(_ components: [String]) {
        guard !isLoading, errorMessage == nil, let index else { return }
        let archivePath = components.joined(separator: "/")
        let target = archivePath.isEmpty ? "" : index.navigationKey(forArchivePath: archivePath)
        guard target != currentPath, let next = itemsAt(target, using: index) else { return }
        closeFilter()
        backStack.append(currentPath); currentPath = target; forwardStack.removeAll(); items = next
        currentPathComponents = index.components(for: target); updateNavigationState()
    }
    func goToParent() {
        guard canGoParent, let index else { return }
        let parentPath = currentPathComponents.dropLast().joined(separator: "/")
        let target = parentPath.isEmpty ? "" : index.navigationKey(forArchivePath: parentPath)
        guard let next = itemsAt(target, using: index) else { return }
        closeFilter()
        backStack.append(currentPath); currentPath = target; forwardStack.removeAll(); items = next
        currentPathComponents = index.components(for: target); updateNavigationState()
    }
    private enum NavigationDirection { case back, forward }
    private func navigate(to path: String?, direction: NavigationDirection) {
        guard let path, let index, let next = itemsAt(path, using: index) else { return }
        closeFilter()
        switch direction {
        case .back:
            backStack.removeLast()
            forwardStack.append(currentPath)
        case .forward:
            forwardStack.removeLast()
            backStack.append(currentPath)
        }
        currentPath = path; items = next
        currentPathComponents = index.components(for: path); updateNavigationState()
    }
    private func itemsAt(_ path: String, using index: ArchiveIndex) -> [ArchiveItem]? {
        do { return try index.items(in: path) } catch { errorMessage = error.localizedDescription; return nil }
    }
    private func updateNavigationState() {
        canGoBack = !backStack.isEmpty
        canGoForward = !forwardStack.isEmpty
        if currentPathComponents != lastReportedPathComponents {
            lastReportedPathComponents = currentPathComponents
            onNavigate?(currentPathComponents)
        }
    }
}
