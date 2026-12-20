import Darwin
import Foundation

/// Limits and directory checks shared by archive browsing and selected-entry extraction.
/// Selected entries are extracted by `ArchiveSelectionExtractionPlan`, which verifies the whole
/// compressed stream before anything is published (#233, #270).
enum ArchiveCopyService {
    static let maximumFiles = ArchiveIndex.maximumEntries
    static let maximumFileBytes: UInt64 = ArchiveIndex.maximumExpandedBytes

    struct DirectoryIdentity: Equatable, Sendable { let device: UInt64; let inode: UInt64 }

    static func directoryIdentity(at url: URL) throws -> DirectoryIdentity {
        let fd = openDirectory(url); defer { if fd >= 0 { close(fd) } }
        guard fd >= 0 else { throw FileManagerError.failedCheck(errno, at: url, ArchiveBrowserError.destinationChanged) }
        var info = stat()
        guard fstat(fd, &info) == 0 else { throw FileManagerError.checkFailed(url, errno) }
        guard (info.st_mode & S_IFMT) == S_IFDIR else { throw ArchiveBrowserError.destinationChanged }
        return .init(device: UInt64(info.st_dev), inode: UInt64(info.st_ino))
    }

    static func destinationExists(_ name: String, in directory: URL) throws -> Bool {
        let fd = openDirectory(directory); defer { if fd >= 0 { close(fd) } }
        guard fd >= 0 else { throw FileManagerError.failedCheck(errno, at: directory, ArchiveBrowserError.destinationChanged) }
        var info = stat()
        return name.withCString { fstatat(fd, $0, &info, AT_SYMLINK_NOFOLLOW) == 0 }
    }

    private static func openDirectory(_ url: URL) -> Int32 { url.path.withCString { open($0, O_RDONLY | O_DIRECTORY | O_NOFOLLOW | O_CLOEXEC) } }
}
