import AppKit
import Combine
import Darwin
import Foundation
import SwiftUI

#if canImport(PDFKit)
import PDFKit
#endif

enum ContentViewerState: Sendable {
    case loading
    case directory([FileEntry])
    case text(ContentViewerText)
    case image(Data)
    case pdf(Data)
    case archive(ContentViewerArchive)
    case binary(ContentViewerBinary)
    case unsupported(String)
    case failed(String)
}

struct ContentViewerText: Sendable {
    let value: String
    let encoding: String
    let isTruncated: Bool
    let hex: String
    let hexIsTruncated: Bool
    let hexSource: ContentViewerHexSource?
    /// Some bytes could not be decoded and appear as replacement characters.
    let isLossy: Bool

    init(value: String, encoding: String, isTruncated: Bool, hex: String, hexIsTruncated: Bool,
         hexSource: ContentViewerHexSource? = nil, isLossy: Bool = false) {
        self.value = value
        self.encoding = encoding
        self.isTruncated = isTruncated
        self.hex = hex
        self.hexIsTruncated = hexIsTruncated
        self.hexSource = hexSource
        self.isLossy = isLossy
    }

    var statusText: String {
        let encodingText = isLossy ? L10n.string("viewer.text.lossyEncoding", encoding) : encoding
        return isTruncated ? L10n.string("viewer.text.truncatedEncoding", encodingText) : encodingText
    }
}

struct ContentViewerArchive: Sendable {
    let entries: [String]
    let isTruncated: Bool
}

struct ContentViewerBinary: Sendable {
    let size: Int64
    let modified: Date?
    let text: String
    let textIsTruncated: Bool
    let hex: String
    let isTruncated: Bool
    let hexSource: ContentViewerHexSource?
    /// Why the file is shown as raw bytes, e.g. an unsupported compression.
    let note: String?

    init(size: Int64, modified: Date?, text: String, textIsTruncated: Bool, hex: String,
         isTruncated: Bool, hexSource: ContentViewerHexSource? = nil, note: String? = nil) {
        self.size = size
        self.modified = modified
        self.text = text
        self.textIsTruncated = textIsTruncated
        self.hex = hex
        self.isTruncated = isTruncated
        self.hexSource = hexSource
        self.note = note
    }

    var statusText: String {
        let status = L10n.string(textIsTruncated ? "viewer.binary.textTruncated" : "viewer.binary.textStatus")
        guard let note else { return status }
        return note + " · " + status
    }
}

struct ContentViewerHexSource: Sendable {
    let url: URL
    let identity: FileObjectIdentity
    let byteCount: UInt64
}

struct ContentViewerHexPage: Equatable, Sendable {
    let offset: UInt64
    let byteCount: Int
    let totalBytes: UInt64
    let value: String

    var hasPrevious: Bool { offset > 0 }
    var hasNext: Bool { offset + UInt64(byteCount) < totalBytes }

    func rangeText(locale: Locale = .current) -> String {
        guard byteCount > 0 else { return L10n.string("viewer.hex.emptyRange", locale: locale) }
        return L10n.string("viewer.hex.range", locale: locale,
                           Int64(clamping: offset + 1), Int64(clamping: offset + UInt64(byteCount)),
                           Int64(clamping: totalBytes))
    }
}

enum ContentViewerHexPageReader {
    static func read(from source: ContentViewerHexSource, offset: UInt64) throws -> ContentViewerHexPage {
        guard source.url.isFileURL else { throw ContentViewerError.sourceChanged }
        let handle = try FileHandle(forReadingFrom: source.url)
        defer { try? handle.close() }

        let openedIdentity = try identity(of: handle)
        guard openedIdentity == source.identity,
              openedIdentity.kind == S_IFREG,
              openedIdentity.matches(at: source.url) else {
            throw ContentViewerError.sourceChanged
        }

        let length = try handle.seekToEnd()
        let pageOffset = min(offset, length)
        try handle.seek(toOffset: pageOffset)
        let byteCount = Int(min(UInt64(ContentViewerParser.maxHexBytes), length - pageOffset))
        let bytes = byteCount == 0 ? Data() : (try handle.read(upToCount: byteCount) ?? Data())
        let currentLength = try handle.seekToEnd()
        guard currentLength >= pageOffset,
              try identity(of: handle) == source.identity,
              source.identity.matches(at: source.url) else {
            throw ContentViewerError.sourceChanged
        }
        return ContentViewerHexPage(offset: pageOffset, byteCount: bytes.count, totalBytes: currentLength,
                                    value: ContentViewerParser.hexPreview(bytes, maxBytes: ContentViewerParser.maxHexBytes,
                                                                          startingOffset: pageOffset).value)
    }

    static func identity(of handle: FileHandle) throws -> FileObjectIdentity {
        var info = stat()
        guard fstat(handle.fileDescriptor, &info) == 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }
        return FileObjectIdentity(device: info.st_dev, inode: info.st_ino, kind: info.st_mode & S_IFMT,
                                  birthSeconds: Int64(info.st_birthtimespec.tv_sec),
                                  birthNanoseconds: Int64(info.st_birthtimespec.tv_nsec))
    }
}

enum ContentViewerDisplayMode: String, CaseIterable, Identifiable {
    case text
    case hex

    var id: String { rawValue }
}

enum ContentViewerError: LocalizedError, Equatable, Sendable {
    case missingFile
    case sourceChanged
    case tooLarge(String)
    case unsupported(String)
    case failed(String)

    var errorDescription: String? {
        switch self {
        case .missingFile:
            return L10n.string("viewer.error.missing")
        case .sourceChanged:
            return L10n.string("viewer.error.sourceChanged")
        case .tooLarge(let message), .unsupported(let message), .failed(let message):
            return message
        }
    }
}

/// Pure parsing and bounded-reading helpers used by the native viewer.
/// They deliberately never extract archives or invoke a shell.
enum ContentViewerParser {
    static let maxTextBytes = 5 * 1024 * 1024
    static let maxImageBytes = 50 * 1024 * 1024
    static let maxPDFBytes = 50 * 1024 * 1024
    static let maxHexBytes = 512
    static let maxArchiveEntries = 10_000
    static let maxArchiveOutputBytes = 2 * 1024 * 1024

    static let textExtensions: Set<String> = [
        "c", "cc", "cpp", "css", "csv", "go", "h", "hpp", "html", "java",
        "js", "json", "log", "md", "m", "mm", "plist", "py", "rb", "rs",
        "sh", "swift", "toml", "ts", "txt", "xml", "yaml", "yml"
    ]

    static func archiveFormat(for url: URL) -> ArchiveFormat? {
        let name = url.lastPathComponent.lowercased()
        if name.hasSuffix(".tar.gz") || name.hasSuffix(".tgz") { return .tarGz }
        if name.hasSuffix(".tar") { return .tar }
        if name.hasSuffix(".zip") { return .zip }
        return nil
    }

    static func isPDF(_ url: URL) -> Bool {
        url.pathExtension.lowercased() == "pdf"
    }

    static func isImage(_ url: URL) -> Bool {
        ["png", "jpg", "jpeg", "gif", "tif", "tiff", "heic", "webp", "bmp"].contains(url.pathExtension.lowercased())
    }

    static func isLikelyText(_ data: Data, url: URL) -> Bool {
        if textExtensions.contains(url.pathExtension.lowercased()) { return true }
        return !data.prefix(4096).contains(0)
    }

    /// Decodes text for the viewer; it always returns something to show.
    /// Unicode (BOM, strict UTF-8, BOM-less UTF-16) wins first; then a mostly UTF-8
    /// file keeps its valid characters; then the native legacy-encoding detection;
    /// and finally lossy UTF-8, which the status reports as lossy.
    static func decodeText(_ data: Data) -> (value: String, encoding: String, isLossy: Bool) {
        if data.starts(with: [0xFF, 0xFE]) {
            return (String(data: data.dropFirst(2), encoding: .utf16LittleEndian) ?? "", "UTF-16 LE", false)
        }
        if data.starts(with: [0xFE, 0xFF]) {
            return (String(data: data.dropFirst(2), encoding: .utf16BigEndian) ?? "", "UTF-16 BE", false)
        }
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            return (String(data: data.dropFirst(3), encoding: .utf8) ?? "", "UTF-8", false)
        }
        if let value = String(data: data, encoding: .utf8) {
            return (value, "UTF-8", false)
        }
        if let utf16Encoding = likelyBOMlessUTF16Encoding(for: data),
           let value = String(data: data, encoding: utf16Encoding.encoding) {
            return (value, utf16Encoding.name, false)
        }
        if !isMostlyUTF8(data), let legacy = detectLegacyEncoding(data) {
            return legacy
        }
        return (String(decoding: data, as: UTF8.self), "UTF-8", true)
    }

    /// True when invalid UTF-8 bytes are only occasional damage in UTF-8 text:
    /// more valid multi-byte sequences than invalid ones. In single-byte legacy text
    /// (e.g. Windows-1250) nearly every accented letter is an invalid sequence and
    /// accidental valid pairs are rare (Ú Ž = DA 8E is one), so such text falls
    /// through to the native detection.
    static func isMostlyUTF8(_ data: Data) -> Bool {
        var multiByte = 0
        var invalid = 0
        var iterator = data.makeIterator()
        var decoder = UTF8()
        decoding: while true {
            switch decoder.decode(&iterator) {
            case .scalarValue(let scalar): if scalar.value >= 0x80 { multiByte += 1 }
            case .error: invalid += 1
            case .emptyInput: break decoding
            }
        }
        return multiByte > invalid
    }

    /// Native Foundation detection; Central European encodings are suggested
    /// first so Windows-1250 bytes such as 0x8A/0x9A/0x9D/0x9E (Š/š/ť/ž) do not
    /// lose to ISO Latin 2. Lossy results are reported as lossy.
    private static func detectLegacyEncoding(_ data: Data) -> (value: String, encoding: String, isLossy: Bool)? {
        var converted: NSString?
        var usedLossy = ObjCBool(false)
        let options: [StringEncodingDetectionOptionsKey: Any] = [
            .suggestedEncodingsKey: [String.Encoding.windowsCP1250.rawValue, String.Encoding.isoLatin2.rawValue],
            .allowLossyKey: true
        ]
        let rawValue = NSString.stringEncoding(for: data, encodingOptions: options,
                                               convertedString: &converted, usedLossyConversion: &usedLossy)
        guard rawValue != 0, let converted else { return nil }
        let encoding = String.Encoding(rawValue: rawValue)
        // Strict UTF-8 already failed, so a UTF-8 guess is lossy UTF-8: leave it to the caller.
        guard encoding != .utf8 else { return nil }
        return (converted as String, String.localizedName(of: encoding), usedLossy.boolValue)
    }

    /// Trims a trailing incomplete multi-byte UTF-8 sequence (1–3 bytes) caused by byte-boundary truncation.
    static func trimTrailingIncompleteUTF8(_ data: Data) -> Data {
        guard !data.isEmpty else { return data }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            return data
        }
        var index = data.endIndex
        var continuationCount = 0
        while index > data.startIndex && continuationCount < 4 {
            let previous = data.index(before: index)
            if (data[previous] & 0xC0) == 0x80 {
                continuationCount += 1
                index = previous
            } else {
                break
            }
        }
        guard index > data.startIndex, continuationCount <= 3 else { return data }
        let leadIndex = data.index(before: index)
        let expectedLength: Int
        switch data[leadIndex] {
        case 0xC2...0xDF: expectedLength = 2
        case 0xE0...0xEF: expectedLength = 3
        case 0xF0...0xF4: expectedLength = 4
        default: return data
        }
        guard 1 + continuationCount < expectedLength else { return data }
        let trimmed = Data(data[..<leadIndex])
        return String(data: trimmed, encoding: .utf8) != nil ? trimmed : data
    }

    private static func likelyBOMlessUTF16Encoding(for data: Data) -> (encoding: String.Encoding, name: String)? {
        let sample = data.prefix(4096)
        guard sample.count >= 2, sample.count.isMultiple(of: 2), sample.contains(0) else {
            return nil
        }
        var evenNulls = 0
        var oddNulls = 0
        for (offset, byte) in sample.enumerated() where byte == 0 {
            if offset.isMultiple(of: 2) {
                evenNulls += 1
            } else {
                oddNulls += 1
            }
        }
        if oddNulls > 0 && oddNulls > evenNulls * 2 {
            return (.utf16LittleEndian, "UTF-16 LE")
        }
        if evenNulls > 0 && evenNulls > oddNulls * 2 {
            return (.utf16BigEndian, "UTF-16 BE")
        }
        return nil
    }

    static func hexPreview(_ data: Data, maxBytes: Int = maxHexBytes,
                           startingOffset: UInt64 = 0) -> (value: String, isTruncated: Bool) {
        let bytes = Array(data.prefix(maxBytes))
        var lines: [String] = []
        for (offset, chunk) in stride(from: 0, to: bytes.count, by: 16).map({ ($0, Array(bytes[$0..<min($0 + 16, bytes.count)])) }) {
            let hex = chunk.map { String(format: "%02X", $0) }.joined(separator: " ")
            let ascii = chunk.map { byte -> Character in
                byte >= 32 && byte < 127 ? Character(UnicodeScalar(byte)) : "."
            }
            let paddedHex = hex.padding(toLength: 47, withPad: " ", startingAt: 0)
            lines.append(String(format: "%08llX  %@  %@", startingOffset + UInt64(offset), paddedHex, String(ascii)))
        }
        return (lines.joined(separator: "\n"), data.count > maxBytes)
    }
}

protocol ContentViewerLoading: Sendable {
    func load(_ entry: FileEntry) async throws -> ContentViewerState
    /// A loader that downloads first reports the bytes received so far (#198).
    func load(_ entry: FileEntry, received: @escaping @Sendable (Int64) -> Void) async throws -> ContentViewerState
}

extension ContentViewerLoading {
    func load(_ entry: FileEntry, received: @escaping @Sendable (Int64) -> Void) async throws -> ContentViewerState {
        try await load(entry)
    }
}

/// How much of a remote file the viewer has downloaded (#198).
struct ContentViewerDownload: Equatable, Sendable {
    var received: Int64
    let total: Int64?
}

/// The private copy of one FTP or SFTP file that a viewer shows (#198). It lives in its own
/// UUID folder (0700) inside the app's viewer folder (0700) and keeps the remote name, so the
/// viewer detects its type as for a local file. Only that folder and the file downloaded into
/// it are ever removed, each after checking its identity; at quit also the regular files that a
/// download still running left in that folder. A leftover after a crash stays.
final class RemoteViewerFile: @unchecked Sendable {
    static var defaultRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("RangeCommander-RemoteViewer", isDirectory: true)
    }

    static var nestedArchiveDefaultRoot: URL {
        FileManager.default.temporaryDirectory.appendingPathComponent("RangeCommander-NestedArchive", isDirectory: true)
    }

    private struct Owned { let url: URL; let identity: FileObjectIdentity }
    private let root: URL
    private let lock = NSLock()
    private var folder: Owned?
    private var file: Owned?
    /// The name of the adopted download after another item took its place; never removed.
    private var replacedName: String?
    private var isDiscarded = false

    init(root: URL = RemoteViewerFile.defaultRoot) { self.root = root }

    /// Creates this viewer's private folder and returns where the download goes.
    func prepare(named name: String) throws -> URL {
        try RemotePath.validateName(name)
        try Self.preparePrivateRoot(root)
        let url = root.appendingPathComponent(UUID().uuidString, isDirectory: true)
        guard Darwin.mkdir(url.path, 0o700) == 0 else { throw Self.posixError() }
        let owned = Owned(url: url, identity: try FileObjectIdentity.capture(at: url))
        let discarded = lock.withLock {
            if !isDiscarded { folder = owned }
            return isDiscarded
        }
        guard !discarded else {
            if owned.identity.matches(at: url) { _ = Darwin.rmdir(url.path) }
            throw CancellationError()
        }
        return url.appendingPathComponent(name)
    }

    /// Takes over the finished download: a regular file, never a link, readable only by the user.
    /// The file is recorded as soon as it is known to be a regular file, so that any later failure
    /// or cancellation removes it through `discard`.
    func adopt(_ url: URL) throws {
        let descriptor = Darwin.open(url.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC)
        guard descriptor >= 0 else { throw Self.posixError() }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0 else { throw Self.posixError() }
        guard info.st_mode & S_IFMT == S_IFREG else { throw ContentViewerError.sourceChanged }
        let owned = Owned(url: url, identity: FileObjectIdentity(info))
        let discarded = lock.withLock {
            if !isDiscarded { file = owned }
            return isDiscarded
        }
        guard !discarded else {
            if owned.identity.matches(at: url) { _ = Darwin.unlink(url.path) }
            discard()
            throw CancellationError()
        }
        guard fchmod(descriptor, 0o600) == 0 else { throw Self.posixError() }
    }

    /// A remote edit (#219): the regular file that the app has just verified at the downloaded name,
    /// such as the one an editor saved in its place, is the one `discard` may remove from now on.
    func reown(_ identity: FileObjectIdentity) {
        lock.withLock {
            guard !isDiscarded, let current = file else { return }
            file = Owned(url: current.url, identity: identity)
        }
    }

    /// Removes this viewer's file and folder, each only while it is still the item created here.
    /// A folder that a cancelled download still writes into is removed by its next call.
    /// `includingPartialDownloads` (quit only, Audit #198) first removes the other regular files
    /// directly in the folder, such as the hidden file of a download that still runs.
    func discard(includingPartialDownloads: Bool = false) {
        let (file, folder) = lock.withLock {
            isDiscarded = true
            defer { self.file = nil }
            return (self.file, self.folder)
        }
        if let file {
            if file.identity.matches(at: file.url) { _ = Darwin.unlink(file.url.path) }
            else { lock.withLock { replacedName = file.url.lastPathComponent } }
        }
        guard let folder else { return }
        if includingPartialDownloads { removeRegularFiles(in: folder) }
        if folder.identity.matches(at: folder.url), Darwin.rmdir(folder.url.path) != 0, errno == ENOTEMPTY { return }
        lock.withLock { self.folder = nil }
    }

    /// Only through the folder opened without following a link and checked by its identity;
    /// no recursion, and a link or folder inside stays.
    private func removeRegularFiles(in folder: Owned) {
        let descriptor = Darwin.open(folder.url.path, O_RDONLY | O_NOFOLLOW | O_DIRECTORY | O_CLOEXEC)
        guard descriptor >= 0 else { return }
        defer { Darwin.close(descriptor) }
        var info = stat()
        guard fstat(descriptor, &info) == 0, FileObjectIdentity(info) == folder.identity,
              let names = try? FileManager.default.contentsOfDirectory(atPath: folder.url.path) else { return }
        let kept = lock.withLock { replacedName }
        for name in names where name != kept {
            var child = stat()
            guard fstatat(descriptor, name, &child, AT_SYMLINK_NOFOLLOW) == 0, child.st_mode & S_IFMT == S_IFREG else { continue }
            _ = unlinkat(descriptor, name, 0)
        }
    }

    /// The app's viewer folder: a real folder of this user, private to them.
    private static func preparePrivateRoot(_ root: URL) throws {
        if Darwin.mkdir(root.path, 0o700) != 0, errno != EEXIST { throw posixError() }
        var info = stat()
        guard lstat(root.path, &info) == 0 else { throw posixError() }
        guard info.st_mode & S_IFMT == S_IFDIR, info.st_uid == geteuid() else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(EPERM), userInfo: [NSFilePathErrorKey: root.path])
        }
        if info.st_mode & 0o077 != 0, chmod(root.path, 0o700) != 0 { throw posixError() }
    }

    private static func posixError() -> NSError { NSError(domain: NSPOSIXErrorDomain, code: Int(errno)) }
}

/// Owns one private temporary copy of a nested archive (backed by `RemoteViewerFile`)
/// and defers deletion while an active operation (F5, extract, test, F3) still reads it (#224).
final class NestedArchiveCopy: @unchecked Sendable {
    let file: RemoteViewerFile
    let archiveURL: URL
    private let lock = NSLock()
    private var activeReaders = 0
    private var discardRequested = false
    private var isDiscarded = false

    init(file: RemoteViewerFile, archiveURL: URL) {
        self.file = file
        self.archiveURL = archiveURL.standardizedFileURL
    }

    func retainReader() -> Bool {
        lock.withLock {
            guard !isDiscarded else { return false }
            activeReaders += 1
            return true
        }
    }

    func releaseReader() {
        let shouldDiscard: Bool = lock.withLock {
            activeReaders = max(0, activeReaders - 1)
            guard discardRequested, activeReaders == 0, !isDiscarded else { return false }
            isDiscarded = true
            return true
        }
        if shouldDiscard { file.discard(includingPartialDownloads: true) }
    }

    func requestDiscard() {
        let shouldDiscard: Bool = lock.withLock {
            discardRequested = true
            guard activeReaders == 0, !isDiscarded else { return false }
            isDiscarded = true
            return true
        }
        if shouldDiscard { file.discard(includingPartialDownloads: true) }
    }

    func discardForQuit() {
        let shouldDiscard: Bool = lock.withLock {
            discardRequested = true
            guard !isDiscarded else { return false }
            isDiscarded = true
            return true
        }
        if shouldDiscard { file.discard(includingPartialDownloads: true) }
    }
}

/// Scoped reader lease for a `NestedArchiveCopy`; guarantees exactly-once release.
final class NestedArchiveLease: @unchecked Sendable {
    private let copy: NestedArchiveCopy
    private let lock = NSLock()
    private var released = false

    init?(_ copy: NestedArchiveCopy) {
        guard copy.retainReader() else { return nil }
        self.copy = copy
    }

    func release() {
        let shouldRelease = lock.withLock {
            guard !released else { return false }
            released = true
            return true
        }
        if shouldRelease { copy.releaseReader() }
    }

    deinit { release() }
}

/// Downloads one FTP or SFTP file through the existing transfer service, then shows it like a
/// local file (#198). A selected link to a file is read as its target, as in #190.
struct RemoteContentViewerLoader: ContentViewerLoading, Sendable {
    let service: any RemoteTransferService
    let path: String
    let followsLink: Bool
    let file: RemoteViewerFile

    func load(_ entry: FileEntry) async throws -> ContentViewerState {
        try await load(entry, received: { _ in })
    }

    func load(_ entry: FileEntry, received: @escaping @Sendable (Int64) -> Void) async throws -> ContentViewerState {
        let local: URL
        do {
            try Task.checkCancellation()
            local = try file.prepare(named: entry.name)
            try await NetworkTransferProgress.$current.withValue(received) {
                if followsLink { try await service.readLinkedFile(path, to: local, quarantine: service.quarantine) }
                else { try await service.read(path, to: local, quarantine: service.quarantine) }
            }
            // A published download is taken over before anything else can fail or be
            // cancelled, so that `discard` below removes it too (tester #198).
            try file.adopt(local)
            try Task.checkCancellation()
        } catch {
            file.discard()
            throw error
        }
        return try await ContentViewerLoader().load(try FileEntry(url: local))
    }
}

/// Extracts a single archive member into a private, disposable directory in one
/// archive read pass. Only the viewer reads this file; it is never published into either panel.
struct ArchiveContentViewerLoader: ContentViewerLoading, Sendable {
    let archiveURL: URL
    let memberPath: String
    var expectedIdentity: ArchiveIndex.SourceIdentity? = nil
    var cachedIndex: ArchiveIndex? = nil
    var sourceLease: NestedArchiveLease? = nil
    var onArchiveOpen: (@Sendable () -> Void)? = nil

    func load(_ entry: FileEntry) async throws -> ContentViewerState {
        defer { sourceLease?.release() }
        try Task.checkCancellation()
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("RangeCommander-Viewer-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false,
                                               attributes: [.posixPermissions: 0o700])
        defer { try? FileManager.default.removeItem(at: directory) }
        let extraction = try ArchiveIndex.extractMemberForViewer(
            archiveURL: archiveURL,
            memberPath: memberPath,
            expectedIdentity: expectedIdentity,
            cachedIndex: cachedIndex,
            into: directory,
            onArchiveOpen: onArchiveOpen
        )
        let stagedURL: URL
        switch extraction {
        case .extracted(let url):
            stagedURL = url
        case .unsupportedFormat:
            return .unsupported(L10n.string("archive.viewer.format"))
        case .regularOnly:
            return .unsupported(L10n.string("archive.viewer.regularOnly"))
        }
        try Task.checkCancellation()
        let state = try await ContentViewerLoader().load(FileEntry(url: stagedURL))
        switch state {
        case .text(let text):
            return .text(ContentViewerText(value: text.value, encoding: text.encoding, isTruncated: text.isTruncated,
                                           hex: text.hex, hexIsTruncated: text.hexIsTruncated, isLossy: text.isLossy))
        case .binary(let binary):
            return .binary(ContentViewerBinary(size: binary.size, modified: binary.modified, text: binary.text,
                                               textIsTruncated: binary.textIsTruncated, hex: binary.hex,
                                               isTruncated: binary.isTruncated, note: binary.note))
        default:
            return state
        }
    }
}

struct ContentViewerLoader: ContentViewerLoading, Sendable {
    var onArchiveOpen: (@Sendable () -> Void)? = nil

    func load(_ entry: FileEntry) async throws -> ContentViewerState {
        try Task.checkCancellation()
        let standardizedURL = entry.url.standardizedFileURL
        let resolvedURL = entry.url.resolvingSymlinksInPath().standardizedFileURL
        let isSymlink = standardizedURL.path != resolvedURL.path
        var isDirectory = ObjCBool(false)
        guard FileManager.default.fileExists(atPath: resolvedURL.path, isDirectory: &isDirectory) else {
            if isSymlink {
                return .unsupported(L10n.string("viewer.error.linkUnavailable"))
            }
            throw ContentViewerError.missingFile
        }

        if isDirectory.boolValue {
            guard !isSymlink else {
                return .unsupported(L10n.string("viewer.error.linkDirectory"))
            }
            return .directory(try readDirectory(resolvedURL))
        }

        let url = resolvedURL
        do {
            if ArchiveIndex.isBrowsableExtension(url) {
                return .archive(try listArchive(from: try ArchiveIndex.open(url, onArchiveOpen: onArchiveOpen)))
            }
            if let archiveIndex = try ArchiveIndex.openIfArchive(url, onArchiveOpen: onArchiveOpen) {
                return .archive(try listArchive(from: archiveIndex))
            }
        } catch let error as ArchiveIndex.UnsupportedCompressionError {
            return try binaryState(entry: entry, url: url, note: Self.unsupportedCompressionNote(codec: error.codec))
        } catch ArchiveBrowserError.passwordRequired {
            // The viewer has no prompt of its own; the panel asks for the password.
            return .unsupported(L10n.string("archive.viewer.passwordProtected"))
        }
        if ContentViewerParser.isPDF(url) {
            guard entry.size <= Int64(ContentViewerParser.maxPDFBytes) else {
                return .unsupported(L10n.string("viewer.error.pdfTooLarge"))
            }
            return .pdf(try Data(contentsOf: url, options: [.mappedIfSafe]))
        }
        if ContentViewerParser.isImage(url) {
            guard entry.size <= Int64(ContentViewerParser.maxImageBytes) else {
                return .unsupported(L10n.string("viewer.error.imageTooLarge"))
            }
            return .image(try Data(contentsOf: url, options: [.mappedIfSafe]))
        }

        let readResult = try readPrefix(from: url, count: ContentViewerParser.maxTextBytes + 1)
        let sample = readResult.data
        if ContentViewerParser.isLikelyText(sample, url: url) {
            let isTruncated = sample.count > ContentViewerParser.maxTextBytes
            let rawBounded = Data(sample.prefix(ContentViewerParser.maxTextBytes))
            let bounded = isTruncated ? ContentViewerParser.trimTrailingIncompleteUTF8(rawBounded) : rawBounded
            let decoded = ContentViewerParser.decodeText(bounded)
            let hex = ContentViewerParser.hexPreview(bounded)
            return .text(ContentViewerText(value: decoded.value, encoding: decoded.encoding, isTruncated: isTruncated,
                                           hex: hex.value, hexIsTruncated: hex.isTruncated, hexSource: readResult.source,
                                           isLossy: decoded.isLossy))
        }
        return try binaryState(entry: entry, url: url, note: nil, readResult: readResult)
    }

    private func binaryState(entry: FileEntry, url: URL, note: String?,
                             readResult: (data: Data, source: ContentViewerHexSource)? = nil) throws -> ContentViewerState {
        let readResult = try readResult ?? readPrefix(from: url, count: ContentViewerParser.maxTextBytes + 1)
        let sample = readResult.data
        let bounded = Data(sample.prefix(ContentViewerParser.maxTextBytes))
        let hexData = Data(bounded.prefix(ContentViewerParser.maxHexBytes + 1))
        let hex = ContentViewerParser.hexPreview(hexData, maxBytes: ContentViewerParser.maxHexBytes)
        return .binary(ContentViewerBinary(size: entry.size, modified: entry.modified,
                                           text: String(decoding: bounded, as: UTF8.self),
                                           textIsTruncated: sample.count > ContentViewerParser.maxTextBytes,
                                           hex: hex.value, isTruncated: hex.isTruncated, hexSource: readResult.source,
                                           note: note))
    }

    /// A compressed stream without an in-process decoder is not an archive F3 can
    /// list; its raw bytes stay available in Hex and the status names the codec.
    static func unsupportedCompressionNote(codec: String?) -> String {
        guard let codec else { return L10n.string("viewer.binary.unsupportedCompressionUnnamed") }
        return L10n.string("viewer.binary.unsupportedCompression", codec)
    }

    private func readPrefix(from url: URL, count: Int) throws -> (data: Data, source: ContentViewerHexSource) {
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        let identity = try ContentViewerHexPageReader.identity(of: handle)
        guard identity.kind == S_IFREG, identity.matches(at: url) else { throw ContentViewerError.sourceChanged }
        let byteCount = try handle.seekToEnd()
        try handle.seek(toOffset: 0)
        let data = try handle.read(upToCount: count) ?? Data()
        guard identity.matches(at: url) else { throw ContentViewerError.sourceChanged }
        return (data, ContentViewerHexSource(url: url, identity: identity, byteCount: byteCount))
    }

    private func readDirectory(_ url: URL) throws -> [FileEntry] {
        let options: FileManager.DirectoryEnumerationOptions = [.skipsHiddenFiles]
        let urls = try FileManager.default.contentsOfDirectory(
            at: url.resolvingSymlinksInPath().standardizedFileURL,
            includingPropertiesForKeys: [.isDirectoryKey, .isHiddenKey, .fileSizeKey, .contentModificationDateKey],
            options: options
        )
        return urls.compactMap { try? FileEntry(url: $0) }
            .sorted {
                if $0.isDirectory != $1.isDirectory { return $0.isDirectory }
                return $0.name.localizedStandardCompare($1.name) == .orderedAscending
            }
    }

    private func listArchive(from index: ArchiveIndex) throws -> ContentViewerArchive {
        var entries: [String] = []
        func visit(_ key: String, prefix: String) throws {
            for item in try index.items(in: key) {
                let name = prefix + item.name
                entries.append(name + (item.isDirectory ? "/" : ""))
                if item.isDirectory { try visit(item.path, prefix: name + "/") }
            }
        }
        try visit("", prefix: "")
        return ContentViewerArchive(entries: entries, isTruncated: false)
    }
}

@MainActor
final class ContentViewerModel: ObservableObject, Identifiable {
    let id = UUID()
    let entry: FileEntry
    private let loader: any ContentViewerLoading
    @Published private(set) var state: ContentViewerState = .loading
    @Published var displayMode: ContentViewerDisplayMode = .text
    @Published private(set) var hexPage: ContentViewerHexPage?
    @Published private(set) var isLoadingHexPage = false
    @Published private(set) var hexPageError: String?
    private var loadingTask: Task<Void, Never>?
    private var hexPageTask: Task<Void, Never>?
    private var hexPageRequestID: UUID?
    private var hexSource: ContentViewerHexSource?
    private var hasStartedLoading = false
    private var acceptsResults = true
    private var cancelSourceObservation: (() -> Void)?
    private(set) var archiveSourceTabID: UUID?
    /// The download of a remote file while it runs (#198); nil for every other viewer.
    @Published private(set) var download: ContentViewerDownload?
    private let temporaryFile: RemoteViewerFile?

    init(entry: FileEntry, loader: any ContentViewerLoading = ContentViewerLoader()) {
        self.entry = entry
        self.loader = loader
        self.temporaryFile = nil
    }

    /// A viewer of a remote file that `loader` downloads into `temporaryFile` (#198).
    init(entry: FileEntry, loader: RemoteContentViewerLoader, downloadTotal: Int64?) {
        self.entry = entry
        self.loader = loader
        self.temporaryFile = loader.file
        self.download = ContentViewerDownload(received: 0, total: downloadTotal)
    }

    /// Removes this viewer's downloaded copy; the viewer is closing or, with
    /// `includingPartialDownloads`, the app quits.
    func discardTemporaryFile(includingPartialDownloads: Bool = false) {
        temporaryFile?.discard(includingPartialDownloads: includingPartialDownloads)
    }

    private func reportDownloaded(_ bytes: Int64) {
        guard acceptsResults, case .loading = state, let current = download, bytes > current.received else { return }
        download?.received = bytes
    }

    /// Starts the viewer exactly once for this model instance.
    ///
    /// The task is owned by the model rather than by SwiftUI's view task
    /// modifier. This keeps the load alive across window body updates while
    /// the bounded file work itself runs off the main actor.
    func startLoading() {
        guard acceptsResults, !hasStartedLoading, loadingTask == nil else { return }
        hasStartedLoading = true
        state = .loading

        let entry = entry
        let loader = loader
        let throttle = ContentViewerProgressThrottle()
        let received: @Sendable (Int64) -> Void = { [weak self] bytes in
            guard throttle.admits() else { return }
            Task { @MainActor [weak self] in self?.reportDownloaded(bytes) }
        }
        loadingTask = Task.detached(priority: .userInitiated) { [weak self, entry, loader] in
            do {
                let loadedState = try await loader.load(entry, received: received)
                try Task.checkCancellation()
                await MainActor.run { [weak self] in
                    self?.finishLoading(with: .success(loadedState))
                }
            } catch is CancellationError {
                await MainActor.run { [weak self] in
                    self?.finishLoading(with: .cancelled)
                }
            } catch {
                await MainActor.run { [weak self] in
                    self?.finishLoading(with: .failure(error.localizedDescription))
                }
            }
        }
    }

    func cancelLoading() {
        acceptsResults = false
        cancelSourceObservation?()
        cancelSourceObservation = nil
        loadingTask?.cancel()
        loadingTask = nil
        hexPageTask?.cancel()
        hexPageTask = nil
        hexPageRequestID = nil
        isLoadingHexPage = false
    }

    func observeArchive(in panel: PanelModel, browser: ArchiveBrowserModel) {
        cancelSourceObservation?()
        archiveSourceTabID = panel.id
        cancelSourceObservation = panel.observeArchiveBrowserChanges { [weak self, weak browser] current in
            guard let browser, current === browser else {
                self?.invalidateSource(message: L10n.string("viewer.error.archiveClosed"))
                return
            }
        }
    }

    func invalidateSource(message: String) {
        cancelLoading()
        hexSource = nil
        hexPage = nil
        hexPageError = nil
        state = .failed(message)
    }

    func sourceDidUnmount(_ volume: URL) {
        let root = volume.standardizedFileURL.path
        let path = entry.url.standardizedFileURL.path
        guard path == root || path.isPath(below: root) else { return }
        invalidateSource(message: L10n.string("viewer.error.disconnected"))
    }

    var canPageHex: Bool { hexSource != nil }

    func reloadHexPage() {
        loadHexPage(at: hexPage?.offset ?? 0)
    }

    static func pageOffset(for input: String, totalBytes: UInt64) -> UInt64? {
        let value = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let isHex = value.lowercased().hasPrefix("0x")
        let digits = isHex ? String(value.dropFirst(2)) : value
        let allowed = isHex ? CharacterSet(charactersIn: "0123456789abcdefABCDEF") : CharacterSet.decimalDigits
        guard !digits.isEmpty, digits.unicodeScalars.allSatisfy({ allowed.contains($0) }),
              let offset = UInt64(digits, radix: isHex ? 16 : 10), offset < totalBytes else { return nil }
        let size = UInt64(ContentViewerParser.maxHexBytes)
        return (offset / size) * size
    }

    func goToHexOffset(_ input: String) -> Bool {
        guard let source = hexSource, let offset = Self.pageOffset(for: input, totalBytes: source.byteCount) else { return false }
        loadHexPage(at: offset)
        return true
    }

    func firstHexPage() { loadHexPage(at: 0) }

    func lastHexPage() {
        guard let source = hexSource, source.byteCount > 0 else { return }
        let size = UInt64(ContentViewerParser.maxHexBytes)
        loadHexPage(at: ((source.byteCount - 1) / size) * size)
    }

    func previousHexPage() {
        guard let page = hexPage, page.hasPrevious else { return }
        loadHexPage(at: page.offset > UInt64(ContentViewerParser.maxHexBytes)
                    ? page.offset - UInt64(ContentViewerParser.maxHexBytes) : 0)
    }

    func nextHexPage() {
        guard let page = hexPage, page.hasNext, page.byteCount > 0 else { return }
        loadHexPage(at: page.offset + UInt64(page.byteCount))
    }

    private func loadHexPage(at offset: UInt64) {
        guard let source = hexSource else { return }
        hexPageTask?.cancel()
        let requestID = UUID()
        hexPageRequestID = requestID
        isLoadingHexPage = true
        hexPageError = nil
        hexPageTask = Task.detached(priority: .userInitiated) { [weak self, source] in
            let result: HexPageLoadingResult
            do {
                result = .success(try ContentViewerHexPageReader.read(from: source, offset: offset))
            } catch {
                result = .failure(error.localizedDescription)
            }
            await self?.finishHexPage(requestID: requestID, result: result)
        }
    }

    private enum HexPageLoadingResult: Sendable {
        case success(ContentViewerHexPage)
        case failure(String)
    }

    private func finishHexPage(requestID: UUID, result: HexPageLoadingResult) {
        guard hexPageRequestID == requestID else { return }
        hexPageTask = nil
        hexPageRequestID = nil
        isLoadingHexPage = false
        switch result {
        case .success(let page):
            hexPage = page
        case .failure(let message):
            hexPageError = message
        }
    }

    private enum LoadingResult {
        case success(ContentViewerState)
        case failure(String)
        case cancelled
    }

    private func finishLoading(with result: LoadingResult) {
        guard acceptsResults else { return }
        loadingTask = nil
        switch result {
        case .success(let loadedState):
            state = loadedState
            switch loadedState {
            case .text(let text):
                setInitialHexPage(value: text.hex, source: text.hexSource)
            case .binary(let binary):
                setInitialHexPage(value: binary.hex, source: binary.hexSource)
            default:
                hexPage = nil
                hexSource = nil
            }
        case .failure(let message):
            guard !Task.isCancelled else { return }
            state = .failed(message)
        case .cancelled:
            break
        }
    }

    private func setInitialHexPage(value: String, source: ContentViewerHexSource?) {
        hexSource = source
        let totalBytes = source?.byteCount ?? UInt64(max(0, entry.size))
        let byteCount = Int(min(totalBytes, UInt64(ContentViewerParser.maxHexBytes)))
        hexPage = ContentViewerHexPage(offset: 0, byteCount: byteCount, totalBytes: totalBytes, value: value)
    }

    deinit {
        loadingTask?.cancel()
        hexPageTask?.cancel()
        temporaryFile?.discard()
    }
}

/// Lets through at most about ten progress reports a second from a transfer thread.
private final class ContentViewerProgressThrottle: @unchecked Sendable {
    private let lock = NSLock()
    private var last: TimeInterval = 0

    func admits() -> Bool {
        let now = ProcessInfo.processInfo.systemUptime
        return lock.withLock {
            guard now - last >= 0.1 else { return false }
            last = now
            return true
        }
    }
}

enum ViewerTextFindAction: Equatable {
    case show, next, previous

    var nativeAction: NSTextFinder.Action {
        switch self {
        case .show: .showFindInterface
        case .next: .nextMatch
        case .previous: .previousMatch
        }
    }

    static func shortcut(characters: String?, modifiers: NSEvent.ModifierFlags) -> Self? {
        let flags = modifiers.intersection(.deviceIndependentFlagsMask)
        guard flags.contains(.command), flags.intersection([.control, .option]).isEmpty else { return nil }
        switch characters?.lowercased() {
        case "f" where !flags.contains(.shift): return .show
        case "g": return flags.contains(.shift) ? .previous : .next
        default: return nil
        }
    }
}

struct ViewerTextFindRequest {
    let id = UUID()
    let action: ViewerTextFindAction
}

/// The always-visible native find bar owns query entry, match navigation,
/// match counts and reveal/highlight. It only sees the already bounded preview.
struct ViewerSearchableText: NSViewRepresentable {
    let value: String
    let request: ViewerTextFindRequest?

    func makeCoordinator() -> Coordinator { Coordinator() }

    static func makeScrollView(value: String) -> NSScrollView {
        let scroll = NSScrollView()
        scroll.hasVerticalScroller = true
        scroll.hasHorizontalScroller = true
        scroll.autohidesScrollers = true
        scroll.findBarPosition = .aboveContent
        scroll.drawsBackground = true
        scroll.backgroundColor = .textBackgroundColor
        let text = NSTextView(frame: scroll.bounds)
        text.isEditable = false
        text.isSelectable = true
        text.isRichText = false
        text.allowsUndo = false
        text.usesFindBar = true
        text.isIncrementalSearchingEnabled = true
        text.font = .monospacedSystemFont(ofSize: 13, weight: .regular)
        text.textColor = .textColor
        text.backgroundColor = .textBackgroundColor
        text.textContainerInset = NSSize(width: 14, height: 14)
        text.isVerticallyResizable = true
        text.isHorizontallyResizable = true
        text.minSize = .zero
        text.maxSize = NSSize(width: CGFloat.greatestFiniteMagnitude, height: CGFloat.greatestFiniteMagnitude)
        text.textContainer?.containerSize = text.maxSize
        text.textContainer?.widthTracksTextView = false
        text.layoutManager?.allowsNonContiguousLayout = true
        text.string = value
        text.setAccessibilityIdentifier("viewer.text.content")
        scroll.documentView = text
        return scroll
    }

    func makeNSView(context: Context) -> NSScrollView {
        let scroll = Self.makeScrollView(value: value)
        if let text = scroll.documentView as? NSTextView { Self.perform(.show, in: text) }
        return scroll
    }

    func updateNSView(_ scroll: NSScrollView, context: Context) {
        guard let text = scroll.documentView as? NSTextView else { return }
        // Avoid resetting selection/find state for unrelated window updates.
        if text.string != value { text.string = value }
        guard let request, context.coordinator.lastRequestID != request.id else { return }
        context.coordinator.lastRequestID = request.id
        Self.perform(request.action, in: text)
    }

    static func perform(_ action: ViewerTextFindAction, in text: NSTextView) {
        let sender = NSMenuItem()
        sender.tag = action.nativeAction.rawValue
        text.performFindPanelAction(sender)
    }

    final class Coordinator {
        var lastRequestID: UUID?
    }
}

struct ContentViewerView: View {
    @Environment(\.dismiss) private var dismiss
    @ObservedObject private var model: ContentViewerModel
    @State private var textFindRequest: ViewerTextFindRequest?
    @State private var hexOffsetInput = ""
    @State private var invalidHexOffset = false

    init(model: ContentViewerModel) {
        _model = ObservedObject(wrappedValue: model)
    }

    var body: some View {
        VStack(spacing: 0) {
            ViewerHeader(entry: model.entry, displayMode: $model.displayMode, supportsModes: supportsTextOrHexMode)
            Divider()
            content
        }
        .frame(minWidth: 720, minHeight: 480)
        .secondaryScreenStyle()
        .onAppear {
            model.startLoading()
        }
        .onDisappear {
            model.cancelLoading()
        }
        .onChange(of: model.displayMode) { _, mode in
            textFindRequest = nil
            if mode == .hex { model.reloadHexPage() }
        }
        .background(KeyEventBridge { event in
            if event.keyCode == 53 || (event.charactersIgnoringModifiers?.lowercased() == "w"
                && event.modifierFlags.intersection(.deviceIndependentFlagsMask) == .command) {
                dismiss()
                return true
            }
            guard let action = ViewerTextFindAction.shortcut(
                characters: event.charactersIgnoringModifiers, modifiers: event.modifierFlags
            ) else { return false }
            // These shortcuts belong to this window; unsupported viewer modes
            // must not fall through to the main window's advanced file search.
            guard supportsTextOrHexMode, model.displayMode == .text else { return true }
            textFindRequest = ViewerTextFindRequest(action: action)
            return true
        })
    }

    @ViewBuilder
    private var content: some View {
        switch model.state {
        case .loading:
            if let download = model.download {
                // Cancel closes the window, which cancels the download and removes its file.
                ViewerDownloadView(download: download) { dismiss() }
            } else {
                ViewerStatusView(title: L10n.string("viewer.loading"), systemImage: "hourglass")
            }
        case .directory(let entries):
            DirectoryListingView(entries: entries)
        case .text(let text):
            if model.displayMode == .hex {
                hexContent(value: text.hex, isTruncated: text.hexIsTruncated)
            } else {
                ViewerTextContent(value: text.value, status: text.statusText, isTruncated: text.isTruncated, request: textFindRequest)
            }
        case .image(let data):
            if let image = NSImage(data: data) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: .fit)
                    .padding(18)
            } else {
                ViewerStatusView(title: L10n.string("viewer.error.image"), systemImage: "photo.badge.exclamationmark")
            }
        case .pdf(let data):
            #if canImport(PDFKit)
            if let document = PDFDocument(data: data) {
                PDFViewer(document: document, sourceData: data)
            } else {
                ViewerStatusView(title: L10n.string("viewer.error.pdf"), systemImage: "doc.richtext")
            }
            #else
            ViewerStatusView(title: L10n.string("viewer.error.pdfUnavailable"), systemImage: "doc.richtext")
            #endif
        case .archive(let archive):
            VStack(alignment: .leading, spacing: 0) {
                Text(archive.isTruncated ? L10n.string("viewer.archive.truncated") : L10n.string("viewer.archive.count", archive.entries.count))
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .padding(10)
                List(archive.entries, id: \.self) { entry in
                    Label(entry, systemImage: entry.hasSuffix("/") ? "folder" : "doc")
                        .font(.system(.body, design: .monospaced))
                }
            }
        case .binary(let binary):
            if model.displayMode == .hex {
                hexContent(value: binary.hex, isTruncated: binary.isTruncated)
            } else {
                ViewerTextContent(
                    value: binary.text,
                    status: binary.statusText,
                    isTruncated: binary.textIsTruncated,
                    request: textFindRequest
                )
            }
        case .unsupported(let message):
            ViewerStatusView(title: message, systemImage: "questionmark.square")
        case .failed(let message):
            ViewerStatusView(title: message, systemImage: "exclamationmark.triangle", isError: true)
        }
    }

    private func metadata(title: String, value: String) -> some View {
        HStack {
            Text(title).foregroundStyle(.secondary)
            Spacer()
            Text(value).textSelection(.enabled)
        }
    }

    private var supportsTextOrHexMode: Bool {
        switch model.state {
        case .text, .binary: true
        default: false
        }
    }

    private func hexContent(value: String, isTruncated: Bool) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack(spacing: 8) {
                if let page = model.hexPage, model.canPageHex {
                    Text(page.rangeText())
                        .font(.caption)
                        .foregroundStyle(.secondary)
                        .accessibilityIdentifier("viewer.hex.range")
                    Spacer()
                    Button(L10n.string("viewer.hex.first")) { model.firstHexPage() }
                        .disabled(!page.hasPrevious || model.isLoadingHexPage)
                    Button {
                        model.previousHexPage()
                    } label: {
                        Label(L10n.string("viewer.hex.previous"), systemImage: "chevron.backward")
                    }
                    .disabled(!page.hasPrevious || model.isLoadingHexPage)
                    .accessibilityIdentifier("viewer.hex.previous")
                    Button {
                        model.nextHexPage()
                    } label: {
                        Label(L10n.string("viewer.hex.next"), systemImage: "chevron.forward")
                    }
                    .disabled(!page.hasNext || model.isLoadingHexPage)
                    .accessibilityIdentifier("viewer.hex.next")
                    Button(L10n.string("viewer.hex.last")) { model.lastHexPage() }
                        .disabled(!page.hasNext || model.isLoadingHexPage)
                } else {
                    Text(isTruncated ? L10n.string("viewer.hex.truncated") : L10n.string("viewer.hex.title"))
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
            .padding(.horizontal, 20)
            if model.canPageHex {
                HStack {
                    Text(L10n.string("viewer.hex.offsetLabel"))
                    TextField(L10n.string("viewer.hex.offsetPlaceholder"), text: $hexOffsetInput)
                        .textFieldStyle(.roundedBorder)
                        .frame(width: 150)
                        .accessibilityIdentifier("viewer.hex.offset")
                        .onSubmit { invalidHexOffset = !model.goToHexOffset(hexOffsetInput) }
                    Button(L10n.string("viewer.hex.go")) { invalidHexOffset = !model.goToHexOffset(hexOffsetInput) }
                        .disabled(model.isLoadingHexPage)
                    if invalidHexOffset { Text(L10n.string("viewer.hex.invalid")).foregroundStyle(.red) }
                }.padding(.horizontal, 20)
            }
            if let message = model.hexPageError {
                Text(message)
                    .font(.caption)
                    .foregroundStyle(.red)
                    .padding(.horizontal, 20)
            }
            ScrollView([.vertical, .horizontal]) {
                let visibleValue = model.hexPage?.value ?? value
                Text(visibleValue.isEmpty ? L10n.string("viewer.empty") : visibleValue)
                    .font(.system(.body, design: .monospaced))
                    .textSelection(.enabled)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(14)
            }
            .background(Color(nsColor: .textBackgroundColor))
        }
    }
}

private struct ViewerHeader: View {
    let entry: FileEntry
    @Binding var displayMode: ContentViewerDisplayMode
    let supportsModes: Bool

    var body: some View {
        HStack(spacing: 9) {
            VStack(alignment: .leading, spacing: 2) {
                Text(entry.name)
                    .font(.headline)
                    .lineLimit(1)
                Text(entry.url.path)
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .lineLimit(1)
                    .truncationMode(.middle)
            }
            Spacer()
            if supportsModes {
                Picker(L10n.string("viewer.mode.label"), selection: $displayMode) {
                    Text(L10n.string("viewer.mode.text")).tag(ContentViewerDisplayMode.text)
                    Text(L10n.string("viewer.mode.hex")).tag(ContentViewerDisplayMode.hex)
                }
                .pickerStyle(.segmented)
                .fixedSize()
                .accessibilityIdentifier("viewer.modePicker")
            }
            Text(entry.displaySize)
                .font(.caption)
                .foregroundStyle(.secondary)
        }
        .padding(.horizontal, 20)
        .padding(.vertical, 10)
    }

}

private struct ViewerTextContent: View {
    let value: String
    let status: String
    let isTruncated: Bool
    let request: ViewerTextFindRequest?

    var body: some View {
        VStack(alignment: .leading, spacing: 6) {
            Text(status)
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(.horizontal, 20)
            ViewerSearchableText(value: value, request: request)
                .help(L10n.string(isTruncated ? "viewer.find.previewLimit" : "viewer.find.loadedOnly"))
                .overlay(alignment: .topLeading) {
                    if value.isEmpty {
                        Text(L10n.string("viewer.empty"))
                            .font(.system(.body, design: .monospaced))
                            .foregroundStyle(.secondary)
                            .padding(14)
                            .allowsHitTesting(false)
                    }
                }
        }
    }
}

private struct ViewerStatusView: View {
    let title: String
    let systemImage: String
    var isError = false

    var body: some View {
        VStack(spacing: 10) {
            Image(systemName: systemImage)
                .font(.system(size: 30))
                .foregroundStyle(isError ? .red : .secondary)
            Text(title)
                .multilineTextAlignment(.center)
                .foregroundStyle(isError ? .red : .secondary)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }
}

/// The download of a remote file before the viewer shows it (#198).
private struct ViewerDownloadView: View {
    let download: ContentViewerDownload
    let cancel: () -> Void

    var body: some View {
        VStack(spacing: 12) {
            if let total = download.total, total > 0 {
                ProgressView(value: Double(min(download.received, total)), total: Double(total))
            } else {
                ProgressView().progressViewStyle(.linear)
            }
            Text(status)
                .font(.caption)
                .monospacedDigit()
                .foregroundStyle(.secondary)
            Button(L10n.string("dialog.cancel"), action: cancel)
                .accessibilityIdentifier("viewer.download.cancel")
        }
        .frame(maxWidth: 360)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        .padding(24)
    }

    private var status: String {
        let received = FileEntry.formattedSize(download.received)
        guard let total = download.total else { return L10n.string("viewer.remote.downloadedUnknown", received) }
        return L10n.string("viewer.remote.downloaded", received, FileEntry.formattedSize(total))
    }
}

private struct DirectoryListingView: View {
    let entries: [FileEntry]

    var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            Text(L10n.string("viewer.directory.count", entries.count))
                .font(.caption)
                .foregroundStyle(.secondary)
                .padding(10)
            List(entries) { entry in
                HStack(spacing: 8) {
                    Image(systemName: entry.isDirectory ? "folder.fill" : "doc")
                        .foregroundStyle(entry.isDirectory ? Color.accentColor : Color.secondary)
                    Text(entry.name)
                        .lineLimit(1)
                    Spacer()
                    Text(entry.isDirectory ? L10n.string("file.directory") : entry.displaySize)
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }
}

#if canImport(PDFKit)
struct PDFViewer: NSViewRepresentable {
    let document: PDFDocument
    var sourceData: Data? = nil

    final class Coordinator {
        var loadedData: Data?

        init(loadedData: Data?) {
            self.loadedData = loadedData
        }
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(loadedData: sourceData)
    }

    func makeNSView(context: Context) -> PDFView {
        let view = PDFView()
        view.document = document
        view.autoScales = true
        view.displayMode = .singlePageContinuous
        view.backgroundColor = .windowBackgroundColor
        context.coordinator.loadedData = sourceData
        return view
    }

    func updateNSView(_ nsView: PDFView, context: Context) {
        updateDocumentIfNeeded(in: nsView, loadedData: &context.coordinator.loadedData)
    }

    func updateDocumentIfNeeded(in nsView: PDFView, loadedData: inout Data?) {
        if let sourceData {
            guard loadedData != sourceData || nsView.document == nil else { return }
            loadedData = sourceData
            nsView.document = document
        } else if nsView.document !== document {
            nsView.document = document
        }
    }
}
#endif

struct RangeCommanderMark: View {
    var size: CGFloat = 20

    var body: some View {
        HStack(spacing: size * 0.12) {
            RoundedRectangle(cornerRadius: size * 0.12)
                .stroke(Color.primary.opacity(0.86), lineWidth: max(1, size * 0.08))
            RoundedRectangle(cornerRadius: size * 0.12)
                .stroke(Color.secondary.opacity(0.9), lineWidth: max(1, size * 0.08))
        }
        .frame(width: size, height: size)
        .accessibilityLabel("Range Commander")
    }
}
