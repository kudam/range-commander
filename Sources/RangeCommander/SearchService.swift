import Darwin
import Foundation
import LibArchiveBridge

final class SearchProgressBox: @unchecked Sendable {
    private let lock = NSLock()
    private var files = 0
    private var bytes: Int64 = 0
    func update(files: Int, bytes: Int64) {
        lock.lock(); self.files = files; self.bytes = bytes; lock.unlock()
    }
    func snapshot() -> (files: Int, bytes: Int64) {
        lock.lock(); defer { lock.unlock() }; return (files, bytes)
    }
}

struct SearchRequest: Sendable {
    let root: URL
    let query: String
    let regex: Bool
    let includeFiles: Bool
    let includeDirectories: Bool
    let minimumSize: Int64
    let caseSensitive: Bool
    let searchContents: Bool
    let includeHidden: Bool

    init(root: URL, query: String, regex: Bool, includeFiles: Bool, includeDirectories: Bool,
         minimumSize: Int64, caseSensitive: Bool, searchContents: Bool = false, includeHidden: Bool = false) {
        self.root = root; self.query = query; self.regex = regex; self.includeFiles = includeFiles
        self.includeDirectories = includeDirectories; self.minimumSize = minimumSize
        self.caseSensitive = caseSensitive; self.searchContents = searchContents; self.includeHidden = includeHidden
    }
}

struct SearchResult: Identifiable, Sendable {
    let entry: FileEntry
    let excerpt: String?
    let displayPath: String
    let byteOffset: Int64?
    let memberSize: Int64?
    let archiveMemberPath: String?
    private let identity: String?
    var id: String { identity ?? displayPath }
    var name: String { (displayPath as NSString).lastPathComponent }
    func relativePath(from root: URL) -> String {
        var buffer = [CChar](repeating: 0, count: Int(PATH_MAX))
        let canonicalRoot = realpath(root.path, &buffer).map { String(cString: $0) }
        for rootPath in [root.standardizedFileURL.path, canonicalRoot].compactMap({ $0 }) {
            if let below = displayPath.pathBelow(rootPath) { return below }
        }
        return displayPath
    }
    var displaySize: String {
        guard let memberSize else { return entry.displaySize }
        return FileEntry.formattedSize(memberSize)
    }

    init(entry: FileEntry, excerpt: String?, displayPath: String? = nil, byteOffset: Int64? = nil,
         memberSize: Int64? = nil, archiveMemberPath: String? = nil, identity: String? = nil) {
        self.entry = entry; self.excerpt = excerpt
        self.displayPath = displayPath ?? entry.url.path
        self.byteOffset = byteOffset; self.memberSize = memberSize; self.archiveMemberPath = archiveMemberPath
        self.identity = identity
    }
}

struct SearchOutcome: Sendable {
    let results: [SearchResult]
    let skippedContentFiles: Int
    let reachedWorkLimit: Bool
    let contentFilesRead: Int
    let contentBytesRead: Int64
    let incompleteReasons: [String: Int]

    init(results: [SearchResult], skippedContentFiles: Int, reachedWorkLimit: Bool,
         contentFilesRead: Int = 0, contentBytesRead: Int64 = 0, incompleteReasons: [String: Int] = [:]) {
        self.results = results; self.skippedContentFiles = skippedContentFiles
        self.reachedWorkLimit = reachedWorkLimit; self.contentFilesRead = contentFilesRead
        self.contentBytesRead = contentBytesRead; self.incompleteReasons = incompleteReasons
    }
}

struct SearchLimits: Sendable {
    let maxContentFileBytes: Int
    let maxContentBytesPerSearch: Int64
    /// Entry budget of content search only; name search visits the whole tree.
    let maxEntriesPerSearch: Int
    /// Result cap of name search (stated in `search.nameLimits`).
    var maxNameResults: Int = 50_000
    static let standard = SearchLimits(maxContentFileBytes: Int.max,
                                       maxContentBytesPerSearch: 4 * 1_024 * 1_024 * 1_024,
                                       maxEntriesPerSearch: 100_000,
                                       maxNameResults: 50_000)
}

struct SearchService: Sendable {
    static let maxContentFileBytes = Int.max
    static let maxContentBytesPerSearch: Int64 = 4 * 1_024 * 1_024 * 1_024
    static let maxEntriesPerSearch = 100_000
    /// Name search reports its visited-entry count after this many entries and at the end.
    static let nameProgressInterval = 256
    private static let chunkSize = 64 * 1_024

    private let cancellationCheck: @Sendable () -> Bool
    private let limits: SearchLimits
    private let fileOpener: @Sendable (URL) -> Int32

    init(cancellationCheck: @escaping @Sendable () -> Bool = { withUnsafeCurrentTask { $0?.isCancelled == true } },
         limits: SearchLimits = .standard,
         fileOpener: @escaping @Sendable (URL) -> Int32 = { Darwin.open($0.path, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }) {
        self.cancellationCheck = cancellationCheck
        self.limits = limits
        self.fileOpener = fileOpener
    }

    /// Content search reports `(files read, bytes read)`; name search reports `(entries visited, 0)`.
    func search(_ request: SearchRequest, onProgress: @escaping @Sendable (Int, Int64) -> Void = { _, _ in }) throws -> SearchOutcome {
        if request.searchContents && request.query.isEmpty { return SearchOutcome(results: [], skippedContentFiles: 0, reachedWorkLimit: false) }
        let nameMatcher = request.searchContents ? nil : try makeMatcher(request)
        let needle = request.searchContents ? Data(request.query.utf8) : Data()
        let regexDatabase = request.searchContents && request.regex
            ? try VectorscanRegexDatabase(pattern: request.query, caseSensitive: request.caseSensitive) : nil
        let options: FileManager.DirectoryEnumerationOptions = request.includeHidden ? [] : [.skipsHiddenFiles]
        var reasons: [String: Int] = [:]
        guard let enumerator = FileManager.default.enumerator(at: request.root.standardizedFileURL,
                                                               includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey],
                                                               options: options,
                                                               errorHandler: { _, _ in
                                                                   reasons["readError", default: 0] += 1
                                                                   return true
                                                               }) else {
            return SearchOutcome(results: [], skippedContentFiles: reasons.values.reduce(0, +), reachedWorkLimit: false,
                                 incompleteReasons: reasons)
        }
        var results: [SearchResult] = []
        var bytesRead: Int64 = 0
        var filesRead = 0
        var visited = 0
        var reachedLimit = false
        func skip(_ reason: String) { reasons[reason, default: 0] += 1 }

        for case let url as URL in enumerator {
            try checkCancellation()
            visited += 1
            if request.searchContents {
                if visited > limits.maxEntriesPerSearch { reachedLimit = true; break }
            } else if visited % Self.nameProgressInterval == 0 {
                onProgress(visited, 0)
            }
            guard url.isFileURL else { continue }
            guard let mode = Self.fileMode(at: url) else { if request.searchContents { skip("readError") }; continue }
            let type = mode & mode_t(S_IFMT)
            // Never follow links during recursion: a link can leave the chosen search root
            // or introduce a cycle. lstat classification precedes any content read.
            guard type != mode_t(S_IFLNK) else { continue }
            guard type == mode_t(S_IFDIR) || type == mode_t(S_IFREG) else { continue }
            guard let entry = try? FileEntry(url: url) else { if request.searchContents && type == mode_t(S_IFREG) { skip("readError") }; continue }
            if entry.isDirectory {
                if !request.searchContents, request.includeDirectories, nameMatcher?(entry.name) == true {
                    if results.count >= limits.maxNameResults { reachedLimit = true; break }
                    results.append(SearchResult(entry: entry, excerpt: nil))
                }
                continue
            }
            guard request.includeFiles, entry.size >= request.minimumSize else { continue }
            if !request.searchContents {
                if nameMatcher?(entry.name) == true {
                    if results.count >= limits.maxNameResults { reachedLimit = true; break }
                    results.append(SearchResult(entry: entry, excerpt: nil))
                }
                continue
            }

            if bytesRead >= limits.maxContentBytesPerSearch { reachedLimit = true; break }
            let remaining = limits.maxContentBytesPerSearch - bytesRead
            let lowerName = url.lastPathComponent.lowercased()
            if isTARExtension(lowerName) {
                do {
                    let archiveResult = try scanTAR(at: url, needle: needle, regexDatabase: regexDatabase,
                                                    caseSensitive: request.caseSensitive,
                                                    byteBudget: remaining, entryBudget: limits.maxEntriesPerSearch - visited,
                                                    filesBase: filesRead, bytesBase: bytesRead, onProgress: onProgress)
                    bytesRead += archiveResult.bytesRead
                    visited += archiveResult.entriesVisited
                    filesRead += archiveResult.filesRead
                    for (reason, count) in archiveResult.skips { reasons[reason, default: 0] += count }
                    results.append(contentsOf: archiveResult.results.map { member in
                        SearchResult(entry: entry, excerpt: member.excerpt, displayPath: "\(url.path)!/\(member.path)", byteOffset: member.offset,
                                     memberSize: member.size, archiveMemberPath: member.path,
                                     identity: "\(url.path)!/\(member.path)#\(member.ordinal)")
                    })
                    if archiveResult.reachedLimit { reachedLimit = true; break }
                } catch is CancellationError { throw CancellationError() }
                catch SearchArchiveError.budget { reachedLimit = true; break }
                catch { skip("archive") }
            } else if isZIPExtension(lowerName) {
                do {
                    let archiveResult = try scanZIP(at: url, needle: needle, regexDatabase: regexDatabase,
                                                    caseSensitive: request.caseSensitive,
                                                    byteBudget: remaining, entryBudget: limits.maxEntriesPerSearch - visited,
                                                    filesBase: filesRead, bytesBase: bytesRead, onProgress: onProgress)
                    bytesRead += archiveResult.bytesRead
                    visited += archiveResult.entriesVisited
                    filesRead += archiveResult.filesRead
                    for (reason, count) in archiveResult.skips { reasons[reason, default: 0] += count }
                    results.append(contentsOf: archiveResult.results.map { member in
                        SearchResult(entry: entry, excerpt: member.excerpt, displayPath: "\(url.path)!/\(member.path)", byteOffset: member.offset,
                                     memberSize: member.size, archiveMemberPath: member.path,
                                     identity: "\(url.path)!/\(member.path)#\(member.ordinal)")
                    })
                    if archiveResult.reachedLimit { reachedLimit = true; break }
                } catch is CancellationError { throw CancellationError() }
                catch SearchArchiveError.budget { reachedLimit = true; break }
                catch { skip("archive") }
            } else if isUnsupportedArchiveExtension(lowerName) {
                skip("unsupportedArchive")
            } else {
                do {
                    let outcome = try scanCandidateFile(
                        at: url, entry: entry, needle: needle, regexDatabase: regexDatabase,
                        caseSensitive: request.caseSensitive, byteBudget: remaining,
                        entryBudget: limits.maxEntriesPerSearch - visited,
                        filesBase: filesRead, bytesBase: bytesRead, onProgress: onProgress
                    )
                    switch outcome {
                    case .unsupportedArchive:
                        skip("unsupportedArchive")
                    case .archive(let archiveResult):
                        bytesRead += archiveResult.bytesRead
                        visited += archiveResult.entriesVisited
                        filesRead += archiveResult.filesRead
                        for (reason, count) in archiveResult.skips { reasons[reason, default: 0] += count }
                        results.append(contentsOf: archiveResult.results.map { member in
                            SearchResult(entry: entry, excerpt: member.excerpt, displayPath: "\(url.path)!/\(member.path)", byteOffset: member.offset,
                                         memberSize: member.size, archiveMemberPath: member.path,
                                         identity: "\(url.path)!/\(member.path)#\(member.ordinal)")
                        })
                        if archiveResult.reachedLimit { reachedLimit = true }
                    case .file(let result):
                        bytesRead += result.bytesRead
                        filesRead += 1
                        if let offset = result.offset {
                            results.append(SearchResult(entry: entry, excerpt: result.excerpt,
                                                        displayPath: url.path, byteOffset: offset))
                        }
                        if result.reachedLimit { reachedLimit = true }
                        if result.readError { skip("readError") }
                        onProgress(filesRead, bytesRead)
                    }
                    if reachedLimit { break }
                } catch is CancellationError { throw CancellationError() }
                catch SearchArchiveError.budget { reachedLimit = true; break }
                catch SearchArchiveError.invalid { skip("archive") }
                catch { skip("readError") }
            }
        }
        if !request.searchContents { onProgress(visited, 0) }
        return SearchOutcome(results: results.sorted { $0.displayPath.localizedStandardCompare($1.displayPath) == .orderedAscending },
                             skippedContentFiles: reasons.values.reduce(0, +), reachedWorkLimit: reachedLimit,
                             contentFilesRead: filesRead, contentBytesRead: bytesRead, incompleteReasons: reasons)
    }

    private func checkCancellation() throws { if cancellationCheck() { throw CancellationError() } }

    private func makeMatcher(_ request: SearchRequest) throws -> (String) -> Bool {
        guard !request.query.isEmpty else { return { _ in true } }
        if request.regex {
            var options: NSRegularExpression.Options = []
            if !request.caseSensitive { options.insert(.caseInsensitive) }
            let expression = try NSRegularExpression(pattern: request.query, options: options)
            return { expression.firstMatch(in: $0, range: NSRange($0.startIndex..., in: $0)) != nil }
        }
        // A `*` makes the query a whole-name mask with exactly the panel filter's semantics;
        // a query whose only stars are escaped (`\*`) stays a substring there too.
        if request.query.contains("*") {
            let query = request.query, caseSensitive = request.caseSensitive
            return { QuickSearch.matches(query: query, name: $0, caseSensitive: caseSensitive) }
        }
        if request.caseSensitive { return { $0.range(of: request.query) != nil } }
        let query = request.query.localizedLowercase
        return { $0.localizedLowercase.contains(query) }
    }

    private static func fileMode(at url: URL) -> mode_t? { var value = stat(); return lstat(url.path, &value) == 0 ? value.st_mode : nil }
    private func isZIPExtension(_ lowerName: String) -> Bool {
        lowerName.hasSuffix(".zip") || lowerName.hasSuffix(".jar")
    }
    private func isTARExtension(_ lowerName: String) -> Bool {
        lowerName.hasSuffix(".tar") || lowerName.hasSuffix(".tar.gz") || lowerName.hasSuffix(".tgz")
    }
    private func isArchiveExtension(_ name: String) -> Bool {
        isZIPExtension(name) || isTARExtension(name)
    }
    private func isUnsupportedArchiveExtension(_ lowerName: String) -> Bool {
        [".7z", ".rar", ".iso", ".tar.xz", ".txz"].contains(where: lowerName.hasSuffix)
    }
    private func isNestedArchiveName(_ name: String) -> Bool {
        let value = name.lowercased()
        return isArchiveExtension(value) || isUnsupportedArchiveExtension(value)
    }

    private enum MagicClassification {
        case zip
        case tar
        case unsupportedArchive
        case regular
    }

    private static func classifyMagic(_ bytes: [UInt8], count: Int) -> MagicClassification {
        guard count > 0 else { return .regular }
        if count >= 4 && (bytes[0..<4].elementsEqual([0x50, 0x4B, 0x03, 0x04]) ||
                          bytes[0..<4].elementsEqual([0x50, 0x4B, 0x05, 0x06])) {
            return .zip
        }
        if count >= 263 && bytes[257..<263].elementsEqual(Array("ustar\0".utf8)) {
            return .tar
        }
        if (count >= 6 && bytes[0..<6].elementsEqual([0x37, 0x7A, 0xBC, 0xAF, 0x27, 0x1C])) ||
            (count >= 7 && bytes[0..<7].elementsEqual([0x52, 0x61, 0x72, 0x21, 0x1A, 0x07, 0x00])) ||
            (count >= 2 && bytes[0..<2].elementsEqual([0x1F, 0x8B])) {
            return .unsupportedArchive
        }
        return .regular
    }

    private enum CandidateScanOutcome {
        case unsupportedArchive
        case archive(ArchiveScan)
        case file(ScanResult)
    }

    /// Opens an extension-unrecognized candidate file once, classifies magic bytes
    /// from the first read buffer, and reuses the open descriptor and buffer for
    /// archive or content scanning without reopening the file.
    private func scanCandidateFile(
        at url: URL,
        entry: FileEntry,
        needle: Data,
        regexDatabase: VectorscanRegexDatabase?,
        caseSensitive: Bool,
        byteBudget: Int64,
        entryBudget: Int,
        filesBase: Int,
        bytesBase: Int64,
        onProgress: @Sendable (Int, Int64) -> Void
    ) throws -> CandidateScanOutcome {
        let fd = fileOpener(url)
        guard fd >= 0 else {
            return .file(ScanResult(offset: nil, bytesRead: 0, reachedLimit: false, readError: true, excerpt: nil))
        }
        defer { Darwin.close(fd) }
        var initial = stat()
        guard fstat(fd, &initial) == 0, initial.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else {
            return .file(ScanResult(offset: nil, bytesRead: 0, reachedLimit: false, readError: true, excerpt: nil))
        }

        // Read the first chunk once: large enough for archive magic detection (512 B)
        // and directly reused as the first content chunk for ordinary files.
        let initialReadSize = min(Self.chunkSize, max(512, Int(min(Int64(Self.chunkSize), byteBudget))))
        var firstBuffer = [UInt8](repeating: 0, count: initialReadSize)
        var firstCount = 0
        while true {
            try checkCancellation()
            let count = firstBuffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, $0.count) }
            if count < 0 && errno == EINTR { continue }
            if count < 0 {
                return .file(ScanResult(offset: nil, bytesRead: 0, reachedLimit: false, readError: true, excerpt: nil))
            }
            firstCount = count
            break
        }

        switch Self.classifyMagic(firstBuffer, count: firstCount) {
        case .zip:
            let archiveScan = try scanOpenZIP(
                fd: fd, before: initial, needle: needle, regexDatabase: regexDatabase,
                caseSensitive: caseSensitive, byteBudget: byteBudget, entryBudget: entryBudget,
                filesBase: filesBase, bytesBase: bytesBase, onProgress: onProgress
            )
            return .archive(archiveScan)
        case .tar:
            let archiveScan = try scanOpenTAR(
                fd: fd, source: initial, isGzip: false, needle: needle, regexDatabase: regexDatabase,
                caseSensitive: caseSensitive, byteBudget: byteBudget, entryBudget: entryBudget,
                filesBase: filesBase, bytesBase: bytesBase, onProgress: onProgress
            )
            return .archive(archiveScan)
        case .unsupportedArchive:
            return .unsupportedArchive
        case .regular:
            let fileResult = try scanOpenFile(
                fd: fd, initial: initial, firstBuffer: firstBuffer, firstCount: firstCount,
                needle: needle, regexDatabase: regexDatabase, caseSensitive: caseSensitive,
                byteBudget: byteBudget, filesBase: filesBase, bytesBase: bytesBase,
                onProgress: onProgress
            )
            return .file(fileResult)
        }
    }

    private struct ScanResult { let offset: Int64?; let bytesRead: Int64; let reachedLimit: Bool; let readError: Bool; let excerpt: String? }

    private func scanOpenFile(
        fd: Int32,
        initial: stat,
        firstBuffer: [UInt8],
        firstCount: Int,
        needle: Data,
        regexDatabase: VectorscanRegexDatabase?,
        caseSensitive: Bool,
        byteBudget: Int64,
        filesBase: Int,
        bytesBase: Int64,
        onProgress: @Sendable (Int, Int64) -> Void
    ) throws -> ScanResult {
        var scanner = regexDatabase == nil ? ByteScanner(needle: needle, caseSensitive: caseSensitive) : nil
        let regexStream = try regexDatabase?.makeStream(stopOnFirstMatch: true)
        var total: Int64 = 0
        var offset: Int64?
        let query = String(decoding: needle, as: UTF8.self)
        let byteOrder = Self.fileTextByteOrder(from: firstBuffer, count: firstCount)
        let queryByteCount = byteOrder == .utf8 ? needle.count : query.utf16.count * 2
        let maximumExcerptWindow = min(max(queryByteCount + 256, 512), 1_048_576)
        var excerptWindow = Data()
        var excerptWindowStart: Int64 = 0
        var excerpt: String?
        var pendingFirstChunk: Data? = firstCount > 0 ? Data(firstBuffer.prefix(Int(min(Int64(firstCount), byteBudget)))) : nil
        var reachedEOF = firstCount == 0
        var buffer = [UInt8](repeating: 0, count: Self.chunkSize)

        while true {
            try checkCancellation()
            let chunk: Data
            if let initialChunk = pendingFirstChunk {
                pendingFirstChunk = nil
                chunk = initialChunk
            } else if reachedEOF {
                break
            } else {
                let allowance = min(Int64(Self.chunkSize), byteBudget - total)
                if allowance <= 0 {
                    if total == Int64(initial.st_size) { break }
                    return ScanResult(offset: offset, bytesRead: total, reachedLimit: true, readError: false, excerpt: excerpt)
                }
                let count = buffer.withUnsafeMutableBytes { Darwin.read(fd, $0.baseAddress!, Int(allowance)) }
                if count == 0 { break }
                if count < 0 { if errno == EINTR { continue }; return ScanResult(offset: offset, bytesRead: total, reachedLimit: false, readError: true, excerpt: nil) }
                chunk = Data(buffer.prefix(count))
            }
            total += Int64(chunk.count)
            onProgress(filesBase + 1, bytesBase + total)
            if let regexStream {
                if !regexStream.hasTerminated {
                    try regexStream.consume(chunk)
                    if let found = regexStream.matchRange { offset = min(offset ?? found.start, found.start) }
                }
            } else if var literalScanner = scanner {
                if offset == nil { offset = literalScanner.consume(chunk) }
                scanner = literalScanner
            }
            excerptWindow.append(chunk)
            if excerpt == nil, let regexStream, let match = regexStream.matchRange {
                offset = min(offset ?? match.start, match.start)
                // Wait until trailing context bytes are available (or EOF/budget reached)
                // before freezing a regex excerpt when stopOnFirstMatch halted early.
                let desiredEnd = max(match.start + 1, min(match.end, match.start + 256)) + 80
                if total >= desiredEnd || total >= Int64(initial.st_size) || total >= byteBudget {
                    excerpt = Self.safeRegexExcerpt(excerptWindow, start: excerptWindowStart,
                                                    total: total, match: match)
                }
            } else if excerpt == nil, regexStream == nil, let offset {
                var contextStart = max(0, offset - 80)
                var contextEnd = min(total, offset + Int64(queryByteCount) + 80)
                if byteOrder != .utf8 {
                    if contextStart > 2, (contextStart - 2).isMultiple(of: 2) == false { contextStart += 1 }
                    if contextEnd > 2, (contextEnd - 2).isMultiple(of: 2) == false { contextEnd -= 1 }
                }
                if contextStart >= excerptWindowStart, contextEnd <= total, contextEnd >= contextStart {
                    let lower = Int(contextStart - excerptWindowStart)
                    let upper = Int(contextEnd - excerptWindowStart)
                    let lowerIndex = excerptWindow.index(excerptWindow.startIndex, offsetBy: lower)
                    let upperIndex = excerptWindow.index(excerptWindow.startIndex, offsetBy: upper)
                    excerpt = Self.safeExcerpt(Data(excerptWindow[lowerIndex..<upperIndex]), query: query,
                                               caseSensitive: caseSensitive, byteOrder: byteOrder)
                }
            }
            if excerptWindow.count > maximumExcerptWindow {
                let removeCount = excerptWindow.count - maximumExcerptWindow
                excerptWindow.removeFirst(removeCount)
                excerptWindowStart += Int64(removeCount)
            }
            // Stop reading further chunks once we already have a file-level match
            // and sufficient context bytes for the excerpt (while still respecting
            // exact byteBudget exhaustion reporting).
            if let offset, total < byteBudget {
                let contextSufficient = total >= offset + Int64(max(queryByteCount, 256)) + 80
                if excerpt != nil || contextSufficient {
                    break
                }
            }
            if total >= byteBudget && total < Int64(initial.st_size) {
                return ScanResult(offset: offset, bytesRead: total, reachedLimit: true, readError: false, excerpt: excerpt)
            }
            if total >= Int64(initial.st_size) {
                reachedEOF = true
            }
        }
        if let regexStream, let finalRange = try regexStream.finish() {
            offset = min(offset ?? finalRange.start, finalRange.start)
            if excerpt == nil {
                excerpt = Self.safeRegexExcerpt(excerptWindow, start: excerptWindowStart,
                                                total: total, match: finalRange)
            }
        }
        var final = stat()
        guard fstat(fd, &final) == 0, initial.st_dev == final.st_dev, initial.st_ino == final.st_ino,
              initial.st_size == final.st_size, initial.st_mtimespec.tv_sec == final.st_mtimespec.tv_sec,
              initial.st_mtimespec.tv_nsec == final.st_mtimespec.tv_nsec else {
            return ScanResult(offset: nil, bytesRead: total, reachedLimit: false, readError: true, excerpt: nil)
        }
        return ScanResult(offset: offset, bytesRead: total, reachedLimit: false, readError: false,
                          excerpt: excerpt)
    }

    private struct MemberMatch { let path: String; let offset: Int64?; let size: Int64; let ordinal: Int; let excerpt: String? }
    private struct ArchiveScan { let results: [MemberMatch]; let bytesRead: Int64; let entriesVisited: Int; let filesRead: Int; let skips: [String: Int]; let reachedLimit: Bool }

    private func scanZIP(at url: URL, needle: Data, regexDatabase: VectorscanRegexDatabase?, caseSensitive: Bool, byteBudget: Int64, entryBudget: Int,
                         filesBase: Int, bytesBase: Int64,
                         onProgress: @Sendable (Int, Int64) -> Void) throws -> ArchiveScan {
        let fd = fileOpener(url)
        guard fd >= 0 else { throw SearchArchiveError.invalid }
        defer { Darwin.close(fd) }
        var before = stat()
        guard fstat(fd, &before) == 0, before.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG) else { throw SearchArchiveError.invalid }
        return try scanOpenZIP(fd: fd, before: before, needle: needle, regexDatabase: regexDatabase,
                               caseSensitive: caseSensitive, byteBudget: byteBudget, entryBudget: entryBudget,
                               filesBase: filesBase, bytesBase: bytesBase, onProgress: onProgress)
    }

    private func scanOpenZIP(fd: Int32, before: stat, needle: Data, regexDatabase: VectorscanRegexDatabase?, caseSensitive: Bool, byteBudget: Int64, entryBudget: Int,
                             filesBase: Int, bytesBase: Int64,
                             onProgress: @Sendable (Int, Int64) -> Void) throws -> ArchiveScan {
        let sourceCost = max(Int64(0), Int64(before.st_size))
        guard sourceCost < byteBudget else {
            return ArchiveScan(results: [], bytesRead: byteBudget, entriesVisited: 0, filesRead: 0, skips: [:], reachedLimit: true)
        }
        let expandedBudget = byteBudget - sourceCost
        guard let cancellation = ArchiveScanCancellation() else { throw SearchArchiveError.invalid }
        let cancellationWatcher = withUnsafeCurrentTask { task -> DispatchSourceTimer? in
            guard let task else { return nil }
            let timer = DispatchSource.makeTimerSource()
            timer.schedule(deadline: .now(), repeating: .milliseconds(20))
            timer.setEventHandler { if task.isCancelled { cancellation.cancel() } }
            timer.resume()
            return timer
        }
        defer { cancellationWatcher?.cancel() }
        let useGenericArchiveReader = Self.hasZIP64Locator(fd: fd, fileSize: Int64(before.st_size))
        guard let archive = useGenericArchiveReader
            ? rc_archive_reader_open_fd(fd, cancellation.pointer)
            : rc_zip_reader_open_fd(fd, cancellation.pointer) else {
            return ArchiveScan(results: [], bytesRead: sourceCost, entriesVisited: 0, filesRead: 0, skips: ["archive": 1], reachedLimit: false)
        }
        defer {
            if useGenericArchiveReader { rc_archive_reader_close(archive) }
            else { rc_zip_reader_close(archive) }
        }
        var matches: [MemberMatch] = [], skips: [String: Int] = [:]
        var entries = 0, files = 0
        var consumed: Int64 = 0
        onProgress(filesBase, bytesBase + sourceCost)
        var buffer = [UInt8](repeating: 0, count: Self.chunkSize)
        while true {
            try checkCancellation()
            var pathPointer: UnsafePointer<CChar>?
            var type: Int32 = 0
            var declaredSize: Int64 = 0
            let status = useGenericArchiveReader
                ? rc_archive_reader_next_header(archive, &pathPointer, &type, &declaredSize, UInt64(max(0, expandedBudget)))
                : rc_zip_reader_next_header(archive, &pathPointer, &type, &declaredSize, UInt64(max(0, expandedBudget)))
            if status == 0 { break }
            guard status == 1, let pathPointer else {
                let errorPtr = useGenericArchiveReader ? rc_archive_reader_error(archive) : rc_zip_reader_error(archive)
                let message = errorPtr.map(String.init(cString:)) ?? ""
                if message.localizedCaseInsensitiveContains("limit exceeded") {
                    return ArchiveScan(results: matches, bytesRead: sourceCost + consumed, entriesVisited: entries, filesRead: files, skips: skips, reachedLimit: true)
                }
                if message.localizedCaseInsensitiveContains("cancel") { throw CancellationError() }
                skips["archive", default: 0] += 1
                return ArchiveScan(results: matches, bytesRead: sourceCost + consumed, entriesVisited: entries, filesRead: files, skips: skips, reachedLimit: false)
            }
            entries += 1
            if entries > entryBudget { return ArchiveScan(results: matches, bytesRead: sourceCost + consumed, entriesVisited: entries, filesRead: files, skips: skips, reachedLimit: true) }
            let path = String(cString: pathPointer)
            let safe = safeArchivePath(path)
            if !safe { skips["unsafePath", default: 0] += 1 }
            let regular = type == Int32(RC_TAR_ENTRY_REGULAR)
            if !regular { skips[type == Int32(RC_TAR_ENTRY_LINK) ? "link" : "special", default: 0] += 1 }
            let nested = safe && isNestedArchiveName(path)
            if nested { skips["nestedArchive", default: 0] += 1 }
            let eligible = safe && regular && !nested
            var scanner = regexDatabase == nil && eligible ? ByteScanner(needle: needle, caseSensitive: caseSensitive) : nil
            let regexStream = eligible ? try regexDatabase?.makeStream(stopOnFirstMatch: true) : nil
            var memberBytes: Int64 = 0
            var excerptWindow = Data()
            var excerptWindowStart: Int64 = 0
            var capturedExcerpt: String?
            while true {
                try checkCancellation()
                let count = buffer.withUnsafeMutableBytes { bytes in
                    useGenericArchiveReader
                        ? rc_archive_reader_read_data(archive, bytes.baseAddress!, bytes.count, UInt64(max(0, expandedBudget)))
                        : rc_zip_reader_read_data(archive, bytes.baseAddress!, bytes.count, UInt64(max(0, expandedBudget)))
                }
                if count == 0 { break }
                guard count > 0 else {
                    let errorPtr = useGenericArchiveReader ? rc_archive_reader_error(archive) : rc_zip_reader_error(archive)
                    let message = errorPtr.map(String.init(cString:)) ?? ""
                    if message.localizedCaseInsensitiveContains("limit exceeded") {
                        return ArchiveScan(results: matches, bytesRead: sourceCost + consumed, entriesVisited: entries, filesRead: files, skips: skips, reachedLimit: true)
                    }
                    if message.localizedCaseInsensitiveContains("cancel") { throw CancellationError() }
                    skips["archiveEntry", default: 0] += 1
                    return ArchiveScan(results: matches, bytesRead: sourceCost + consumed, entriesVisited: entries, filesRead: files, skips: skips, reachedLimit: false)
                }
                let amount = Int64(count); consumed += amount; memberBytes += amount
                onProgress(filesBase + files + 1, bytesBase + sourceCost + consumed)
                if eligible {
                    if let regexStream {
                        let needsScan = !regexStream.hasTerminated
                        let needsExcerpt = capturedExcerpt == nil && (regexStream.matchRange.map { memberBytes < $0.start + 336 + Int64(count) } ?? true)
                        if needsScan || needsExcerpt {
                            let data = Data(buffer.prefix(Int(count)))
                            if needsScan { try regexStream.consume(data) }
                            if capturedExcerpt == nil {
                                excerptWindow.append(data)
                                if let match = regexStream.matchRange,
                                   memberBytes >= max(match.start + 1, min(match.end, match.start + 256)) + 80 {
                                    capturedExcerpt = Self.safeRegexExcerpt(excerptWindow, start: excerptWindowStart,
                                                                            total: memberBytes, match: match)
                                }
                                if excerptWindow.count > 1_048_576 {
                                    let excess = excerptWindow.count - 1_048_576
                                    excerptWindow.removeFirst(excess)
                                    excerptWindowStart += Int64(excess)
                                }
                            }
                        }
                    } else if var literalScanner = scanner, literalScanner.firstMatchOffset == nil {
                        let data = Data(buffer.prefix(Int(count)))
                        _ = literalScanner.consume(data)
                        scanner = literalScanner
                    }
                }
            }
            if eligible {
                files += 1
                let regexMatch = try regexStream?.finish()
                let offset = regexMatch?.start ?? scanner?.firstMatchOffset
                if let offset {
                    let excerpt = capturedExcerpt ?? regexMatch.flatMap {
                        Self.safeRegexExcerpt(excerptWindow, start: excerptWindowStart,
                                              total: memberBytes, match: $0)
                    }
                    matches.append(MemberMatch(path: path, offset: offset, size: max(0, declaredSize),
                                               ordinal: entries, excerpt: excerpt))
                }
            }
        }
        var after = stat()
        guard fstat(fd, &after) == 0, before.st_dev == after.st_dev, before.st_ino == after.st_ino,
              before.st_size == after.st_size, before.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec else { throw SearchArchiveError.invalid }
        return ArchiveScan(results: matches, bytesRead: sourceCost + consumed, entriesVisited: entries, filesRead: files, skips: skips, reachedLimit: false)
    }

    private static func hasZIP64Locator(fd: Int32, fileSize: Int64) -> Bool {
        guard fileSize >= 20 else { return false }
        let tailLimit = Int64(65_557 + 10_239 + 20)
        let readLength = Int(min(fileSize, tailLimit))
        let offset = off_t(fileSize - Int64(readLength))
        var tail = [UInt8](repeating: 0, count: readLength)
        var totalRead = 0
        while totalRead < readLength {
            let count = tail.withUnsafeMutableBytes { bytes in
                Darwin.pread(fd, bytes.baseAddress!.advanced(by: totalRead), readLength - totalRead, offset + off_t(totalRead))
            }
            if count > 0 { totalRead += count; continue }
            if count < 0 && errno == EINTR { continue }
            return false
        }
        let locatorSignature: [UInt8] = [0x50, 0x4B, 0x06, 0x07]
        return Data(tail).range(of: Data(locatorSignature), options: .backwards) != nil
    }

    private func scanTAR(at url: URL, needle: Data, regexDatabase: VectorscanRegexDatabase?, caseSensitive: Bool, byteBudget: Int64, entryBudget: Int,
                         filesBase: Int, bytesBase: Int64,
                         onProgress: @Sendable (Int, Int64) -> Void) throws -> ArchiveScan {
        let fd = fileOpener(url)
        guard fd >= 0 else { throw SearchArchiveError.invalid }
        defer { Darwin.close(fd) }
        var source = stat()
        guard fstat(fd, &source) == 0, source.st_mode & mode_t(S_IFMT) == mode_t(S_IFREG), source.st_size >= 0 else {
            throw SearchArchiveError.invalid
        }
        let isGzip = url.lastPathComponent.lowercased().hasSuffix(".gz") || url.pathExtension.lowercased() == "tgz"
        return try scanOpenTAR(fd: fd, source: source, isGzip: isGzip, needle: needle, regexDatabase: regexDatabase,
                               caseSensitive: caseSensitive, byteBudget: byteBudget, entryBudget: entryBudget,
                               filesBase: filesBase, bytesBase: bytesBase, onProgress: onProgress)
    }

    private func scanOpenTAR(fd: Int32, source: stat, isGzip: Bool, needle: Data, regexDatabase: VectorscanRegexDatabase?, caseSensitive: Bool, byteBudget: Int64, entryBudget: Int,
                             filesBase: Int, bytesBase: Int64,
                             onProgress: @Sendable (Int, Int64) -> Void) throws -> ArchiveScan {
        guard UInt64(source.st_size) <= ArchiveIndex.maximumArchiveBytes else {
            return ArchiveScan(results: [], bytesRead: 0, entriesVisited: 0, filesRead: 0, skips: ["archiveLimit": 1], reachedLimit: false)
        }
        let physicalCost = Int64(source.st_size)
        guard physicalCost < byteBudget else {
            return ArchiveScan(results: [], bytesRead: byteBudget, entriesVisited: 0, filesRead: 0, skips: [:], reachedLimit: true)
        }
        let expandedBudget = byteBudget - physicalCost
        guard let cancellation = ArchiveScanCancellation() else { throw SearchArchiveError.invalid }
        let cancellationWatcher = withUnsafeCurrentTask { task -> DispatchSourceTimer? in
            guard let task else { return nil }
            let timer = DispatchSource.makeTimerSource()
            timer.schedule(deadline: .now(), repeating: .milliseconds(20))
            timer.setEventHandler { if task.isCancelled { cancellation.cancel() } }
            timer.resume()
            return timer
        }
        defer { cancellationWatcher?.cancel() }
        guard let reader = rc_tar_reader_open_fd(fd, isGzip ? 1 : 0, cancellation.pointer) else {
            return ArchiveScan(results: [], bytesRead: physicalCost, entriesVisited: 0, filesRead: 0,
                               skips: ["archive": 1], reachedLimit: false)
        }
        defer { rc_tar_reader_close(reader) }
        var matches: [MemberMatch] = [], skips: [String: Int] = [:]
        var consumed: Int64 = 0, entries = 0, files = 0
        var buffer = [UInt8](repeating: 0, count: Self.chunkSize)
        onProgress(filesBase, bytesBase + physicalCost)
        while true {
            try checkCancellation()
            var pathPointer: UnsafePointer<CChar>?
            var type: Int32 = 0
            var size: Int64 = 0
            let status = rc_tar_reader_next_header(reader, &pathPointer, &type, &size, UInt64(max(0, expandedBudget)))
            if status == 0 { break }
            if status < 0, tarErrorIsLimit(reader) {
                return ArchiveScan(results: matches, bytesRead: physicalCost + consumed, entriesVisited: entries, filesRead: files, skips: skips, reachedLimit: true)
            }
            guard status == 1, let pathPointer else {
                skips["archive", default: 0] += 1
                return ArchiveScan(results: matches, bytesRead: physicalCost + consumed, entriesVisited: entries, filesRead: files, skips: skips, reachedLimit: false)
            }
            entries += 1
            if entries > entryBudget { return ArchiveScan(results: matches, bytesRead: physicalCost + consumed, entriesVisited: entries, filesRead: files, skips: skips, reachedLimit: true) }
            let path = String(cString: pathPointer)
            guard safeArchivePath(path) else {
                skips["unsafePath", default: 0] += 1
                if try drainTAR(reader, buffer: &buffer, budget: expandedBudget, consumed: &consumed) { return ArchiveScan(results: matches, bytesRead: physicalCost + consumed, entriesVisited: entries, filesRead: files, skips: skips, reachedLimit: true) }
                continue
            }
            guard type == Int32(RC_TAR_ENTRY_REGULAR) else {
                skips[type == Int32(RC_TAR_ENTRY_LINK) ? "link" : "special", default: 0] += 1
                if try drainTAR(reader, buffer: &buffer, budget: expandedBudget, consumed: &consumed) { return ArchiveScan(results: matches, bytesRead: physicalCost + consumed, entriesVisited: entries, filesRead: files, skips: skips, reachedLimit: true) }
                continue
            }
            if isNestedArchiveName(path) {
                skips["nestedArchive", default: 0] += 1
                if try drainTAR(reader, buffer: &buffer, budget: expandedBudget, consumed: &consumed) { return ArchiveScan(results: matches, bytesRead: physicalCost + consumed, entriesVisited: entries, filesRead: files, skips: skips, reachedLimit: true) }
                continue
            }
            var scanner = regexDatabase == nil ? ByteScanner(needle: needle, caseSensitive: caseSensitive) : nil
            let regexStream = try regexDatabase?.makeStream(stopOnFirstMatch: true)
            var memberBytes: Int64 = 0
            var excerptWindow = Data()
            var excerptWindowStart: Int64 = 0
            var capturedExcerpt: String?
            while true {
                try checkCancellation()
                let count = buffer.withUnsafeMutableBytes { bytes in
                    rc_tar_reader_read_data(reader, bytes.baseAddress!, bytes.count, UInt64(max(0, expandedBudget)))
                }
                if count == 0 { break }
                if count < 0, tarErrorIsLimit(reader) {
                    return ArchiveScan(results: matches, bytesRead: physicalCost + consumed, entriesVisited: entries, filesRead: files, skips: skips, reachedLimit: true)
                }
                guard count > 0 else {
                    skips["archiveEntry", default: 0] += 1
                    return ArchiveScan(results: matches, bytesRead: physicalCost + consumed, entriesVisited: entries, filesRead: files, skips: skips, reachedLimit: false)
                }
                let amount = Int64(count); consumed += amount; memberBytes += amount
                onProgress(filesBase + files + 1, bytesBase + consumed)
                if let regexStream {
                    let needsScan = !regexStream.hasTerminated
                    let needsExcerpt = capturedExcerpt == nil && (regexStream.matchRange.map { memberBytes < $0.start + 336 + Int64(count) } ?? true)
                    if needsScan || needsExcerpt {
                        let data = Data(buffer.prefix(Int(count)))
                        if needsScan { try regexStream.consume(data) }
                        if capturedExcerpt == nil {
                            excerptWindow.append(data)
                            if let match = regexStream.matchRange,
                               memberBytes >= max(match.start + 1, min(match.end, match.start + 256)) + 80 {
                                capturedExcerpt = Self.safeRegexExcerpt(excerptWindow, start: excerptWindowStart,
                                                                        total: memberBytes, match: match)
                            }
                            if excerptWindow.count > 1_048_576 {
                                let excess = excerptWindow.count - 1_048_576
                                excerptWindow.removeFirst(excess)
                                excerptWindowStart += Int64(excess)
                            }
                        }
                    }
                } else if var literalScanner = scanner, literalScanner.firstMatchOffset == nil {
                    let data = Data(buffer.prefix(Int(count)))
                    _ = literalScanner.consume(data)
                    scanner = literalScanner
                }
                if consumed >= expandedBudget && size > memberBytes { return ArchiveScan(results: matches, bytesRead: physicalCost + consumed, entriesVisited: entries, filesRead: files, skips: skips, reachedLimit: true) }
            }
            files += 1
            let regexMatch = try regexStream?.finish()
            if let offset = regexMatch?.start ?? scanner?.firstMatchOffset {
                let excerpt = capturedExcerpt ?? regexMatch.flatMap {
                    Self.safeRegexExcerpt(excerptWindow, start: excerptWindowStart,
                                          total: memberBytes, match: $0)
                }
                matches.append(MemberMatch(path: path, offset: offset, size: size,
                                           ordinal: entries, excerpt: excerpt))
            }
        }
        var after = stat()
        guard fstat(fd, &after) == 0, source.st_dev == after.st_dev, source.st_ino == after.st_ino,
              source.st_size == after.st_size, source.st_mtimespec.tv_sec == after.st_mtimespec.tv_sec,
              source.st_mtimespec.tv_nsec == after.st_mtimespec.tv_nsec else { throw SearchArchiveError.invalid }
        return ArchiveScan(results: matches, bytesRead: physicalCost + consumed, entriesVisited: entries, filesRead: files, skips: skips, reachedLimit: false)
    }

    private func drainTAR(_ reader: OpaquePointer, buffer: inout [UInt8], budget: Int64, consumed: inout Int64) throws -> Bool {
        while true {
            try checkCancellation()
            let count = buffer.withUnsafeMutableBytes { bytes in
                rc_tar_reader_read_data(reader, bytes.baseAddress!, bytes.count, UInt64(max(0, budget)))
            }
            if count == 0 { return false }
            if count < 0 {
                if tarErrorIsLimit(reader) { return true }
                throw SearchArchiveError.invalid
            }
            consumed += count
        }
    }

    private func tarErrorIsLimit(_ reader: OpaquePointer) -> Bool {
        guard let error = rc_tar_reader_error(reader) else { return false }
        return String(cString: error).localizedCaseInsensitiveContains("limit exceeded")
    }

    private func safeArchivePath(_ path: String) -> Bool {
        // By scalars, as extraction reads the path (#271).
        !path.unicodeScalars.contains(where: { $0 == "\\" || $0.value == 0 }) &&
        !SystemArchiveService.entryComponents(path).contains(where: { $0.isEmpty || $0 == "." || $0 == ".." })
    }

    private enum SearchArchiveError: Error { case invalid, budget }

    private enum FileTextByteOrder { case utf8, utf16LittleEndian, utf16BigEndian }

    private static func fileTextByteOrder(from bytes: [UInt8], count: Int) -> FileTextByteOrder {
        guard count >= 2 else { return .utf8 }
        if bytes[0] == 0xFF && bytes[1] == 0xFE { return .utf16LittleEndian }
        if bytes[0] == 0xFE && bytes[1] == 0xFF { return .utf16BigEndian }
        return .utf8
    }

    private static func safeExcerpt(_ data: Data, query: String, caseSensitive: Bool,
                                    byteOrder: FileTextByteOrder) -> String? {
        let text: String?
        switch byteOrder {
        case .utf8:
            let content = data.starts(with: [0xEF, 0xBB, 0xBF]) ? Data(data.dropFirst(3)) : data
            text = Self.decodeUTF8Excerpt(content)
        case .utf16LittleEndian:
            let content = data.starts(with: [0xFF, 0xFE]) ? Data(data.dropFirst(2)) : data
            text = String(data: content, encoding: .utf16LittleEndian)
        case .utf16BigEndian:
            let content = data.starts(with: [0xFE, 0xFF]) ? Data(data.dropFirst(2)) : data
            text = String(data: content, encoding: .utf16BigEndian)
        }
        if let text, !text.unicodeScalars.contains(where: { $0.value == 0 || ($0.value < 0x20 && $0.value != 9 && $0.value != 10 && $0.value != 13) }) {
            let nsText = text as NSString
            let options: NSString.CompareOptions = caseSensitive ? [] : [.caseInsensitive]
            let match = nsText.range(of: query, options: options, range: NSRange(location: 0, length: nsText.length), locale: Locale.current)
            guard match.location != NSNotFound, let matchRange = Range(match, in: text) else { return nil }
            let prefixDistance = text.distance(from: text.startIndex, to: matchRange.lowerBound)
            let suffixDistance = text.distance(from: matchRange.upperBound, to: text.endIndex)
            let lower = text.index(matchRange.lowerBound, offsetBy: -min(80, prefixDistance))
            let upper = text.index(matchRange.upperBound, offsetBy: min(80, suffixDistance))
            var excerpt = String(text[lower..<upper]).replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
            if lower != text.startIndex { excerpt = "…" + excerpt }
            if upper != text.endIndex { excerpt += "…" }
            return excerpt
        }
        return nil
    }

    private static func safeRegexExcerpt(_ window: Data, start windowStart: Int64,
                                         total: Int64, match: VectorscanMatchRange) -> String? {
        guard match.start >= windowStart, match.start <= total else { return nil }
        let lower = max(windowStart, match.start - 80)
        let shownMatchEnd = min(match.end, match.start + 256)
        let upper = min(total, max(match.start + 1, shownMatchEnd) + 80)
        guard upper >= lower, upper - lower <= 512 else { return nil }
        let lowerIndex = window.index(window.startIndex, offsetBy: Int(lower - windowStart))
        let upperIndex = window.index(window.startIndex, offsetBy: Int(upper - windowStart))
        guard upperIndex <= window.endIndex else { return nil }
        if let text = String(data: Data(window[lowerIndex..<upperIndex]), encoding: .utf8),
           !text.unicodeScalars.contains(where: {
               $0.value == 0 || ($0.value < 0x20 && $0.value != 9 && $0.value != 10 && $0.value != 13)
           }) {
            var excerpt = text.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
            if lower > match.start - 80 { excerpt = "…" + excerpt }
            if upper < match.end + 80 { excerpt += "…" }
            return excerpt
        }
        // When surrounding bytes include binary/control characters (or stopOnFirstMatch
        // halted at the first extending byte of a greedy match), expand around match.start
        // up to the nearest control/NUL byte boundary within [lower, upper].
        func isControlByte(_ byte: UInt8) -> Bool {
            byte == 0 || (byte < 0x20 && byte != 9 && byte != 10 && byte != 13)
        }
        let matchIndex = window.index(window.startIndex, offsetBy: Int(match.start - windowStart))
        guard matchIndex < upperIndex, !isControlByte(window[matchIndex]) else { return nil }
        var scanLeft = matchIndex
        while scanLeft > lowerIndex {
            let previous = window.index(before: scanLeft)
            if isControlByte(window[previous]) { break }
            scanLeft = previous
        }
        var scanRight = matchIndex
        while scanRight < upperIndex, !isControlByte(window[scanRight]) {
            scanRight = window.index(after: scanRight)
        }
        guard scanRight > matchIndex,
              let printable = Self.decodeUTF8Excerpt(Data(window[scanLeft..<scanRight])) else { return nil }
        var excerpt = printable.replacingOccurrences(of: "\n", with: " ").replacingOccurrences(of: "\r", with: " ")
        if scanLeft > lowerIndex || lower > match.start - 80 { excerpt = "…" + excerpt }
        if scanRight < upperIndex || upper < match.end + 80 { excerpt += "…" }
        return excerpt
    }

    private static func decodeUTF8Excerpt(_ data: Data) -> String? {
        if let text = String(data: data, encoding: .utf8) { return text }
        for leadingTrim in 1...min(3, data.count) {
            for trailingTrim in 0...min(3, data.count - leadingTrim) {
                let end = data.count - trailingTrim
                if let text = String(data: data[leadingTrim..<end], encoding: .utf8) { return text }
            }
        }
        return nil
    }
}

private struct ByteScanner {
    private var rawScanner: PatternScanner
    private var utf16Scanner: PatternScanner?
    private var header = Data()
    private var decidedBOM = false
    private let query: String
    private let caseSensitive: Bool
    private var unicodeText: UnicodeTextMatcher?
    private(set) var firstMatchOffset: Int64?

    init(needle: Data, caseSensitive: Bool) {
        query = String(data: needle, encoding: .utf8) ?? ""
        self.caseSensitive = caseSensitive
        rawScanner = PatternScanner(needle: needle.map { Self.fold($0, sensitive: caseSensitive) }, caseSensitive: caseSensitive)
        unicodeText = caseSensitive ? nil : UnicodeTextMatcher(query: query)
    }

    mutating func consume(_ data: Data) -> Int64? {
        if !decidedBOM {
            header.append(data)
            guard decideBOMIfPossible() else { return firstMatchOffset }
            let combined = consumeRecognized(header)
            header.removeAll(keepingCapacity: false)
            if let combined { firstMatchOffset = min(firstMatchOffset ?? combined, combined) }
            return firstMatchOffset
        }
        record(rawScanner.consume(data))
        if let found = utf16Scanner?.consume(data) { record(found) }
        if let found = unicodeText?.consume(data) {
            record(found)
        }
        return firstMatchOffset
    }

    private mutating func decideBOMIfPossible() -> Bool {
        guard let first = header.first else { return false }
        if first == 0xFF || first == 0xFE {
            guard header.count >= 2 else { return false }
            if header.starts(with: [0xFF, 0xFE]) {
                utf16Scanner = makeUTF16Scanner(littleEndian: true)
            } else if header.starts(with: [0xFE, 0xFF]) {
                utf16Scanner = makeUTF16Scanner(littleEndian: false)
            }
        } else if first == 0xEF {
            guard header.count >= 2 else { return false }
            if header.starts(with: [0xEF, 0xBB]) {
                guard header.count >= 3 else { return false }
            }
        }
        decidedBOM = true
        return true
    }

    private func makeUTF16Scanner(littleEndian: Bool) -> PatternScanner? {
        let encoding: String.Encoding = littleEndian ? .utf16LittleEndian : .utf16BigEndian
        guard let bytes = query.data(using: encoding) else { return nil }
        return PatternScanner(needle: bytes.map { Self.fold($0, sensitive: caseSensitive) }, caseSensitive: caseSensitive)
    }

    private mutating func consumeRecognized(_ bytes: Data) -> Int64? {
        record(rawScanner.consume(bytes))
        if let found = utf16Scanner?.consume(bytes) { record(found) }
        if let found = unicodeText?.consume(bytes) { record(found) }
        return firstMatchOffset
    }

    private mutating func record(_ offset: Int64?) {
        guard let offset else { return }
        firstMatchOffset = min(firstMatchOffset ?? offset, offset)
    }

    private static func fold(_ byte: UInt8, sensitive: Bool) -> UInt8 {
        !sensitive && (65...90).contains(byte) ? byte + 32 : byte
    }

    private struct PatternScanner {
        let needle: [UInt8]
        let caseSensitive: Bool
        var tail: [UInt8] = []
        var streamOffset: Int64 = 0
        var firstMatchOffset: Int64?

        mutating func consume(_ data: Data) -> Int64? {
            let incoming = data.map { ByteScanner.fold($0, sensitive: caseSensitive) }
            let combined = tail + incoming
            if firstMatchOffset == nil, needle.count <= combined.count {
                let finalStart = combined.count - needle.count
                if finalStart >= 0 {
                    for start in 0...finalStart where combined[start..<(start + needle.count)].elementsEqual(needle) {
                        firstMatchOffset = streamOffset - Int64(tail.count) + Int64(start)
                        break
                    }
                }
            }
            tail = Array(combined.suffix(max(0, needle.count - 1)))
            streamOffset += Int64(data.count)
            return firstMatchOffset
        }
    }

    private struct UnicodeTextMatcher {
        private enum Encoding { case undecided, utf8, utf16LE, utf16BE, invalid }
        private let query: String
        private var encoding: Encoding = .undecided
        private var header = Data()
        private var pending = Data()
        private var textTail = ""
        private var processedByteOffset: Int64 = 0
        private var firstMatch: Int64?

        init(query: String) { self.query = query }

        mutating func consume(_ chunk: Data) -> Int64? {
            guard encoding != .invalid else { return firstMatch }
            if encoding == .undecided {
                header.append(chunk)
                guard decideEncodingIfPossible() else { return nil }
                let prefix = header
                header.removeAll(keepingCapacity: false)
                let start: Int
                switch encoding {
                case .utf16LE, .utf16BE: start = 2
                case .utf8: start = prefix.starts(with: [0xEF, 0xBB, 0xBF]) ? 3 : 0
                default: return nil
                }
                processedByteOffset = Int64(start)
                return process(Data(prefix.dropFirst(min(start, prefix.count))))
            }
            return process(chunk)
        }

        private mutating func decideEncodingIfPossible() -> Bool {
            if header.starts(with: [0xFF, 0xFE]) { encoding = .utf16LE; return true }
            if header.starts(with: [0xFE, 0xFF]) { encoding = .utf16BE; return true }
            if header.count >= 2 {
                if header.starts(with: [0xEF, 0xBB]) && header.count < 3 { return false }
                encoding = .utf8
                return true
            }
            return false
        }

        private mutating func process(_ bytes: Data) -> Int64? {
            pending.append(bytes)
            let decoded: String?
            let consumed: Int
            switch encoding {
            case .utf8:
                if let value = String(data: pending, encoding: .utf8) { decoded = value; consumed = pending.count }
                else {
                    var candidate: (String, Int)?
                    for trim in 1...min(3, pending.count) {
                        let length = pending.count - trim
                        if let value = String(data: pending.prefix(length), encoding: .utf8) { candidate = (value, length); break }
                    }
                    guard let candidate else { encoding = .invalid; pending.removeAll(); return nil }
                    decoded = candidate.0; consumed = candidate.1
                }
            case .utf16LE, .utf16BE:
                let endian: String.Encoding = encoding == .utf16LE ? .utf16LittleEndian : .utf16BigEndian
                if let value = String(data: pending, encoding: endian) { decoded = value; consumed = pending.count }
                else {
                    var candidate: (String, Int)?
                    for trim in [2, 4, 6, 8] where trim <= pending.count {
                        let length = pending.count - trim
                        guard length % 2 == 0 else { continue }
                        if let value = String(data: pending.prefix(length), encoding: endian) { candidate = (value, length); break }
                    }
                    guard let candidate else { encoding = .invalid; pending.removeAll(); return nil }
                    decoded = candidate.0; consumed = candidate.1
                }
            case .invalid, .undecided: return nil
            }
            pending = Data(pending.dropFirst(consumed))
            let baseOffset = processedByteOffset
            let width = encoding == .utf8 ? 1 : 2
            processedByteOffset += Int64(consumed)
            let combined = textTail + (decoded ?? "")
            let found = (combined as NSString).range(of: query, options: [.caseInsensitive],
                                                      range: NSRange(location: 0, length: (combined as NSString).length),
                                                      locale: Locale.current)
            if firstMatch == nil, let range = Range(found, in: combined) {
                let prefix = String(combined[..<range.lowerBound])
                let tailBytes = width == 1 ? textTail.utf8.count : textTail.utf16.count * 2
                let prefixBytes = width == 1 ? prefix.utf8.count : prefix.utf16.count * 2
                let matchedOffset = baseOffset - Int64(tailBytes) + Int64(prefixBytes)
                firstMatch = max(0, matchedOffset)
            }
            let keepCount = max(query.count * 4 + 8, 32)
            textTail = String(combined.suffix(keepCount))
            return firstMatch
        }
    }
}
