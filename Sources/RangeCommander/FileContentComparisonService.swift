import Darwin
import Foundation

enum FileContentComparisonSide: String, Sendable {
    case left
    case right
}

struct FileContentComparisonRequest: Equatable, Sendable {
    let leftURL: URL
    let rightURL: URL

    init(leftURL: URL, rightURL: URL) {
        self.leftURL = leftURL.standardizedFileURL
        self.rightURL = rightURL.standardizedFileURL
    }
}

enum FileTextEncoding: String, Equatable, Sendable {
    case utf8
    case utf16LittleEndian
    case utf16BigEndian

    var localizedName: String {
        switch self {
        case .utf8: L10n.string("contentComparison.encoding.utf8")
        case .utf16LittleEndian: L10n.string("contentComparison.encoding.utf16LE")
        case .utf16BigEndian: L10n.string("contentComparison.encoding.utf16BE")
        }
    }
}

enum FileContentLineChange: String, Equatable, Sendable {
    case unchanged
    case changed
    case deleted
    case inserted
}

struct FileContentComparisonRow: Equatable, Sendable {
    let leftLineNumber: Int?
    let leftText: String?
    let leftChange: FileContentLineChange?
    let rightLineNumber: Int?
    let rightText: String?
    let rightChange: FileContentLineChange?

    var containsDifference: Bool {
        func isDifference(_ change: FileContentLineChange?) -> Bool {
            guard let change else { return false }
            return change != .unchanged
        }
        return isDifference(leftChange) || isDifference(rightChange)
    }
}

struct FileContentComparisonResult: Equatable, Sendable {
    let request: FileContentComparisonRequest
    let leftEncoding: FileTextEncoding
    let rightEncoding: FileTextEncoding
    let rows: [FileContentComparisonRow]

    var isIdentical: Bool {
        rows.allSatisfy { $0.leftChange == .unchanged && $0.rightChange == .unchanged }
    }

    /// Row offsets for the first row of each contiguous difference block.
    var differenceRowIndices: [Int] {
        rows.enumerated().compactMap { index, row in
            guard row.containsDifference else { return nil }
            return index == 0 || !rows[index - 1].containsDifference ? index : nil
        }
    }
}

enum FileContentComparisonError: LocalizedError, Equatable, Sendable {
    case unsupportedFile(URL)
    case missingFile(URL)
    case permissionRequired(URL)
    case permissionCancelled(URL)
    case readFailed(URL)
    case fileChanged(URL)
    case binaryFile(URL)
    case unsupportedEncoding(URL)
    case fileTooLarge(URL)
    case tooManyLines(URL)
    case diffTooComplex
    case cancelled

    var localizedMessage: String {
        switch self {
        case .unsupportedFile(let url): L10n.string("contentComparison.error.unsupported", url.path)
        case .missingFile(let url): L10n.string("contentComparison.error.missing", url.path)
        case .permissionRequired(let url), .permissionCancelled(let url):
            L10n.string("contentComparison.error.permission", url.path)
        case .readFailed(let url): L10n.string("contentComparison.error.read", url.path)
        case .fileChanged(let url): L10n.string("contentComparison.error.changed", url.path)
        case .binaryFile(let url): L10n.string("contentComparison.error.binary", url.path)
        case .unsupportedEncoding(let url): L10n.string("contentComparison.error.encoding", url.path)
        case .fileTooLarge(let url): L10n.string("contentComparison.error.fileLimit", url.path)
        case .tooManyLines(let url): L10n.string("contentComparison.error.lineLimit", url.path)
        case .diffTooComplex: L10n.string("contentComparison.error.workLimit")
        case .cancelled: L10n.string("contentComparison.cancelled")
        }
    }

    var errorDescription: String? { localizedMessage }
}

enum FileContentComparisonMode: Equatable {
    case text
    case bytes
}

enum FileContentComparisonStatus: Equatable {
    case comparing
    case comparingBytes(completedBytes: Int64, totalBytes: Int64)
    case requestingPermission(FileContentComparisonSide, URL)
    case completed(FileContentComparisonResult)
    case byteComparisonCompleted(FileByteComparisonResult)
    case failed(FileContentComparisonError)
    case byteComparisonFailed(FileByteComparisonError)
    case cancelled
}

struct FileContentComparisonPresentation: Identifiable, Equatable {
    let id: UUID
    let leftTabID: UUID
    let rightTabID: UUID
    let request: FileContentComparisonRequest
    let mode: FileContentComparisonMode
    var status: FileContentComparisonStatus
}

struct FileContentComparisonService: Sendable {
    static let maximumFileSize = 1_048_576
    static let maximumLineCount = 20_000
    static let maximumDiffCells = 2_000_000

    private struct FileFingerprint: Equatable {
        let device: UInt64
        let inode: UInt64
        let mode: UInt16
        let size: Int64
        let modifiedSeconds: Int64
        let modifiedNanoseconds: Int64
        let changedSeconds: Int64
        let changedNanoseconds: Int64

        init(_ info: stat) {
            device = UInt64(info.st_dev)
            inode = UInt64(info.st_ino)
            mode = UInt16(info.st_mode & S_IFMT)
            size = Int64(info.st_size)
            modifiedSeconds = Int64(info.st_mtimespec.tv_sec)
            modifiedNanoseconds = Int64(info.st_mtimespec.tv_nsec)
            changedSeconds = Int64(info.st_ctimespec.tv_sec)
            changedNanoseconds = Int64(info.st_ctimespec.tv_nsec)
        }
    }

    private struct DecodedText {
        let text: String
        let encoding: FileTextEncoding
    }

    private struct ExactLine: Hashable {
        let scalars: [UInt32]

        init(_ text: String) {
            scalars = text.unicodeScalars.map(\.value)
        }
    }

    /// Checks the selected item itself without following a symbolic link.
    static func isRegularFileWithoutFollowingSymlinks(at url: URL) -> Bool {
        guard url.isFileURL else { return false }
        var info = stat()
        return url.path.withCString { Darwin.lstat($0, &info) == 0 && (info.st_mode & S_IFMT) == S_IFREG }
    }

    func compare(_ request: FileContentComparisonRequest) throws -> FileContentComparisonResult {
        try Task.checkCancellation()
        let left = try readTextFile(at: request.leftURL)
        try Task.checkCancellation()
        let right = try readTextFile(at: request.rightURL)
        try Task.checkCancellation()
        let rows = try Self.makeRows(left.text, right.text, leftURL: request.leftURL, rightURL: request.rightURL)
        try Task.checkCancellation()
        return FileContentComparisonResult(
            request: request,
            leftEncoding: left.encoding,
            rightEncoding: right.encoding,
            rows: rows
        )
    }

    private func readTextFile(at url: URL) throws -> DecodedText {
        guard url.isFileURL else { throw FileContentComparisonError.unsupportedFile(url) }
        let before = try fingerprint(at: url)
        guard before.mode == UInt16(S_IFREG) else { throw FileContentComparisonError.unsupportedFile(url) }
        guard before.size <= Int64(Self.maximumFileSize) else { throw FileContentComparisonError.fileTooLarge(url) }

        let descriptor = url.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard descriptor >= 0 else { throw Self.fileError(url, errno: errno) }
        defer { _ = Darwin.close(descriptor) }

        var openedInfo = stat()
        guard Darwin.fstat(descriptor, &openedInfo) == 0 else { throw Self.fileError(url, errno: errno) }
        let opened = FileFingerprint(openedInfo)
        guard opened == before, opened.mode == UInt16(S_IFREG) else {
            throw FileContentComparisonError.fileChanged(url)
        }
        guard opened.size <= Int64(Self.maximumFileSize) else { throw FileContentComparisonError.fileTooLarge(url) }

        var data = Data()
        data.reserveCapacity(Int(opened.size))
        var buffer = [UInt8](repeating: 0, count: 64 * 1024)
        while data.count <= Self.maximumFileSize {
            try Task.checkCancellation()
            let remainingWithProbe = Self.maximumFileSize + 1 - data.count
            let amount = min(buffer.count, remainingWithProbe)
            let bytesRead = Darwin.read(descriptor, &buffer, amount)
            guard bytesRead >= 0 else { throw Self.fileError(url, errno: errno) }
            if bytesRead == 0 { break }
            data.append(contentsOf: buffer.prefix(bytesRead))
            if data.count > Self.maximumFileSize { throw FileContentComparisonError.fileTooLarge(url) }
        }

        var afterInfo = stat()
        guard Darwin.fstat(descriptor, &afterInfo) == 0 else { throw Self.fileError(url, errno: errno) }
        var pathInfo = stat()
        guard url.path.withCString({ Darwin.lstat($0, &pathInfo) }) == 0 else {
            throw Self.fileError(url, errno: errno)
        }
        guard FileFingerprint(afterInfo) == opened,
              FileFingerprint(pathInfo) == opened,
              Int64(data.count) == opened.size else {
            throw FileContentComparisonError.fileChanged(url)
        }

        let decoded = try Self.decode(data, at: url)
        guard !decoded.text.unicodeScalars.contains(where: { $0.value == 0 }) else {
            throw FileContentComparisonError.binaryFile(url)
        }
        return DecodedText(text: Self.normalizedLineEndings(decoded.text), encoding: decoded.encoding)
    }

    private func fingerprint(at url: URL) throws -> FileFingerprint {
        var info = stat()
        guard url.path.withCString({ Darwin.lstat($0, &info) }) == 0 else {
            throw Self.fileError(url, errno: errno)
        }
        return FileFingerprint(info)
    }

    private static func fileError(_ url: URL, errno errorCode: Int32) -> FileContentComparisonError {
        switch errorCode {
        case ENOENT, ENOTDIR: .missingFile(url)
        case EACCES, EPERM: .permissionRequired(url)
        case ELOOP: .unsupportedFile(url)
        default: .readFailed(url)
        }
    }

    private static func decode(_ data: Data, at url: URL) throws -> DecodedText {
        if data.starts(with: [0xEF, 0xBB, 0xBF]) {
            guard let text = String(data: data.dropFirst(3), encoding: .utf8) else {
                throw FileContentComparisonError.unsupportedEncoding(url)
            }
            return DecodedText(text: text, encoding: .utf8)
        }
        if data.starts(with: [0xFF, 0xFE]) {
            guard let text = String(data: data.dropFirst(2), encoding: .utf16LittleEndian) else {
                throw FileContentComparisonError.unsupportedEncoding(url)
            }
            return DecodedText(text: text, encoding: .utf16LittleEndian)
        }
        if data.starts(with: [0xFE, 0xFF]) {
            guard let text = String(data: data.dropFirst(2), encoding: .utf16BigEndian) else {
                throw FileContentComparisonError.unsupportedEncoding(url)
            }
            return DecodedText(text: text, encoding: .utf16BigEndian)
        }
        guard let text = String(data: data, encoding: .utf8) else {
            throw FileContentComparisonError.unsupportedEncoding(url)
        }
        return DecodedText(text: text, encoding: .utf8)
    }

    private static func normalizedLineEndings(_ text: String) -> String {
        text.replacingOccurrences(of: "\r\n", with: "\n")
            .replacingOccurrences(of: "\r", with: "\n")
    }

    private static func makeRows(
        _ leftText: String,
        _ rightText: String,
        leftURL: URL,
        rightURL: URL
    ) throws -> [FileContentComparisonRow] {
        let leftLines = leftText.components(separatedBy: "\n")
        let rightLines = rightText.components(separatedBy: "\n")
        guard leftLines.count <= maximumLineCount else {
            throw FileContentComparisonError.tooManyLines(leftURL)
        }
        guard rightLines.count <= maximumLineCount else {
            throw FileContentComparisonError.tooManyLines(rightURL)
        }

        var internedLines: [ExactLine: Int] = [:]
        var nextID = 0
        func identifiers(for lines: [String]) -> [Int] {
            lines.map { line in
                let key = ExactLine(line)
                if let id = internedLines[key] { return id }
                let id = nextID
                nextID += 1
                internedLines[key] = id
                return id
            }
        }
        let leftIDs = identifiers(for: leftLines)
        let rightIDs = identifiers(for: rightLines)
        if leftIDs == rightIDs {
            return leftLines.enumerated().map { index, line in
                FileContentComparisonRow(
                    leftLineNumber: index + 1, leftText: line, leftChange: .unchanged,
                    rightLineNumber: index + 1, rightText: rightLines[index], rightChange: .unchanged
                )
            }
        }

        var prefix = 0
        while prefix < min(leftIDs.count, rightIDs.count), leftIDs[prefix] == rightIDs[prefix] {
            prefix += 1
        }
        var leftEnd = leftIDs.count
        var rightEnd = rightIDs.count
        while leftEnd > prefix, rightEnd > prefix,
              leftIDs[leftEnd - 1] == rightIDs[rightEnd - 1] {
            leftEnd -= 1
            rightEnd -= 1
        }
        let leftMiddleCount = leftEnd - prefix
        let rightMiddleCount = rightEnd - prefix

        enum Edit { case equal(Int, Int), delete(Int), insert(Int) }
        var edits = [Edit]()
        edits.reserveCapacity(leftLines.count + rightLines.count)
        for index in 0..<prefix { edits.append(.equal(index, index)) }

        if leftMiddleCount == 0 {
            for rightOffset in 0..<rightMiddleCount {
                edits.append(.insert(prefix + rightOffset))
            }
        } else if rightMiddleCount == 0 {
            for leftOffset in 0..<leftMiddleCount {
                edits.append(.delete(prefix + leftOffset))
            }
        } else {
            // Myers O((N + M) * D) shortest-edit-script diff using flat triangular
            // trace storage bounded by maximumDiffCells.
            let maxD = leftMiddleCount + rightMiddleCount
            let maxTraceD = min(maxD, Int((sqrt(Double(8 * maximumDiffCells + 1)) - 3.0) / 2.0))
            let vOffset = maxTraceD + 1
            var v = [Int](repeating: -1, count: 2 * maxTraceD + 3)
            var trace = [Int32]()
            trace.reserveCapacity(min(maximumDiffCells, 4096))

            var foundD: Int?
            var d = 0
            while d <= maxD {
                try Task.checkCancellation()
                guard d <= maxTraceD, trace.count + (d + 1) <= maximumDiffCells else {
                    throw FileContentComparisonError.diffTooComplex
                }

                if d == 0 {
                    var x = 0
                    var y = 0
                    while x < leftMiddleCount, y < rightMiddleCount,
                          leftIDs[prefix + x] == rightIDs[prefix + y] {
                        x += 1
                        y += 1
                    }
                    v[vOffset] = x
                    trace.append(Int32(x))
                    if x == leftMiddleCount && y == rightMiddleCount {
                        foundD = 0
                        break
                    }
                } else {
                    for k in stride(from: -d, through: d, by: 2) {
                        let prevRight = k < d ? v[vOffset + k + 1] : -1
                        let canInsert = prevRight >= 0 && (prevRight - (k + 1)) < rightMiddleCount
                        let insertX = prevRight

                        let prevLeft = k > -d ? v[vOffset + k - 1] : -1
                        let canDelete = prevLeft >= 0 && prevLeft < leftMiddleCount
                        let deleteX = prevLeft + 1

                        var x: Int
                        if canInsert && (!canDelete || insertX >= deleteX) {
                            x = insertX
                        } else if canDelete {
                            x = deleteX
                        } else {
                            v[vOffset + k] = -1
                            trace.append(-1)
                            continue
                        }

                        var y = x - k
                        while x < leftMiddleCount, y < rightMiddleCount,
                              leftIDs[prefix + x] == rightIDs[prefix + y] {
                            x += 1
                            y += 1
                        }
                        v[vOffset + k] = x
                        trace.append(Int32(x))
                        if x == leftMiddleCount && y == rightMiddleCount {
                            foundD = d
                            break
                        }
                    }
                    if foundD != nil { break }
                }
                d += 1
            }

            guard let resolvedD = foundD else {
                throw FileContentComparisonError.diffTooComplex
            }

            var reversedMiddleEdits = [Edit]()
            reversedMiddleEdits.reserveCapacity(leftMiddleCount + rightMiddleCount)
            var x = leftMiddleCount
            var y = rightMiddleCount
            for step in stride(from: resolvedD, through: 1, by: -1) {
                let k = x - y
                let prevRowStart = ((step - 1) * step) / 2
                let prevD = step - 1

                let prevRight: Int = (k < step) ? Int(trace[prevRowStart + (k + 1 + prevD) / 2]) : -1
                let canInsert = prevRight >= 0 && (prevRight - (k + 1)) < rightMiddleCount
                let insertX = prevRight

                let prevLeft: Int = (k > -step) ? Int(trace[prevRowStart + (k - 1 + prevD) / 2]) : -1
                let canDelete = prevLeft >= 0 && prevLeft < leftMiddleCount
                let deleteX = prevLeft + 1

                let isInsert = canInsert && (!canDelete || insertX >= deleteX)
                let prevK = isInsert ? (k + 1) : (k - 1)
                let prevX = isInsert ? prevRight : prevLeft
                let prevY = prevX - prevK
                let midX = isInsert ? prevX : (prevX + 1)
                let midY = isInsert ? (prevY + 1) : prevY

                while x > midX && y > midY {
                    x -= 1
                    y -= 1
                    reversedMiddleEdits.append(.equal(prefix + x, prefix + y))
                }
                if isInsert {
                    reversedMiddleEdits.append(.insert(prefix + prevY))
                } else {
                    reversedMiddleEdits.append(.delete(prefix + prevX))
                }
                x = prevX
                y = prevY
            }
            while x > 0 && y > 0 {
                x -= 1
                y -= 1
                reversedMiddleEdits.append(.equal(prefix + x, prefix + y))
            }
            edits.append(contentsOf: reversedMiddleEdits.reversed())
        }

        for offset in 0..<leftLines.count - leftEnd {
            edits.append(.equal(leftEnd + offset, rightEnd + offset))
        }

        var rows = [FileContentComparisonRow]()
        rows.reserveCapacity(max(leftLines.count, rightLines.count))
        var index = 0
        while index < edits.count {
            if case let .equal(leftIndex, rightIndex) = edits[index] {
                rows.append(FileContentComparisonRow(
                    leftLineNumber: leftIndex + 1, leftText: leftLines[leftIndex], leftChange: .unchanged,
                    rightLineNumber: rightIndex + 1, rightText: rightLines[rightIndex], rightChange: .unchanged
                ))
                index += 1
                continue
            }
            var deleted = [Int]()
            var inserted = [Int]()
            while index < edits.count {
                switch edits[index] {
                case .equal: break
                case .delete(let line): deleted.append(line)
                case .insert(let line): inserted.append(line)
                }
                if case .equal = edits[index] { break }
                index += 1
            }
            let changedCount = min(deleted.count, inserted.count)
            for pair in 0..<changedCount {
                let leftIndex = deleted[pair]
                let rightIndex = inserted[pair]
                rows.append(FileContentComparisonRow(
                    leftLineNumber: leftIndex + 1, leftText: leftLines[leftIndex], leftChange: .changed,
                    rightLineNumber: rightIndex + 1, rightText: rightLines[rightIndex], rightChange: .changed
                ))
            }
            for leftIndex in deleted.dropFirst(changedCount) {
                rows.append(FileContentComparisonRow(
                    leftLineNumber: leftIndex + 1, leftText: leftLines[leftIndex], leftChange: .deleted,
                    rightLineNumber: nil, rightText: nil, rightChange: nil
                ))
            }
            for rightIndex in inserted.dropFirst(changedCount) {
                rows.append(FileContentComparisonRow(
                    leftLineNumber: nil, leftText: nil, leftChange: nil,
                    rightLineNumber: rightIndex + 1, rightText: rightLines[rightIndex], rightChange: .inserted
                ))
            }
        }
        return rows
    }
}
