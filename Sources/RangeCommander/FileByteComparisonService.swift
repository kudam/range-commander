import Darwin
import Foundation

enum FileByteComparisonError: LocalizedError, Equatable, Sendable {
    case unsupportedFile(URL)
    case missingFile(URL)
    case permissionRequired(URL)
    case permissionCancelled(URL)
    case readFailed(URL)
    case fileChanged(URL)
    case fileTooLarge(URL)
    case cancelled

    var localizedMessage: String {
        switch self {
        case .unsupportedFile(let url): L10n.string("byteComparison.error.unsupported", url.path)
        case .missingFile(let url): L10n.string("byteComparison.error.missing", url.path)
        case .permissionRequired(let url), .permissionCancelled(let url):
            L10n.string("byteComparison.error.permission", url.path)
        case .readFailed(let url): L10n.string("byteComparison.error.read", url.path)
        case .fileChanged(let url): L10n.string("byteComparison.error.changed", url.path)
        case .fileTooLarge(let url): L10n.string("byteComparison.error.fileLimit", url.path)
        case .cancelled: L10n.string("byteComparison.cancelled")
        }
    }

    var errorDescription: String? { localizedMessage }
}

struct FileByteComparisonRequest: Equatable, Sendable {
    let leftURL: URL
    let rightURL: URL

    init(leftURL: URL, rightURL: URL) {
        self.leftURL = leftURL.standardizedFileURL
        self.rightURL = rightURL.standardizedFileURL
    }
}

enum FileByteComparisonResult: Equatable, Sendable {
    case equal
    case bytes(offset: Int64, left: UInt8, right: UInt8)
    case endOfFile(offset: Int64, leftEnded: Bool)
}

struct FileByteComparisonService: Sendable {
    static let maximumFileSize: Int64 = 4 * 1024 * 1024 * 1024
    static let maximumReadSize = 64 * 1024

    private struct Fingerprint: Equatable {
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

    /// A test seam used to synchronize cancellation and mutation with a read.
    private let didReadChunk: @Sendable () -> Void
    private let didProgress: @Sendable (Int64, Int64) -> Void

    init(
        didReadChunk: @escaping @Sendable () -> Void = {},
        didProgress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }
    ) {
        self.didReadChunk = didReadChunk
        self.didProgress = didProgress
    }

    func compare(_ request: FileByteComparisonRequest) throws -> Bool {
        try compareDetails(request) == .equal
    }

    func compareDetails(_ request: FileByteComparisonRequest) throws -> FileByteComparisonResult {
        try Task.checkCancellation()
        let left = try openRegularFile(at: request.leftURL)
        defer { _ = Darwin.close(left.descriptor) }
        let right = try openRegularFile(at: request.rightURL)
        defer { _ = Darwin.close(right.descriptor) }

        try Task.checkCancellation()
        let commonSize = min(left.fingerprint.size, right.fingerprint.size)
        didProgress(0, commonSize)

        var offset: Int64 = 0
        var leftBuffer = [UInt8](repeating: 0, count: Self.maximumReadSize)
        var rightBuffer = [UInt8](repeating: 0, count: Self.maximumReadSize)
        while offset < commonSize {
            try Task.checkCancellation()
            let amount = Int(min(Int64(Self.maximumReadSize), commonSize - offset))
            try readExactly(&leftBuffer, count: amount, descriptor: left.descriptor, url: request.leftURL)
            try Task.checkCancellation()
            try readExactly(&rightBuffer, count: amount, descriptor: right.descriptor, url: request.rightURL)
            didReadChunk()
            try Task.checkCancellation()
            if let index = (0..<amount).first(where: { leftBuffer[$0] != rightBuffer[$0] }) {
                try validate(left, at: request.leftURL)
                try validate(right, at: request.rightURL)
                return .bytes(offset: offset + Int64(index), left: leftBuffer[index], right: rightBuffer[index])
            }
            offset += Int64(amount)
            didProgress(offset, commonSize)
        }

        try Task.checkCancellation()
        try validate(left, at: request.leftURL)
        try validate(right, at: request.rightURL)
        if left.fingerprint.size != right.fingerprint.size {
            return .endOfFile(offset: commonSize, leftEnded: left.fingerprint.size < right.fingerprint.size)
        }
        return .equal
    }

    private func openRegularFile(at url: URL) throws -> (descriptor: Int32, fingerprint: Fingerprint) {
        guard url.isFileURL else { throw FileByteComparisonError.unsupportedFile(url) }
        let pathFingerprint = try fingerprint(at: url)
        guard pathFingerprint.mode == UInt16(S_IFREG) else {
            throw FileByteComparisonError.unsupportedFile(url)
        }
        guard pathFingerprint.size >= 0, pathFingerprint.size <= Self.maximumFileSize else {
            throw FileByteComparisonError.fileTooLarge(url)
        }

        let descriptor = url.path.withCString { Darwin.open($0, O_RDONLY | O_NOFOLLOW | O_CLOEXEC) }
        guard descriptor >= 0 else { throw openRaceError(url, errno: errno) }
        var info = stat()
        guard Darwin.fstat(descriptor, &info) == 0 else {
            let code = errno
            _ = Darwin.close(descriptor)
            throw fileError(url, errno: code)
        }
        let openedFingerprint = Fingerprint(info)
        guard openedFingerprint == pathFingerprint, openedFingerprint.mode == UInt16(S_IFREG) else {
            _ = Darwin.close(descriptor)
            throw FileByteComparisonError.fileChanged(url)
        }
        return (descriptor, openedFingerprint)
    }

    private func readExactly(_ buffer: inout [UInt8], count: Int, descriptor: Int32, url: URL) throws {
        var bytesRead = 0
        while bytesRead < count {
            try Task.checkCancellation()
            let result = buffer.withUnsafeMutableBytes { rawBuffer in
                Darwin.read(descriptor, rawBuffer.baseAddress!.advanced(by: bytesRead), count - bytesRead)
            }
            if result < 0 {
                if errno == EINTR { continue }
                throw fileError(url, errno: errno)
            }
            guard result > 0 else { throw FileByteComparisonError.fileChanged(url) }
            bytesRead += result
        }
    }

    private func validate(_ file: (descriptor: Int32, fingerprint: Fingerprint), at url: URL) throws {
        try Task.checkCancellation()
        var descriptorInfo = stat()
        guard Darwin.fstat(file.descriptor, &descriptorInfo) == 0 else {
            throw fileError(url, errno: errno)
        }
        guard Fingerprint(descriptorInfo) == file.fingerprint else {
            throw FileByteComparisonError.fileChanged(url)
        }
        let pathFingerprint: Fingerprint
        do {
            pathFingerprint = try fingerprint(at: url)
        } catch FileByteComparisonError.missingFile {
            throw FileByteComparisonError.fileChanged(url)
        }
        guard pathFingerprint == file.fingerprint else { throw FileByteComparisonError.fileChanged(url) }
    }

    private func fingerprint(at url: URL) throws -> Fingerprint {
        var info = stat()
        let result = url.path.withCString { Darwin.lstat($0, &info) }
        guard result == 0 else { throw fileError(url, errno: errno) }
        return Fingerprint(info)
    }

    private func fileError(_ url: URL, errno code: Int32) -> FileByteComparisonError {
        switch code {
        case ENOENT, ENOTDIR: .missingFile(url)
        case EACCES, EPERM: .permissionRequired(url)
        default: .readFailed(url)
        }
    }

    private func openRaceError(_ url: URL, errno code: Int32) -> FileByteComparisonError {
        switch code {
        case ENOENT, ENOTDIR, ELOOP: .fileChanged(url)
        case EACCES, EPERM: .permissionRequired(url)
        default: .readFailed(url)
        }
    }
}
