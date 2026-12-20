import CryptoKit
import Darwin
import Foundation

enum ChecksumAlgorithm: String, CaseIterable, Identifiable, Sendable {
    case sha256 = "SHA-256", sha1 = "SHA-1", md5 = "MD5"
    var id: String { rawValue }

    /// Hexadecimal digits in one digest.
    var digestHexLength: Int {
        switch self {
        case .sha256: 64
        case .sha1: 40
        case .md5: 32
        }
    }

    /// The extension of a checksum list for this algorithm (#207).
    var listExtension: String {
        switch self {
        case .sha256: "sha256"
        case .sha1: "sha1"
        case .md5: "md5"
        }
    }

    /// The tag of the BSD form `SHA256 (name) = <hex>`.
    var bsdTag: String {
        switch self {
        case .sha256: "SHA256"
        case .sha1: "SHA1"
        case .md5: "MD5"
        }
    }

    /// The algorithm of a checksum list, from its extension in any case.
    init?(listFileURL url: URL) {
        guard let algorithm = Self.allCases.first(where: { $0.listExtension == url.pathExtension.lowercased() }) else {
            return nil
        }
        self = algorithm
    }
}

/// Why one entry of a folder was not hashed (#207).
enum ChecksumEntryFailure: Error, Equatable, Sendable {
    case missing
    case symbolicLink
    case notRegularFile
}

struct FileChecksumService: Sendable {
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

    let didReadChunk: @Sendable () -> Void
    let didProgress: @Sendable (Int64, Int64) -> Void

    init(didReadChunk: @escaping @Sendable () -> Void = {},
         didProgress: @escaping @Sendable (Int64, Int64) -> Void = { _, _ in }) {
        self.didReadChunk = didReadChunk
        self.didProgress = didProgress
    }

    func checksum(at url: URL, algorithm: ChecksumAlgorithm) throws -> String {
        try Task.checkCancellation()
        let file = try openRegularFile(at: url)
        defer { _ = Darwin.close(file.descriptor) }
        return try digest(of: file, algorithm: algorithm, url: url) {
            do {
                return try fingerprint(at: url)
            } catch FileByteComparisonError.missingFile {
                throw FileByteComparisonError.fileChanged(url)
            }
        }
    }

    /// #207: hashes the entry `name` of an already open folder, without following a link and
    /// without ever opening anything but a regular file. `name` must be a single component;
    /// `url` only names the entry in errors.
    func checksum(inFolder folder: Int32, name: String, algorithm: ChecksumAlgorithm, reportedAs url: URL) throws -> String {
        try Task.checkCancellation()
        // Bytes, not characters: a slash followed by a combining mark is still a slash to `openat`.
        guard !name.isEmpty, !name.utf8.contains(0x2F), !name.utf8.contains(0) else { throw ChecksumEntryFailure.notRegularFile }
        var listed = stat()
        let code = name.withCString { Darwin.fstatat(folder, $0, &listed, AT_SYMLINK_NOFOLLOW) == 0 ? 0 : errno }
        if code == ENOENT || code == ENOTDIR { throw ChecksumEntryFailure.missing }
        guard code == 0 else { throw fileError(url, errno: code) }
        switch listed.st_mode & S_IFMT {
        case S_IFREG: break
        case S_IFLNK: throw ChecksumEntryFailure.symbolicLink
        default: throw ChecksumEntryFailure.notRegularFile
        }
        let expected = Fingerprint(listed)
        guard expected.size >= 0 else { throw ChecksumEntryFailure.notRegularFile }

        // O_NONBLOCK: an entry replaced by a FIFO after the check above must not block the open.
        let descriptor = name.withCString {
            Darwin.openat(folder, $0, O_RDONLY | O_NOFOLLOW | O_NONBLOCK | O_CLOEXEC)
        }
        guard descriptor >= 0 else {
            let code = errno
            if code == ELOOP { throw ChecksumEntryFailure.symbolicLink }
            throw openRaceError(url, errno: code)
        }
        var info = stat()
        guard Darwin.fstat(descriptor, &info) == 0 else {
            let code = errno
            _ = Darwin.close(descriptor)
            throw fileError(url, errno: code)
        }
        guard Fingerprint(info) == expected, expected.mode == UInt16(S_IFREG) else {
            _ = Darwin.close(descriptor)
            throw FileByteComparisonError.fileChanged(url)
        }
        let flags = Darwin.fcntl(descriptor, F_GETFL)
        guard flags >= 0, Darwin.fcntl(descriptor, F_SETFL, flags & ~O_NONBLOCK) == 0 else {
            let code = errno
            _ = Darwin.close(descriptor)
            throw fileError(url, errno: code)
        }
        defer { _ = Darwin.close(descriptor) }
        return try digest(of: (descriptor, expected), algorithm: algorithm, url: url) {
            var current = stat()
            let code = name.withCString { Darwin.fstatat(folder, $0, &current, AT_SYMLINK_NOFOLLOW) == 0 ? 0 : errno }
            guard code == 0 else { throw FileByteComparisonError.fileChanged(url) }
            return Fingerprint(current)
        }
    }

    private func digest(of file: (descriptor: Int32, fingerprint: Fingerprint), algorithm: ChecksumAlgorithm, url: URL,
                        currentFingerprint: () throws -> Fingerprint) throws -> String {
        var sha256 = SHA256()
        var sha1 = Insecure.SHA1()
        var md5 = Insecure.MD5()
        var buffer = [UInt8](repeating: 0, count: Self.maximumReadSize)
        var offset: Int64 = 0
        didProgress(0, file.fingerprint.size)
        while offset < file.fingerprint.size {
            try Task.checkCancellation()
            let amount = Int(min(Int64(buffer.count), file.fingerprint.size - offset))
            try readExactly(&buffer, count: amount, descriptor: file.descriptor, url: url)
            let data = Data(buffer.prefix(amount))
            switch algorithm {
            case .sha256: sha256.update(data: data)
            case .sha1: sha1.update(data: data)
            case .md5: md5.update(data: data)
            }
            didReadChunk()
            try Task.checkCancellation()
            offset += Int64(amount)
            didProgress(offset, file.fingerprint.size)
        }
        try validate(file, at: url, currentFingerprint: currentFingerprint)
        switch algorithm {
        case .sha256: return sha256.finalize().map { String(format: "%02x", $0) }.joined()
        case .sha1: return sha1.finalize().map { String(format: "%02x", $0) }.joined()
        case .md5: return md5.finalize().map { String(format: "%02x", $0) }.joined()
        }
    }

    private func openRegularFile(at url: URL) throws -> (descriptor: Int32, fingerprint: Fingerprint) {
        guard url.isFileURL else { throw FileByteComparisonError.unsupportedFile(url) }
        let pathFingerprint = try fingerprint(at: url)
        guard pathFingerprint.mode == UInt16(S_IFREG) else {
            throw FileByteComparisonError.unsupportedFile(url)
        }
        guard pathFingerprint.size >= 0 else { throw FileByteComparisonError.unsupportedFile(url) }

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

    private func validate(_ file: (descriptor: Int32, fingerprint: Fingerprint), at url: URL,
                          currentFingerprint: () throws -> Fingerprint) throws {
        try Task.checkCancellation()
        var descriptorInfo = stat()
        guard Darwin.fstat(file.descriptor, &descriptorInfo) == 0 else {
            throw fileError(url, errno: errno)
        }
        guard Fingerprint(descriptorInfo) == file.fingerprint else {
            throw FileByteComparisonError.fileChanged(url)
        }
        guard try currentFingerprint() == file.fingerprint else { throw FileByteComparisonError.fileChanged(url) }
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
