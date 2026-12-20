import Darwin
import Foundation

/// #207: checksum lists in the `shasum`/`sha256sum` form (`<hex>  <name>` or `<hex> *<name>`)
/// and the BSD form (`SHA256 (name) = <hex>`).
enum ChecksumListLimits {
    /// A larger list is refused before anything of it is read.
    static let maximumListSize = 1024 * 1024
    /// Lines of a list; also the most files saved into one list.
    static let maximumLineCount = 10_000
    /// Bytes of one line. A file name has at most 255 bytes, so a longer line is not an entry.
    static let maximumLineLength = 4096
    /// Characters of a malformed line kept for display.
    static let displayedLineLength = 80
}

enum ChecksumListError: LocalizedError, Equatable, Sendable {
    case unsupportedList(String)
    case unreadable(String)
    case notRegularFile(String)
    case tooLarge(String)
    case binary(String)
    case notUTF8(String)
    case empty(String)
    case tooManyLines(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedList(let name): L10n.string("checksum.list.error.unsupported", name)
        case .unreadable(let name): L10n.string("checksum.list.error.unreadable", name)
        case .notRegularFile(let name): L10n.string("checksum.list.error.notRegular", name)
        case .tooLarge(let name): L10n.string("checksum.list.error.tooLarge", name)
        case .binary(let name): L10n.string("checksum.list.error.binary", name)
        case .notUTF8(let name): L10n.string("checksum.list.error.encoding", name)
        case .empty(let name): L10n.string("checksum.list.error.empty", name)
        case .tooManyLines(let name): L10n.string("checksum.list.error.tooManyLines", name, ChecksumListLimits.maximumLineCount)
        }
    }
}

/// Why a line was not read as an entry.
enum ChecksumMalformation: Equatable, Sendable {
    case format
    case tooLong
    case digest
    case otherAlgorithm
    case escapedName

    var message: String {
        switch self {
        case .format: L10n.string("checksum.verify.malformed.format")
        case .tooLong: L10n.string("checksum.verify.malformed.tooLong")
        case .digest: L10n.string("checksum.verify.malformed.digest")
        case .otherAlgorithm: L10n.string("checksum.verify.malformed.algorithm")
        case .escapedName: L10n.string("checksum.verify.malformed.escaped")
        }
    }
}

/// Why an entry was refused. Nothing is read for a refused entry.
enum ChecksumRejection: Equatable, Sendable {
    case emptyName
    case outsideFolder
    case subfolder
    case symbolicLink
    case notRegularFile

    var message: String {
        switch self {
        case .emptyName: L10n.string("checksum.verify.rejected.empty")
        case .outsideFolder: L10n.string("checksum.verify.rejected.outside")
        case .subfolder: L10n.string("checksum.verify.rejected.subfolder")
        case .symbolicLink: L10n.string("checksum.verify.rejected.link")
        case .notRegularFile: L10n.string("checksum.verify.rejected.special")
        }
    }
}

enum ChecksumLineStatus: Equatable, Sendable {
    case ok
    case mismatch
    case missing
    case rejected(ChecksumRejection)
    case malformed(ChecksumMalformation)
    case unreadable(String)

    var message: String {
        switch self {
        case .ok: L10n.string("checksum.verify.ok")
        case .mismatch: L10n.string("checksum.verify.mismatch")
        case .missing: L10n.string("checksum.verify.missing")
        case .rejected(let reason): L10n.string("checksum.verify.rejected", reason.message)
        case .malformed(let reason): L10n.string("checksum.verify.malformed", reason.message)
        case .unreadable(let message): message
        }
    }
}

struct ChecksumLineResult: Identifiable, Equatable, Sendable {
    /// The line number in the list, from 1.
    let line: Int
    /// The entry name, or the start of a malformed line.
    let name: String
    let status: ChecksumLineStatus
    var id: Int { line }
}

enum ChecksumListParser {
    enum Content: Equatable, Sendable {
        case entry(name: String, digest: String)
        case malformed(ChecksumMalformation)
    }

    struct Line: Equatable, Sendable {
        let number: Int
        /// The name of an entry, or the start of a malformed line.
        let text: String
        let content: Content
    }

    /// Lines of a list in the given algorithm. Blank lines are skipped; any other line that is not
    /// an entry is returned as malformed, never dropped.
    static func parse(_ data: Data, algorithm: ChecksumAlgorithm, listName: String) throws -> [Line] {
        guard data.count <= ChecksumListLimits.maximumListSize else { throw ChecksumListError.tooLarge(listName) }
        guard !data.contains(0) else { throw ChecksumListError.binary(listName) }
        guard String(data: data, encoding: .utf8) != nil else { throw ChecksumListError.notUTF8(listName) }
        let rawLines = data.split(separator: 0x0A, omittingEmptySubsequences: false)
        guard rawLines.count <= ChecksumListLimits.maximumLineCount + 1 else { throw ChecksumListError.tooManyLines(listName) }
        var lines: [Line] = []
        for (index, raw) in rawLines.enumerated() {
            var bytes = raw
            if bytes.last == 0x0D { bytes = bytes.dropLast() }
            let number = index + 1
            if bytes.count > ChecksumListLimits.maximumLineLength {
                let start = String(decoding: bytes.prefix(ChecksumListLimits.displayedLineLength), as: UTF8.self)
                lines.append(Line(number: number, text: start, content: .malformed(.tooLong)))
                continue
            }
            let text = String(decoding: bytes, as: UTF8.self)
            if text.allSatisfy(\.isWhitespace) { continue }
            let content = parseLine(text, algorithm: algorithm)
            switch content {
            case .entry(let name, _): lines.append(Line(number: number, text: name, content: content))
            case .malformed:
                lines.append(Line(number: number, text: String(text.prefix(ChecksumListLimits.displayedLineLength)), content: content))
            }
        }
        guard !lines.isEmpty else { throw ChecksumListError.empty(listName) }
        guard lines.count <= ChecksumListLimits.maximumLineCount else { throw ChecksumListError.tooManyLines(listName) }
        return lines
    }

    static func parseLine(_ line: String, algorithm: ChecksumAlgorithm) -> Content {
        // `shasum` marks a line whose name it escaped with a leading backslash.
        if line.hasPrefix("\\") { return .malformed(.escapedName) }
        if let content = parseBSDLine(line, algorithm: algorithm) { return content }
        let scalars = Array(line.unicodeScalars)
        let digits = scalars.prefix(while: \.properties.isASCIIHexDigit).count
        guard digits > 0, scalars.count >= digits + 2, scalars[digits] == " ",
              scalars[digits + 1] == " " || scalars[digits + 1] == "*" else { return .malformed(.format) }
        guard digits == algorithm.digestHexLength else { return .malformed(.digest) }
        let digest = String(String.UnicodeScalarView(scalars[..<digits])).lowercased()
        let name = String(String.UnicodeScalarView(scalars[(digits + 2)...]))
        return .entry(name: name, digest: digest)
    }

    /// `TAG (name) = <hex>`; nil when the line does not start like a BSD line.
    private static func parseBSDLine(_ line: String, algorithm: ChecksumAlgorithm) -> Content? {
        guard let open = line.range(of: " ("),
              line[..<open.lowerBound].allSatisfy({ $0.isASCII && ($0.isUppercase || $0.isNumber || $0 == "-") }),
              !line[..<open.lowerBound].isEmpty else { return nil }
        guard line[..<open.lowerBound] == algorithm.bsdTag else { return .malformed(.otherAlgorithm) }
        guard let close = line.range(of: ") = ", options: .backwards), close.lowerBound >= open.upperBound else {
            return .malformed(.format)
        }
        let digest = line[close.upperBound...]
        guard digest.count == algorithm.digestHexLength,
              digest.unicodeScalars.allSatisfy(\.properties.isASCIIHexDigit) else { return .malformed(.digest) }
        return .entry(name: String(line[open.upperBound..<close.lowerBound]), digest: digest.lowercased())
    }

    /// Entry names are read only as one component of the list's own folder. A name with a slash
    /// is refused, even `sub/x` inside the folder: this keeps every lookup to a single `openat`
    /// that never follows a link, so a subfolder link cannot lead outside.
    /// The checks use the UTF-8 bytes that `openat` receives: `String.contains("/")` compares
    /// characters, so a slash followed by a combining mark (`../\u{301}x`) would slip through.
    static func rejection(forName name: String) -> ChecksumRejection? {
        let bytes = Array(name.utf8)
        if bytes.isEmpty { return .emptyName }
        if bytes.first == 0x2F || bytes == [0x2E] || bytes == [0x2E, 0x2E] || bytes.contains(0) { return .outsideFolder }
        if bytes.contains(0x2F) {
            return bytes.split(separator: 0x2F, omittingEmptySubsequences: false).contains { Array($0) == [0x2E, 0x2E] }
                ? .outsideFolder : .subfolder
        }
        return nil
    }
}

/// Checks the files a list names in the list's own folder (#207).
struct ChecksumListVerifier: Sendable {
    let service: FileChecksumService
    /// Called after each line with the number of lines done and the total.
    let didFinishLine: @Sendable (Int, Int) -> Void

    init(service: FileChecksumService = FileChecksumService(),
         didFinishLine: @escaping @Sendable (Int, Int) -> Void = { _, _ in }) {
        self.service = service
        self.didFinishLine = didFinishLine
    }

    func verify(listAt listURL: URL) throws -> [ChecksumLineResult] {
        try Task.checkCancellation()
        let listName = listURL.lastPathComponent
        guard listURL.isFileURL, let algorithm = ChecksumAlgorithm(listFileURL: listURL) else {
            throw ChecksumListError.unsupportedList(listName)
        }
        let folderURL = listURL.deletingLastPathComponent()
        // The folder is the one the panel shows, so a panel opened through a link to a folder
        // (such as `/tmp`) works. Everything below is read relative to this descriptor and never
        // follows a link, so no entry can lead out of it.
        let folder = folderURL.path.withCString { Darwin.open($0, O_RDONLY | O_DIRECTORY | O_CLOEXEC) }
        guard folder >= 0 else { throw ChecksumListError.unreadable(listName) }
        defer { _ = Darwin.close(folder) }
        let lines = try ChecksumListParser.parse(try readList(listName, in: folder), algorithm: algorithm, listName: listName)

        var results: [ChecksumLineResult] = []
        for line in lines {
            try Task.checkCancellation()
            results.append(ChecksumLineResult(line: line.number, name: line.text,
                                              status: try status(of: line, in: folder, folderURL: folderURL, algorithm: algorithm)))
            didFinishLine(results.count, lines.count)
        }
        return results
    }

    private func status(of line: ChecksumListParser.Line, in folder: Int32, folderURL: URL,
                        algorithm: ChecksumAlgorithm) throws -> ChecksumLineStatus {
        guard case .entry(let name, let expected) = line.content else {
            if case .malformed(let reason) = line.content { return .malformed(reason) }
            return .malformed(.format)
        }
        if let rejection = ChecksumListParser.rejection(forName: name) { return .rejected(rejection) }
        do {
            let actual = try service.checksum(inFolder: folder, name: name, algorithm: algorithm,
                                              reportedAs: folderURL.appendingPathComponent(name))
            return actual == expected ? .ok : .mismatch
        } catch let failure as ChecksumEntryFailure {
            switch failure {
            case .missing: return .missing
            case .symbolicLink: return .rejected(.symbolicLink)
            case .notRegularFile: return .rejected(.notRegularFile)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            return .unreadable(error.localizedDescription)
        }
    }

    /// The list itself: a regular file, not a link, read up to the size limit.
    private func readList(_ name: String, in folder: Int32) throws -> Data {
        var listed = stat()
        guard name.withCString({ Darwin.fstatat(folder, $0, &listed, AT_SYMLINK_NOFOLLOW) }) == 0 else {
            throw ChecksumListError.unreadable(name)
        }
        guard listed.st_mode & S_IFMT == S_IFREG else { throw ChecksumListError.notRegularFile(name) }
        guard listed.st_size <= ChecksumListLimits.maximumListSize else { throw ChecksumListError.tooLarge(name) }
        let descriptor = name.withCString { Darwin.openat(folder, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC) }
        guard descriptor >= 0 else { throw ChecksumListError.unreadable(name) }
        defer { _ = Darwin.close(descriptor) }
        var info = stat()
        guard Darwin.fstat(descriptor, &info) == 0, info.st_mode & S_IFMT == S_IFREG,
              info.st_dev == listed.st_dev, info.st_ino == listed.st_ino else {
            throw ChecksumListError.notRegularFile(name)
        }
        // One byte more than the limit tells a list that grew since the check above.
        var buffer = [UInt8](repeating: 0, count: ChecksumListLimits.maximumListSize + 1)
        var count = 0
        while count < buffer.count {
            try Task.checkCancellation()
            let result = buffer.withUnsafeMutableBytes {
                Darwin.read(descriptor, $0.baseAddress!.advanced(by: count), $0.count - count)
            }
            if result < 0 {
                if errno == EINTR { continue }
                throw ChecksumListError.unreadable(name)
            }
            if result == 0 { break }
            count += result
        }
        guard count <= ChecksumListLimits.maximumListSize else { throw ChecksumListError.tooLarge(name) }
        return Data(buffer.prefix(count))
    }
}

enum ChecksumListSaveError: LocalizedError, Equatable, Sendable {
    case unsupportedName(String)
    case tooManyFiles
    case destinationExists(String)
    case writeFailed(String)

    var errorDescription: String? {
        switch self {
        case .unsupportedName(let name): L10n.string("checksum.save.error.name", name)
        case .tooManyFiles: L10n.string("checksum.save.error.count", ChecksumListLimits.maximumLineCount)
        case .destinationExists(let name): L10n.string("checksum.save.error.exists", name)
        case .writeFailed(let name): L10n.string("checksum.save.error.write", name)
        }
    }
}

/// Saves a list of bare names in the `shasum` text form (#207).
struct ChecksumListWriter: Sendable {
    static let chunkSize = 64 * 1024
    /// Called after each written chunk, before the list gets its name.
    let didWriteChunk: @Sendable () -> Void

    init(didWriteChunk: @escaping @Sendable () -> Void = {}) {
        self.didWriteChunk = didWriteChunk
    }

    /// `<hex>  <name>` lines. `shasum` escapes a name with a newline or a backslash in a form that
    /// other tools read differently, so such names are refused, as are names with a slash.
    static func contents(of entries: [(name: String, digest: String)]) throws -> Data {
        guard entries.count <= ChecksumListLimits.maximumLineCount else { throw ChecksumListSaveError.tooManyFiles }
        var text = ""
        for entry in entries {
            if entry.name.isEmpty || entry.name.unicodeScalars.contains(where: { "\n\r\\/\0".unicodeScalars.contains($0) }) {
                throw ChecksumListSaveError.unsupportedName(entry.name)
            }
            text += "\(entry.digest)  \(entry.name)\n"
        }
        return Data(text.utf8)
    }

    /// Writes a new file and never replaces anything: the data goes to a temporary file in the
    /// destination folder, which then gets the destination name only if nothing has it
    /// (`RENAME_EXCL`). An error or cancellation removes the temporary file.
    func write(_ data: Data, to destination: URL) throws {
        try Task.checkCancellation()
        let name = destination.lastPathComponent
        guard destination.isFileURL, !name.isEmpty, !name.utf8.contains(0x2F), !name.utf8.contains(0) else {
            throw ChecksumListSaveError.writeFailed(name)
        }
        // #213: a folder opened through a link is used by its real path, resolved once (as in
        // #186); the opened folder must be the one resolved. The name itself is never followed.
        guard let realFolder = try? RealFolder.capture(at: destination.deletingLastPathComponent()) else {
            throw ChecksumListSaveError.writeFailed(name)
        }
        let folder = realFolder.url.path.withCString {
            Darwin.open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC)
        }
        guard folder >= 0 else { throw ChecksumListSaveError.writeFailed(name) }
        defer { _ = Darwin.close(folder) }
        var folderInfo = stat()
        guard Darwin.fstat(folder, &folderInfo) == 0, FileObjectIdentity(folderInfo) == realFolder.identity else {
            throw ChecksumListSaveError.writeFailed(name)
        }
        try refuseExisting(name, in: folder)

        // Short and fixed in length, so any destination name that fits also leaves room for it.
        let temporary = ".checksums-\(UUID().uuidString).tmp"
        let descriptor = temporary.withCString {
            Darwin.openat(folder, $0, O_WRONLY | O_CREAT | O_EXCL | O_NOFOLLOW | O_CLOEXEC, 0o644)
        }
        guard descriptor >= 0 else { throw ChecksumListSaveError.writeFailed(name) }
        var isOpen = true
        var isNamed = false
        defer {
            if isOpen { _ = Darwin.close(descriptor) }
            if !isNamed { _ = temporary.withCString { Darwin.unlinkat(folder, $0, 0) } }
        }
        var offset = 0
        while offset < data.count {
            try Task.checkCancellation()
            let end = min(offset + Self.chunkSize, data.count)
            try writeAll(data[offset..<end], to: descriptor, name: name)
            offset = end
            didWriteChunk()
        }
        try Task.checkCancellation()
        guard Darwin.fsync(descriptor) == 0 else { throw ChecksumListSaveError.writeFailed(name) }
        isOpen = false
        guard Darwin.close(descriptor) == 0 else { throw ChecksumListSaveError.writeFailed(name) }
        try Task.checkCancellation()
        let renamed = temporary.withCString { from in
            name.withCString { to in renameatx_np(folder, from, folder, to, UInt32(RENAME_EXCL)) == 0 ? 0 : errno }
        }
        if renamed == EEXIST { throw ChecksumListSaveError.destinationExists(name) }
        guard renamed == 0 else { throw ChecksumListSaveError.writeFailed(name) }
        isNamed = true
    }

    /// Any item with the name, including a link that leads nowhere, is refused.
    static func refuseExistingDestination(_ url: URL) throws {
        var info = stat()
        let (result, code) = url.path.withCString { (Darwin.lstat($0, &info), errno) }
        if result == 0 { throw ChecksumListSaveError.destinationExists(url.lastPathComponent) }
        guard code == ENOENT else { throw ChecksumListSaveError.writeFailed(url.lastPathComponent) }
    }

    private func refuseExisting(_ name: String, in folder: Int32) throws {
        var info = stat()
        let code = name.withCString { Darwin.fstatat(folder, $0, &info, AT_SYMLINK_NOFOLLOW) == 0 ? 0 : errno }
        if code == 0 { throw ChecksumListSaveError.destinationExists(name) }
        guard code == ENOENT else { throw ChecksumListSaveError.writeFailed(name) }
    }

    private func writeAll(_ chunk: Data, to descriptor: Int32, name: String) throws {
        try chunk.withUnsafeBytes { buffer in
            var written = 0
            while written < buffer.count {
                let result = Darwin.write(descriptor, buffer.baseAddress!.advanced(by: written), buffer.count - written)
                if result < 0 {
                    if errno == EINTR { continue }
                    throw ChecksumListSaveError.writeFailed(name)
                }
                written += result
            }
        }
    }
}
